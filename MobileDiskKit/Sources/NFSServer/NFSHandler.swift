import Foundation

/// Decodes NFSv3 and MOUNT v3 calls, runs them against the exported folder and encodes the
/// replies (RFC 1813).
final class NFSHandler {
    static let maxTransferSize = 1 << 20

    let fileSystem: ExportedFileSystem
    let statistics: ServerStatistics
    var accessCode: () -> String?
    var log: (String) -> Void
    /// Logs every NFS call (set MOBILEDISK_VERBOSE=1).
    var verbose = ProcessInfo.processInfo.environment["MOBILEDISK_VERBOSE"] == "1"
    /// Logs every NFS call with its duration (set MOBILEDISK_TRACE=1). Calls slower than half a
    /// second are always logged.
    var trace = ProcessInfo.processInfo.environment["MOBILEDISK_TRACE"] == "1"
    private let inFlight = LockedValue(0)
    /// Details of the current call for the trace (size, offset, sync mode).
    private static let detailKey = "MobileDisk.traceDetail"

    init(fileSystem: ExportedFileSystem, statistics: ServerStatistics,
         accessCode: @escaping () -> String?, log: @escaping (String) -> Void) {
        self.fileSystem = fileSystem
        self.statistics = statistics
        self.accessCode = accessCode
        self.log = log
    }

    /// Handles one RPC message and returns the reply, record mark included. Nil means there's
    /// nothing to send (not a call).
    func handle(_ message: [UInt8], clientIsTrusted: Bool) -> [UInt8]? {
        var call: RPC.Call
        do {
            call = try RPC.parseCall(message)
        } catch RPC.ParseError.unsupportedRPCVersion(let xid) {
            var writer = RPC.rpcVersionMismatchReply(xid: xid)
            RPC.finishRecord(&writer)
            return writer.bytes
        } catch {
            return nil
        }

        var writer: XDRWriter
        switch call.program {
        case RPC.programNFS where call.version == 3:
            writer = handleNFS(&call)
        case RPC.programNFS:
            writer = RPC.programMismatchReply(xid: call.xid, low: 3, high: 3)
        case RPC.programMount where call.version == 3:
            writer = handleMount(&call, clientIsTrusted: clientIsTrusted)
        case RPC.programMount:
            writer = RPC.programMismatchReply(xid: call.xid, low: 3, high: 3)
        case MobileDiskControl.program where call.version == MobileDiskControl.version:
            writer = handleControl(&call, clientIsTrusted: clientIsTrusted)
        default:
            writer = RPC.acceptedReply(xid: call.xid, status: .programUnavailable)
        }
        RPC.finishRecord(&writer)
        return writer.bytes
    }

    // MARK: - Control

    /// Answers the Mac tool's status with the app's state. Nil means nobody handles it.
    var controlHandler: ((MobileDiskControl.MacStatus) -> MobileDiskControl.AppState)?

    private func handleControl(_ call: inout RPC.Call, clientIsTrusted: Bool) -> XDRWriter {
        guard call.procedure == MobileDiskControl.procedureExchange else {
            return RPC.acceptedReply(xid: call.xid, status: call.procedure == 0 ? .success : .procedureUnavailable)
        }
        guard let body = try? call.arguments.opaque(max: 1 << 20),
              let status = try? JSONDecoder().decode(MobileDiskControl.MacStatus.self, from: Data(body)) else {
            return RPC.acceptedReply(xid: call.xid, status: .garbageArguments)
        }
        var writer = RPC.acceptedReply(xid: call.xid, status: .success)
        let code = accessCode()
        let allowed = clientIsTrusted
            || (code.map { !$0.isEmpty && status.accessCode?.caseInsensitiveCompare($0) == .orderedSame } ?? false)
        guard allowed, let controlHandler else {
            writer.u32(1) // refused
            return writer
        }
        var state = controlHandler(status)
        if clientIsTrusted {
            // What the Mac needs to reach the app over the USB network link.
            state.accessCode = code
            state.linkAddresses = LinkAddresses.linkLocalIPv6()
        }
        guard let encoded = try? JSONEncoder().encode(state) else {
            writer.u32(1)
            return writer
        }
        writer.u32(0)
        writer.opaque(encoded)
        return writer
    }

    // MARK: - MOUNT

