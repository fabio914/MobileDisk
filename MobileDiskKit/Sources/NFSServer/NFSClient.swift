import Foundation

/// A minimal blocking NFSv3 client over an already-connected socket. The Mac tool uses it to
/// check a server and measure throughput without going through the Mac's NFS client (and
/// without needing macOS's permission for network volumes).
public final class NFSClient {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    private let fd: Int32
    private var nextXID: UInt32 = 1
    private var pending: [UInt32: [UInt8]] = [:]

    /// Takes ownership of `socket`.
    public init(socket: Int32) {
        fd = socket
        var yes: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close(fd) }

    // MARK: - Operations

    /// MOUNT; returns the root handle.
    public func mount(_ path: String) throws -> [UInt8] {
        var args = XDRWriter()
        args.string(path)
        var reply = try call(program: RPC.programMount, procedure: MountProcedure.mnt.rawValue, args.bytes)
        let status = try reply.u32()
        guard status == 0 else { throw Failure(description: "MOUNT \(path) refused (status \(status))") }
        return try reply.opaque()
    }

    public func makeDirectory(in directory: [UInt8], name: String) throws -> [UInt8] {
        try creation(.mkdir, directory, name) { $0.u32(1); $0.u32(0o755); $0.u32(0); $0.u32(0); $0.u32(0); $0.u32(1); $0.u32(1) }
    }

    public func createFile(in directory: [UInt8], name: String) throws -> [UInt8] {
        try creation(.create, directory, name) {
            $0.u32(1) // GUARDED
            $0.u32(1); $0.u32(0o644); $0.u32(0); $0.u32(0); $0.u32(0); $0.u32(1); $0.u32(1)
        }
    }

    public func remove(in directory: [UInt8], name: String, isDirectory: Bool) throws {
        var reply = try nfs(isDirectory ? .rmdir : .remove) { $0.opaque(directory); $0.string(name) }
        try check(&reply, isDirectory ? "RMDIR \(name)" : "REMOVE \(name)")
    }

    public func getAttributes(_ handle: [UInt8]) throws {
        var reply = try nfs(.getattr) { $0.opaque(handle) }
        try check(&reply, "GETATTR")
    }

    public func writeOnce(_ file: [UInt8], _ data: [UInt8]) throws {
        var reply = try nfs(.write) { $0.opaque(file); $0.u64(0); $0.u32(UInt32(data.count)); $0.u32(0); $0.opaque(data) }
        try check(&reply, "WRITE")
    }

    public func commit(_ file: [UInt8]) throws {
        var reply = try nfs(.commit) { $0.opaque(file); $0.u64(0); $0.u32(0) }
        try check(&reply, "COMMIT")
    }

    /// Looks up `name`; returns its handle and whether it's a directory.
    public func lookup(in directory: [UInt8], name: String) throws -> (handle: [UInt8], isDirectory: Bool) {
        var reply = try nfs(.lookup) { $0.opaque(directory); $0.string(name) }
        try check(&reply, "LOOKUP \(name)")
        let handle = try reply.opaque()
        guard try reply.bool() else { throw Failure(description: "LOOKUP \(name) returned no attributes") }
        let type = try reply.u32()
        return (handle, type == 2)
    }

    /// The names in a directory.
    public func list(_ directory: [UInt8]) throws -> [String] {
        var names: [String] = []
        var cookie: UInt64 = 0
        var verifier: UInt64 = 0
        while true {
            var reply = try nfs(.readdir) { $0.opaque(directory); $0.u64(cookie); $0.u64(verifier); $0.u32(32768) }
            try check(&reply, "READDIR")
            if try reply.bool() { _ = try reply.fixedOpaque(FileAttributes.encodedSize) }
            verifier = try reply.u64()
            while try reply.bool() {
                _ = try reply.u64()
                names.append(try reply.string())
                cookie = try reply.u64()
            }
            if try reply.bool() { return names }
        }
    }

    public struct Entry {
        public let name: String
        public let handle: [UInt8]
        public let isDirectory: Bool
        public let size: UInt64
        /// Space it takes on the server's disk.
        public let used: UInt64
    }