    private func handleMount(_ call: inout RPC.Call, clientIsTrusted: Bool) -> XDRWriter {
        guard let procedure = MountProcedure(rawValue: call.procedure) else {
            return RPC.acceptedReply(xid: call.xid, status: .procedureUnavailable)
        }
        var writer = RPC.acceptedReply(xid: call.xid, status: .success)
        switch procedure {
        case .null, .umnt, .umntall:
            break
        case .mnt:
            guard let path = try? call.arguments.string(max: 1024) else {
                return RPC.acceptedReply(xid: call.xid, status: .garbageArguments)
            }
            if exportPathIsAllowed(path, clientIsTrusted: clientIsTrusted) {
                fileSystem.noteCaller(uid: call.uid, gid: call.gid, isMount: true)
                statistics.noteMount()
                log("Mounted \(path) by uid \(call.uid.map(String.init) ?? "?")")
                writer.u32(0) // MNT3_OK
                writer.opaque(fileSystem.rootHandle)
                writer.u32(1) // one auth flavor:
                writer.u32(RPC.authSys)
            } else {
                log("Refused mount of \(path)")
                writer.u32(13) // MNT3ERR_ACCES
            }
        case .dump:
            writer.bool(false)
        case .export:
            // Only the USB link sees an export; Wi-Fi clients must know the access code.
            if clientIsTrusted {
                writer.bool(true)
                writer.string("/")
                writer.bool(false) // no groups
            }
            writer.bool(false)
        }
        return writer
    }

    private func exportPathIsAllowed(_ path: String, clientIsTrusted: Bool) -> Bool {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clientIsTrusted, trimmed.isEmpty { return true }
        guard let code = accessCode(), !code.isEmpty else { return false }
        return trimmed.caseInsensitiveCompare(code) == .orderedSame
    }

    // MARK: - NFS

    private func handleNFS(_ call: inout RPC.Call) -> XDRWriter {
        guard let procedure = NFSProcedure(rawValue: call.procedure) else {
            return RPC.acceptedReply(xid: call.xid, status: .procedureUnavailable)
        }
        fileSystem.noteCaller(uid: call.uid, gid: call.gid, isMount: false)
        if verbose { log("NFS \(procedure) uid \(call.uid.map(String.init) ?? "-")") }
        let started = DispatchTime.now().uptimeNanoseconds
        inFlight.value += 1
        Thread.current.threadDictionary[Self.detailKey] = nil
        defer {
            let concurrent = inFlight.value
            inFlight.value -= 1
            let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            if trace || milliseconds > 500 {
                let detail = Thread.current.threadDictionary[Self.detailKey] as? String ?? ""
                log(String(format: "%@ xid %u %.2f ms (in flight %d)%@%@%@", "\(procedure)", call.xid, milliseconds,
                           concurrent, detail.isEmpty ? "" : " ", detail, milliseconds > 500 ? " SLOW" : ""))
            }
        }
        let capacity = procedure == .read ? Self.maxTransferSize + 256 : 512
        var writer = RPC.acceptedReply(xid: call.xid, status: .success, capacity: capacity)
        do {
            try perform(procedure, arguments: &call.arguments, writer: &writer)
        } catch is XDRError {
            return RPC.acceptedReply(xid: call.xid, status: .garbageArguments)
        } catch {
            // The procedure failed before writing anything procedure-specific; reply with the
            // status and the empty "failure" body for that procedure.
            let status = error as? NFSStatus ?? .serverfault
            writer = RPC.acceptedReply(xid: call.xid, status: .success)
            writer.u32(status.rawValue)
            writeFailureBody(for: procedure, writer: &writer)
            if status != .noent { log("\(procedure) failed: \(status)") }
        }
        return writer
    }

    /// The resfail body when nothing is known: no attributes, no wcc data.
    private func writeFailureBody(for procedure: NFSProcedure, writer: inout XDRWriter) {
        switch procedure {
        case .null, .getattr:
            break
        case .setattr, .write, .create, .mkdir, .symlink, .mknod, .remove, .rmdir, .commit:
            writer.wccData(before: nil, after: nil)
        case .rename:
            writer.wccData(before: nil, after: nil)
            writer.wccData(before: nil, after: nil)
        case .link:
            writer.postOpAttributes(nil)
            writer.wccData(before: nil, after: nil)
        case .lookup, .access, .readlink, .read, .readdir, .readdirplus, .fsstat, .fsinfo, .pathconf:
            writer.postOpAttributes(nil)
        }
    }

    private func perform(_ procedure: NFSProcedure, arguments a: inout XDRReader, writer w: inout XDRWriter) throws {
        let fs = fileSystem
        switch procedure {
        case .null:
            break

        case .getattr:
            let item = try fs.resolve(try a.opaque(max: 64))
            w.u32(NFSStatus.ok.rawValue)
            item.attributes.encode(to: &w)

        case .setattr:
            let item = try fs.resolve(try a.opaque(max: 64))
            let attributes = try SetAttributes(from: &a)
            let guardTime: NFSTime? = try a.bool() ? try NFSTime(from: &a) : nil
            let before = PreOperationAttributes(item.attributes)
            var status = NFSStatus.ok
            if let guardTime, guardTime != item.attributes.ctime {
                status = .notSync
            } else {
                do { try fs.setAttributes(attributes, of: item) } catch let error as NFSStatus { status = error }
            }
            w.u32(status.rawValue)
            w.wccData(before: before, after: fs.currentAttributes(of: item))

        case .lookup:
            let directory = try fs.resolve(try a.opaque(max: 64))
            let name = try a.string(max: 1024)
            do {
                let item = try fs.lookup(directory, name: name)
                w.u32(NFSStatus.ok.rawValue)
                w.opaque(fs.handle(for: item.id))
                w.postOpAttributes(item.attributes)
                w.postOpAttributes(directory.attributes)
            } catch let error as NFSStatus {
                w.u32(error.rawValue)
                w.postOpAttributes(directory.attributes)
            }

        case .access:
            let item = try fs.resolve(try a.opaque(max: 64))
            let requested = try a.u32()
            var granted = NFSAccess.read | NFSAccess.modify | NFSAccess.extend | NFSAccess.delete
            if item.attributes.isDirectory {
                granted |= NFSAccess.lookup | NFSAccess.execute
            } else if item.attributes.mode & 0o111 != 0 {
                granted |= NFSAccess.execute
            }
            w.u32(NFSStatus.ok.rawValue)
            w.postOpAttributes(item.attributes)
            w.u32(requested & granted)

        case .readlink:
            let item = try fs.resolve(try a.opaque(max: 64))
            guard item.attributes.type == 5 else { throw NFSStatus.inval }
            let target = try fs.readLink(item)
            w.u32(NFSStatus.ok.rawValue)
            w.postOpAttributes(item.attributes)
            w.string(target)

        case .read:
            let item = try fs.resolve(try a.opaque(max: 64))
            let offset = try a.u64()
            let count = min(Int(try a.u32()), Self.maxTransferSize)
            let size = item.attributes.size
            let wanted = offset >= size ? 0 : Int(min(UInt64(count), size - offset))
            // Read straight into the reply buffer. The count and eof fields come before the data,
            // so they're written as placeholders and filled in afterwards.
            w.u32(NFSStatus.ok.rawValue)
            w.postOpAttributes(item.attributes)
            let countOffset = w.count
            w.u32(0)
            let eofOffset = w.count
            w.bool(false)
            var readError: NFSStatus?
            let read = w.opaque(maxCount: wanted) { buffer in
                do { return try fs.read(item, offset: offset, into: buffer) } catch let error as NFSStatus {
                    readError = error
                    return -1
                } catch { return -1 }
            }
            if let readError { throw readError }
            w.setU32(UInt32(read), at: countOffset)
            w.setU32(offset + UInt64(read) >= size ? 1 : 0, at: eofOffset)
            statistics.addRead(read)

        case .write:
            let item = try fs.resolve(try a.opaque(max: 64))
            let offset = try a.u64()
            _ = try a.u32() // count; the data's own length is used
            let stable = try a.u32()
            let data = try a.opaqueSlice(max: Self.maxTransferSize)
            if trace { Thread.current.threadDictionary[Self.detailKey] = "offset \(offset) size \(data.count) \(["UNSTABLE", "DATA_SYNC", "FILE_SYNC"][Int(min(stable, 2))])" }
            let before = PreOperationAttributes(item.attributes)
            do {
                try fs.write(item, offset: offset, data: data, sync: stable != 0)
            } catch let error as NFSStatus {
                w.u32(error.rawValue)
                w.wccData(before: before, after: fs.currentAttributes(of: item))
                return
            }
            w.u32(NFSStatus.ok.rawValue)
            w.wccData(before: before, after: fs.currentAttributes(of: item))
            w.u32(UInt32(data.count))
            w.u32(stable == 0 ? 0 : 2) // UNSTABLE, or FILE_SYNC
            w.fixedOpaque(fs.writeVerifier)
            statistics.addWritten(data.count)

        case .create:
            let directory = try fs.resolveDirectory(try a.opaque(max: 64))
            let name = try a.string(max: 1024)
            let mode: ExportedFileSystem.CreateMode
            switch try a.u32() {
            case 0: mode = .unchecked(try SetAttributes(from: &a))
            case 1: mode = .guarded(try SetAttributes(from: &a))
            default: mode = .exclusive(verifier: try a.fixedOpaque(8))
            }
            try writeCreation(in: directory, writer: &w) { try fs.create(in: directory, name: name, mode: mode) }

        case .mkdir:
            let directory = try fs.resolveDirectory(try a.opaque(max: 64))
            let name = try a.string(max: 1024)
            let attributes = try SetAttributes(from: &a)
            try writeCreation(in: directory, writer: &w) {
                try fs.makeDirectory(in: directory, name: name, attributes: attributes)
            }

        case .symlink:
            let directory = try fs.resolveDirectory(try a.opaque(max: 64))
            let name = try a.string(max: 1024)
            _ = try SetAttributes(from: &a)
            let target = try a.string(max: Int(PATH_MAX))
            try writeCreation(in: directory, writer: &w) {
                try fs.makeSymbolicLink(in: directory, name: name, target: target)
            }

        case .mknod:
            let directory = try fs.resolveDirectory(try a.opaque(max: 64))
            w.u32(NFSStatus.notsupp.rawValue)
            w.wccData(before: PreOperationAttributes(directory.attributes), after: directory.attributes)

        case .remove, .rmdir:
            let directory = try fs.resolveDirectory(try a.opaque(max: 64))
            let name = try a.string(max: 1024)
            let before = PreOperationAttributes(directory.attributes)
            var status = NFSStatus.ok
            do {
                try fs.remove(in: directory, name: name, isDirectory: procedure == .rmdir)
            } catch let error as NFSStatus { status = error }
            w.u32(status.rawValue)
            w.wccData(before: before, after: fs.currentAttributes(of: directory))

        case .rename:
            let source = try fs.resolveDirectory(try a.opaque(max: 64))
            let sourceName = try a.string(max: 1024)
            let destination = try fs.resolveDirectory(try a.opaque(max: 64))
            let destinationName = try a.string(max: 1024)
            let sourceBefore = PreOperationAttributes(source.attributes)
            let destinationBefore = PreOperationAttributes(destination.attributes)
            var status = NFSStatus.ok
            do {
                try fs.rename(from: source, name: sourceName, to: destination, name: destinationName)
            } catch let error as NFSStatus { status = error }
            w.u32(status.rawValue)
            w.wccData(before: sourceBefore, after: fs.currentAttributes(of: source))
            w.wccData(before: destinationBefore, after: fs.currentAttributes(of: destination))

        case .link:
            // Hard links would give one file two names, which the handle table can't follow.
            let item = try fs.resolve(try a.opaque(max: 64))
            let directory = try fs.resolveDirectory(try a.opaque(max: 64))
            w.u32(NFSStatus.notsupp.rawValue)
            w.postOpAttributes(item.attributes)
            w.wccData(before: PreOperationAttributes(directory.attributes), after: directory.attributes)

        case .readdir, .readdirplus:
            let directory = try fs.resolveDirectory(try a.opaque(max: 64))
            let cookie = try a.u64()
            let verifier = try a.u64()
            let plus = procedure == .readdirplus
            let directoryCount = Int(try a.u32())
            let maxCount = plus ? Int(try a.u32()) : directoryCount
            try writeDirectory(directory, cookie: cookie, verifier: verifier, plus: plus,
                               directoryCount: directoryCount, maxCount: maxCount, writer: &w)

        case .fsstat:
            let item = try fs.resolve(try a.opaque(max: 64))
            let volume = try fs.volumeStatistics()
            w.u32(NFSStatus.ok.rawValue)
            w.postOpAttributes(item.attributes)
            w.u64(volume.totalBytes)
            w.u64(volume.freeBytes)
            w.u64(volume.availableBytes)
            w.u64(volume.totalFiles)
            w.u64(volume.freeFiles)
            w.u64(volume.freeFiles)
            w.u32(0) // invarsec

        case .fsinfo:
            let item = try fs.resolve(try a.opaque(max: 64))
            let size = UInt32(Self.maxTransferSize)
            w.u32(NFSStatus.ok.rawValue)
            w.postOpAttributes(item.attributes)
            w.u32(size) // rtmax
            w.u32(size) // rtpref
            w.u32(4096) // rtmult
            w.u32(size) // wtmax
            w.u32(size) // wtpref
            w.u32(4096) // wtmult
            w.u32(65536) // dtpref
            w.u64(UInt64(Int64.max)) // maxfilesize
            NFSTime(seconds: 0, nanoseconds: 1).encode(to: &w) // time_delta
            w.u32(0x0002 | 0x0008 | 0x0010) // FSF3_SYMLINK | FSF3_HOMOGENEOUS | FSF3_CANSETTIME

        case .pathconf:
            let item = try fs.resolve(try a.opaque(max: 64))
            w.u32(NFSStatus.ok.rawValue)
            w.postOpAttributes(item.attributes)
            w.u32(1) // linkmax: no hard links
            w.u32(255) // name_max
            w.bool(true) // no_trunc
            w.bool(true) // chown_restricted
            w.bool(fs.caseInsensitive)
            w.bool(true) // case_preserving

        case .commit:
            let item = try fs.resolve(try a.opaque(max: 64))
            let before = PreOperationAttributes(item.attributes)
            var status = NFSStatus.ok
            do { try fs.commit(item) } catch let error as NFSStatus { status = error }
            w.u32(status.rawValue)
            w.wccData(before: before, after: fs.currentAttributes(of: item))
            if status == .ok { w.fixedOpaque(fs.writeVerifier) }
        }
    }