    /// The entries of a directory, with attributes (READDIRPLUS), in one pass.
    public func listDetailed(_ directory: [UInt8]) throws -> [Entry] {
        var entries: [Entry] = []
        var cookie: UInt64 = 0
        var verifier: UInt64 = 0
        while true {
            var reply = try nfs(.readdirplus) {
                $0.opaque(directory); $0.u64(cookie); $0.u64(verifier); $0.u32(65536); $0.u32(1 << 20)
            }
            try check(&reply, "READDIRPLUS")
            if try reply.bool() { _ = try reply.fixedOpaque(FileAttributes.encodedSize) }
            verifier = try reply.u64()
            while try reply.bool() {
                _ = try reply.u64()
                let name = try reply.string()
                cookie = try reply.u64()
                var isDirectory = false
                var size: UInt64 = 0
                var used: UInt64 = 0
                if try reply.bool() {
                    isDirectory = try reply.u32() == 2
                    _ = try reply.fixedOpaque(16) // mode, nlink, uid, gid
                    size = try reply.u64()
                    used = try reply.u64()
                    _ = try reply.fixedOpaque(FileAttributes.encodedSize - 36)
                }
                let handle = try reply.bool() ? try reply.opaque() : []
                entries.append(Entry(name: name, handle: handle, isDirectory: isDirectory, size: size, used: used))
            }
            if try reply.bool() { return entries }
        }
    }

    /// FSSTAT: total and available bytes.
    public func fileSystemSpace(_ handle: [UInt8]) throws -> (total: UInt64, available: UInt64) {
        var reply = try nfs(.fsstat) { $0.opaque(handle) }
        try check(&reply, "FSSTAT")
        if try reply.bool() { _ = try reply.fixedOpaque(FileAttributes.encodedSize) }
        let total = try reply.u64()
        _ = try reply.u64() // free
        let available = try reply.u64()
        return (total, available)
    }

    /// Reads a whole (small) file.
    public func readFile(_ file: [UInt8], maxSize: Int = 1 << 20) throws -> [UInt8] {
        var data: [UInt8] = []
        while data.count < maxSize {
            var reply = try nfs(.read) { $0.opaque(file); $0.u64(UInt64(data.count)); $0.u32(65536) }
            try check(&reply, "READ")
            if try reply.bool() { _ = try reply.fixedOpaque(FileAttributes.encodedSize) }
            _ = try reply.u32()
            let eof = try reply.bool()
            data += try reply.opaque()
            if eof { break }
        }
        return data
    }

    /// Removes `name` from `directory`, with everything in it if it's a folder.
    public func removeTree(in directory: [UInt8], name: String) throws {
        let item = try lookup(in: directory, name: name)
        if item.isDirectory {
            for child in try list(item.handle) { try removeTree(in: item.handle, name: child) }
        }
        try remove(in: directory, name: name, isDirectory: item.isDirectory)
    }

    /// Exchanges status with the app over the control program (see `MobileDiskControl`).
    public func exchange(_ status: MobileDiskControl.MacStatus) throws -> MobileDiskControl.AppState {
        var args = XDRWriter()
        args.opaque(try JSONEncoder().encode(status))
        var reply = try call(program: MobileDiskControl.program, procedure: MobileDiskControl.procedureExchange, args.bytes)
        guard try reply.u32() == 0 else { throw Failure(description: "the app refused the control request") }
        return try JSONDecoder().decode(MobileDiskControl.AppState.self, from: Data(try reply.opaque(max: 1 << 20)))
    }

    /// Writes `chunks` sequentially from offset 0, keeping up to `depth` requests in flight.
    public func write(_ file: [UInt8], chunks: [[UInt8]], depth: Int = 16) throws {
        var offset: UInt64 = 0
        var inFlight = 0
        for chunk in chunks {
            var args = XDRWriter(capacity: chunk.count + 64)
            args.opaque(file); args.u64(offset); args.u32(UInt32(chunk.count)); args.u32(0); args.opaque(chunk)
            try send(program: RPC.programNFS, procedure: NFSProcedure.write.rawValue, args.bytes)
            offset += UInt64(chunk.count)
            inFlight += 1
            if inFlight >= depth {
                var reply = try receiveAny()
                try check(&reply, "WRITE")
                inFlight -= 1
            }
        }
        while inFlight > 0 {
            var reply = try receiveAny()
            try check(&reply, "WRITE")
            inFlight -= 1
        }
        var commit = try nfs(.commit) { $0.opaque(file); $0.u64(0); $0.u32(0) }
        try check(&commit, "COMMIT")
    }