    /// CREATE, MKDIR and SYMLINK share a reply: new handle and attributes, then the directory's
    /// wcc data.
    private func writeCreation(in directory: ExportedFileSystem.Item, writer w: inout XDRWriter,
                               _ body: () throws -> ExportedFileSystem.Item) throws {
        let before = PreOperationAttributes(directory.attributes)
        do {
            let item = try body()
            w.u32(NFSStatus.ok.rawValue)
            w.postOpHandle(fileSystem.handle(for: item.id))
            w.postOpAttributes(item.attributes)
        } catch let error as NFSStatus {
            w.u32(error.rawValue)
        }
        w.wccData(before: before, after: fileSystem.currentAttributes(of: directory))
    }

    private func writeDirectory(_ directory: ExportedFileSystem.Item, cookie: UInt64, verifier: UInt64,
                                plus: Bool, directoryCount: Int, maxCount: Int, writer w: inout XDRWriter) throws {
        let listing = try fileSystem.directoryNames(directory, cookie: cookie, verifier: verifier)
        let names = listing.names
        // Cookies count entries: cookie n means "continue after the n-th entry".
        guard cookie <= UInt64(names.count) else { throw NFSStatus.badCookie }

        // Bytes used so far: status, dir attributes, cookie verifier, the end-of-list marker and eof.
        var replySize = 4 + 4 + FileAttributes.encodedSize + 8 + 4 + 4
        var directoryBytes = 0
        var entries = XDRWriter(capacity: 8192)
        var index = Int(cookie)
        var wroteAny = false
        while index < names.count {
            let name = names[index]
            let nameBytes = (name.utf8.count + 3) & ~3
            guard let item = fileSystem.entry(in: directory, name: name) else {
                index += 1 // removed since the snapshot
                continue
            }
            let baseSize = 4 + 8 + 4 + nameBytes + 8
            let entrySize = baseSize + (plus ? 4 + FileAttributes.encodedSize + 4 + 4 + ExportedFileSystem.handleLength : 0)
            if replySize + entrySize > maxCount || (plus && directoryCount > 0 && directoryBytes + baseSize > directoryCount) {
                break
            }
            entries.bool(true)
            entries.u64(item.id)
            entries.string(name)
            entries.u64(UInt64(index + 1))
            if plus {
                entries.postOpAttributes(item.attributes)
                entries.postOpHandle(fileSystem.handle(for: item.id))
            }
            replySize += entrySize
            directoryBytes += baseSize
            wroteAny = true
            index += 1
        }
        if !wroteAny && index < names.count { throw NFSStatus.toosmall }

        w.u32(NFSStatus.ok.rawValue)
        w.postOpAttributes(directory.attributes)
        w.u64(listing.verifier)
        w.appendRaw(entries.bytes)
        w.bool(false) // no more entries in this reply
        w.bool(index >= names.count) // eof
    }
}

extension XDRWriter {
    /// Appends bytes that are already XDR-encoded.
    mutating func appendRaw(_ data: [UInt8]) {
        fixedOpaque(data) // already a multiple of four, so no padding is added
    }
}