    /// Reads `count` chunks of `size` bytes, keeping up to `depth` requests in flight. Returns
    /// them in order.
    public func read(_ file: [UInt8], chunkSize: Int, count: Int, depth: Int = 16) throws -> [[UInt8]] {
        var result = [[UInt8]](repeating: [], count: count)
        var xidToIndex: [UInt32: Int] = [:]
        var next = 0
        var done = 0
        while done < count {
            while next < count, xidToIndex.count < depth {
                var args = XDRWriter()
                args.opaque(file); args.u64(UInt64(next * chunkSize)); args.u32(UInt32(chunkSize))
                let xid = try send(program: RPC.programNFS, procedure: NFSProcedure.read.rawValue, args.bytes)
                xidToIndex[xid] = next
                next += 1
            }
            let (xid, reader) = try receive()
            guard let index = xidToIndex.removeValue(forKey: xid) else { continue }
            var reply = reader
            try check(&reply, "READ")
            if try reply.bool() { _ = try reply.fixedOpaque(FileAttributes.encodedSize) }
            _ = try reply.u32() // count
            _ = try reply.bool() // eof
            result[index] = try reply.opaque()
            done += 1
        }
        return result
    }

    // MARK: - RPC

    private func creation(_ procedure: NFSProcedure, _ directory: [UInt8], _ name: String,
                          attributes: (inout XDRWriter) -> Void) throws -> [UInt8] {
        var reply = try nfs(procedure) { $0.opaque(directory); $0.string(name); attributes(&$0) }
        try check(&reply, "\(procedure) \(name)")
        guard try reply.bool() else { throw Failure(description: "\(procedure) returned no handle") }
        return try reply.opaque()
    }

    private func check(_ reply: inout XDRReader, _ what: String) throws {
        let status = try reply.u32()
        guard status == 0 else {
            let name = NFSStatus(rawValue: status).map { "\($0)" } ?? "\(status)"
            throw Failure(description: "\(what) failed on the server: NFS3ERR_\(name.uppercased()) (\(status))")
        }
    }

    private func nfs(_ procedure: NFSProcedure, _ build: (inout XDRWriter) -> Void) throws -> XDRReader {
        var args = XDRWriter()
        build(&args)
        return try call(program: RPC.programNFS, procedure: procedure.rawValue, args.bytes)
    }

    private func call(program: UInt32, procedure: UInt32, _ arguments: [UInt8]) throws -> XDRReader {
        let xid = try send(program: program, procedure: procedure, arguments)
        while true {
            let (replyXID, reader) = try receive()
            if replyXID == xid { return reader }
        }
    }

    private func receiveAny() throws -> XDRReader { try receive().1 }

    @discardableResult
    private func send(program: UInt32, procedure: UInt32, _ arguments: [UInt8]) throws -> UInt32 {
        let xid = nextXID
        nextXID += 1
        var message = XDRWriter(capacity: arguments.count + 128)
        message.u32(0)
        message.u32(xid); message.u32(0); message.u32(2)
        message.u32(program); message.u32(program == MobileDiskControl.program ? MobileDiskControl.version : 3); message.u32(procedure)
        var credential = XDRWriter()
        credential.u32(0); credential.string("mobiledisk"); credential.u32(getuid()); credential.u32(getgid()); credential.u32(0)
        message.u32(RPC.authSys); message.opaque(credential.bytes)
        message.u32(0); message.u32(0)
        message.appendRaw(arguments)
        RPC.finishRecord(&message)
        try message.bytes.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + sent, buffer.count - sent)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw Failure(description: "connection closed while sending") }
                sent += n
            }
        }
        return xid
    }

    private func receive() throws -> (UInt32, XDRReader) {
        var record: [UInt8] = []
        var last = false
        while !last {
            var header = XDRReader(try readExactly(4))
            let mark = try header.u32()
            last = mark & 0x8000_0000 != 0
            record += try readExactly(Int(mark & 0x7fff_ffff))
        }
        var reader = XDRReader(record)
        let xid = try reader.u32()
        guard try reader.u32() == 1, try reader.u32() == 0 else { throw Failure(description: "RPC call denied") }
        _ = try reader.u32(); _ = try reader.opaque()
        let accept = try reader.u32()
        guard accept == 0 else { throw Failure(description: "RPC call not accepted (\(accept))") }
        return (xid, reader)
    }

    private func readExactly(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var total = 0
        while total < count {
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + total, count - total) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw Failure(description: "connection closed by the server") }
            total += n
        }
        return bytes
    }
}
