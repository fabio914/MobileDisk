import Foundation
import Network
import XCTest
@testable import NFSServer

/// Runs the server on a temporary folder and talks to it with raw RPC calls over TCP, the way
/// the Mac's NFS client does.
final class NFSServerTests: XCTestCase {
    private var root: URL!
    private var server: NFSServer!
    private var client: RPCClient!
    private var port: UInt16 = 0

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nfs-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try startServer(remote: false, code: nil)
    }

    override func tearDown() {
        client?.close()
        server?.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func startServer(remote: Bool, code: String?) throws {
        client?.close()
        server?.stop()
        port = UInt16.random(in: 40000...48000)
        server = try NFSServer(configuration: .init(rootURL: root, port: port, allowRemoteClients: remote, accessCode: code))
        let ready = expectation(description: "ready")
        server.stateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        server.start()
        wait(for: [ready], timeout: 5)
        client = try RPCClient(port: port)
    }

    // MARK: - Calls

    private func mount(_ path: String = "/") throws -> (status: UInt32, handle: [UInt8]) {
        var args = XDRWriter()
        args.string(path)
        var reply = try client.call(program: RPC.programMount, version: 3, procedure: 1, arguments: args.bytes)
        let status = try reply.u32()
        guard status == 0 else { return (status, []) }
        return (status, try reply.opaque())
    }

    private func nfs(_ procedure: NFSProcedure, _ build: (inout XDRWriter) -> Void) throws -> XDRReader {
        var args = XDRWriter()
        build(&args)
        return try client.call(program: RPC.programNFS, version: 3, procedure: procedure.rawValue, arguments: args.bytes)
    }

    private func skipPostOpAttributes(_ reader: inout XDRReader) throws -> FileAttributesView? {
        guard try reader.bool() else { return nil }
        return try FileAttributesView(&reader)
    }

    private func skipWcc(_ reader: inout XDRReader) throws {
        if try reader.bool() { _ = try reader.fixedOpaque(24) }
        _ = try skipPostOpAttributes(&reader)
    }

    private func lookup(_ directory: [UInt8], _ name: String) throws -> (UInt32, [UInt8]) {
        var reply = try nfs(.lookup) { $0.opaque(directory); $0.string(name) }
        let status = try reply.u32()
        return status == 0 ? (status, try reply.opaque()) : (status, [])
    }

    private func create(_ directory: [UInt8], _ name: String) throws -> [UInt8] {
        var reply = try nfs(.create) {
            $0.opaque(directory); $0.string(name)
            $0.u32(1) // GUARDED
            $0.bool(true); $0.u32(0o644) // mode
            $0.bool(false); $0.bool(false); $0.bool(false) // uid, gid, size
            $0.u32(0); $0.u32(0) // times
        }
        XCTAssertEqual(try reply.u32(), 0)
        XCTAssertTrue(try reply.bool())
        return try reply.opaque()
    }

    private func write(_ file: [UInt8], offset: UInt64, _ data: [UInt8]) throws -> UInt32 {
        var reply = try nfs(.write) {
            $0.opaque(file); $0.u64(offset); $0.u32(UInt32(data.count)); $0.u32(0); $0.opaque(data)
        }
        return try reply.u32()
    }

    private func read(_ file: [UInt8], offset: UInt64, count: UInt32) throws -> (data: [UInt8], eof: Bool) {
        var reply = try nfs(.read) { $0.opaque(file); $0.u64(offset); $0.u32(count) }
        XCTAssertEqual(try reply.u32(), 0)
        _ = try skipPostOpAttributes(&reply)
        _ = try reply.u32()
        let eof = try reply.bool()
        return (try reply.opaque(), eof)
    }

    private func readDirectoryPlus(_ directory: [UInt8], maxCount: UInt32 = 65536) throws -> [String] {
        var names: [String] = []
        var cookie: UInt64 = 0
        var verifier: UInt64 = 0
        while true {
            var reply = try nfs(.readdirplus) {
                $0.opaque(directory); $0.u64(cookie); $0.u64(verifier); $0.u32(maxCount / 2); $0.u32(maxCount)
            }
            XCTAssertEqual(try reply.u32(), 0)
            _ = try skipPostOpAttributes(&reply)
            verifier = try reply.u64()
            while try reply.bool() {
                _ = try reply.u64()
                names.append(try reply.string())
                cookie = try reply.u64()
                _ = try skipPostOpAttributes(&reply)
                if try reply.bool() { _ = try reply.opaque() }
            }
            if try reply.bool() { return names }
        }
    }

    // MARK: - Tests

    func testMountAndGetAttributes() throws {
        let (status, root) = try mount()
        XCTAssertEqual(status, 0)
        XCTAssertEqual(root.count, 16)
        var reply = try nfs(.getattr) { $0.opaque(root) }
        XCTAssertEqual(try reply.u32(), 0)
        let attributes = try FileAttributesView(&reply)
        XCTAssertEqual(attributes.type, 2)
    }

    func testCreateWriteReadRoundTrip() throws {
        let root = try mount().handle
        let file = try create(root, "big.bin")
        let data = (0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        XCTAssertEqual(try write(file, offset: 0, data), 0)
        XCTAssertEqual(try write(file, offset: UInt64(data.count), Array(data.prefix(1000))), 0)

        let first = try read(file, offset: 0, count: 1 << 20)
        XCTAssertEqual(first.data, data)
        XCTAssertFalse(first.eof)
        let rest = try read(file, offset: 1 << 20, count: 1 << 20)
        XCTAssertEqual(rest.data, Array(data.prefix(1000)))
        XCTAssertTrue(rest.eof)

        let onDisk = try Data(contentsOf: self.root.appendingPathComponent("big.bin"))
        XCTAssertEqual(onDisk.count, (1 << 20) + 1000)

        var commit = try nfs(.commit) { $0.opaque(file); $0.u64(0); $0.u32(0) }
        XCTAssertEqual(try commit.u32(), 0)
    }

    func testGuardedCreateRefusesExistingFile() throws {
        let root = try mount().handle
        _ = try create(root, "a.txt")
        var reply = try nfs(.create) {
            $0.opaque(root); $0.string("a.txt"); $0.u32(1)
            $0.bool(false); $0.bool(false); $0.bool(false); $0.bool(false); $0.u32(0); $0.u32(0)
        }
        XCTAssertEqual(try reply.u32(), NFSStatus.exist.rawValue)
    }

    func testDirectoriesRenameAndRemove() throws {
        let root = try mount().handle
        var mkdir = try nfs(.mkdir) {
            $0.opaque(root); $0.string("folder")
            $0.bool(false); $0.bool(false); $0.bool(false); $0.bool(false); $0.u32(0); $0.u32(0)
        }
        XCTAssertEqual(try mkdir.u32(), 0)
        XCTAssertTrue(try mkdir.bool())
        let folder = try mkdir.opaque()
        let file = try create(folder, "inside.txt")
        XCTAssertEqual(try write(file, offset: 0, Array("hi".utf8)), 0)

        // Renaming the folder keeps the handle of the file inside it valid.
        var rename = try nfs(.rename) { $0.opaque(root); $0.string("folder"); $0.opaque(root); $0.string("renamed") }
        XCTAssertEqual(try rename.u32(), 0)
        XCTAssertEqual(try read(file, offset: 0, count: 100).data, Array("hi".utf8))
        XCTAssertEqual(try lookup(root, "folder").0, NFSStatus.noent.rawValue)
        XCTAssertEqual(try lookup(root, "renamed").0, 0)

        // A folder with something in it can't be removed.
        var rmdir = try nfs(.rmdir) { $0.opaque(root); $0.string("renamed") }
        XCTAssertEqual(try rmdir.u32(), NFSStatus.notempty.rawValue)

        var remove = try nfs(.remove) { $0.opaque(folder); $0.string("inside.txt") }
        XCTAssertEqual(try remove.u32(), 0)
        var getattr = try nfs(.getattr) { $0.opaque(file) }
        XCTAssertEqual(try getattr.u32(), NFSStatus.stale.rawValue)

        rmdir = try nfs(.rmdir) { $0.opaque(root); $0.string("renamed") }
        XCTAssertEqual(try rmdir.u32(), 0)
        XCTAssertEqual(try readDirectoryPlus(root), [])
    }

    func testReadDirectoryPagesThroughManyEntries() throws {
        let root = try mount().handle
        let names = (0..<500).map { String(format: "file-%03d.txt", $0) }
        for name in names {
            FileManager.default.createFile(atPath: self.root.appendingPathComponent(name).path, contents: Data())
        }
        // A small maxCount forces many pages.
        XCTAssertEqual(try readDirectoryPlus(root, maxCount: 4096), names)
    }

    func testSetAttributesTruncatesAndSetsMode() throws {
        let root = try mount().handle
        let file = try create(root, "t.txt")
        XCTAssertEqual(try write(file, offset: 0, Array(repeating: 7, count: 5000)), 0)
        var reply = try nfs(.setattr) {
            $0.opaque(file)
            $0.bool(true); $0.u32(0o600)
            $0.bool(false); $0.bool(false)
            $0.bool(true); $0.u64(10)
            $0.u32(0); $0.u32(2); $0.u32(1_000_000); $0.u32(0) // mtime set by client
            $0.bool(false) // no guard
        }
        XCTAssertEqual(try reply.u32(), 0)
        var st = stat()
        XCTAssertEqual(lstat(self.root.appendingPathComponent("t.txt").path, &st), 0)
        XCTAssertEqual(st.st_size, 10)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(st.st_mtimespec.tv_sec, 1_000_000)
    }

    func testSymbolicLinks() throws {
        let root = try mount().handle
        var reply = try nfs(.symlink) {
            $0.opaque(root); $0.string("link")
            $0.bool(false); $0.bool(false); $0.bool(false); $0.bool(false); $0.u32(0); $0.u32(0)
            $0.string("target/path")
        }
        XCTAssertEqual(try reply.u32(), 0)
        XCTAssertTrue(try reply.bool())
        let link = try reply.opaque()
        var readlink = try nfs(.readlink) { $0.opaque(link) }
        XCTAssertEqual(try readlink.u32(), 0)
        _ = try skipPostOpAttributes(&readlink)
        XCTAssertEqual(try readlink.string(), "target/path")
    }

    func testNamesCannotEscapeTheExport() throws {
        let root = try mount().handle
        XCTAssertEqual(try lookup(root, "..").1, root) // the root's parent is the root
        XCTAssertNotEqual(try lookup(root, "../etc").0, 0)
        var reply = try nfs(.create) {
            $0.opaque(root); $0.string("a/b"); $0.u32(0)
            $0.bool(false); $0.bool(false); $0.bool(false); $0.bool(false); $0.u32(0); $0.u32(0)
        }
        XCTAssertEqual(try reply.u32(), NFSStatus.inval.rawValue)
    }

    func testForgedHandlesAreRejected() throws {
        let root = try mount().handle
        var forged = root
        forged[0] ^= 0xff
        var reply = try nfs(.getattr) { $0.opaque(forged) }
        XCTAssertEqual(try reply.u32(), NFSStatus.stale.rawValue)
        reply = try nfs(.getattr) { $0.opaque([1, 2, 3]) }
        XCTAssertEqual(try reply.u32(), NFSStatus.badhandle.rawValue)
    }

    func testFileSystemStatistics() throws {
        let root = try mount().handle
        var reply = try nfs(.fsstat) { $0.opaque(root) }
        XCTAssertEqual(try reply.u32(), 0)
        _ = try skipPostOpAttributes(&reply)
        let total = try reply.u64()
        let free = try reply.u64()
        XCTAssertGreaterThan(total, 0)
        XCTAssertLessThanOrEqual(free, total)
    }

    func testAccessCodeIsRequiredForAnyPathButRootOverLoopback() throws {
        try startServer(remote: true, code: "SECRET42")
        XCTAssertEqual(try mount("/").status, 0) // loopback is trusted
        XCTAssertEqual(try mount("/secret42").status, 0) // codes are case-insensitive
        XCTAssertEqual(try mount("/WRONG").status, 13)
    }

    func testPipelinedRequestsAllGetAnswers() throws {
        let root = try mount().handle
        let file = try create(root, "p.bin")
        let chunk = [UInt8](repeating: 0xAB, count: 256 * 1024)
        // Send 16 writes without waiting, then collect the replies (in any order).
        var xids: Set<UInt32> = []
        for index in 0..<16 {
            var args = XDRWriter()
            args.opaque(file); args.u64(UInt64(index * chunk.count)); args.u32(UInt32(chunk.count)); args.u32(0)
            args.opaque(chunk)
            xids.insert(try client.send(program: RPC.programNFS, version: 3, procedure: NFSProcedure.write.rawValue, arguments: args.bytes))
        }
        for _ in 0..<16 {
            var (xid, reply) = try client.receive()
            XCTAssertTrue(xids.remove(xid) != nil)
            XCTAssertEqual(try reply.u32(), 0)
        }
        let size = try FileManager.default.attributesOfItem(atPath: self.root.appendingPathComponent("p.bin").path)[.size] as? Int
        XCTAssertEqual(size, 16 * chunk.count)
    }
}

/// The fields of fattr3 the tests look at.
struct FileAttributesView {
    let type: UInt32
    let size: UInt64

    init(_ reader: inout XDRReader) throws {
        type = try reader.u32()
        _ = try reader.u32() // mode
        _ = try reader.u32() // nlink
        _ = try reader.u32() // uid
        _ = try reader.u32() // gid
        size = try reader.u64()
        _ = try reader.fixedOpaque(84 - 28)
    }
}

/// A blocking RPC-over-TCP client for the tests.
final class RPCClient {
    private let fd: Int32
    private var nextXID: UInt32 = 1

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { throw NFSStatus(errno: errno) }
    }

    func close() { Darwin.close(fd) }

    func call(program: UInt32, version: UInt32, procedure: UInt32, arguments: [UInt8]) throws -> XDRReader {
        let xid = try send(program: program, version: version, procedure: procedure, arguments: arguments)
        let (replyXID, reader) = try receive()
        XCTAssertEqual(replyXID, xid)
        return reader
    }

    func send(program: UInt32, version: UInt32, procedure: UInt32, arguments: [UInt8]) throws -> UInt32 {
        let xid = nextXID
        nextXID += 1
        var message = XDRWriter()
        message.u32(0) // record mark
        message.u32(xid)
        message.u32(0) // CALL
        message.u32(2)
        message.u32(program)
        message.u32(version)
        message.u32(procedure)
        // AUTH_SYS credentials for uid 501, gid 20.
        var credential = XDRWriter()
        credential.u32(0); credential.string("test"); credential.u32(501); credential.u32(20); credential.u32(0)
        message.u32(RPC.authSys)
        message.opaque(credential.bytes)
        message.u32(0); message.u32(0)
        message.appendRaw(arguments)
        RPC.finishRecord(&message)
        try message.bytes.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + sent, buffer.count - sent)
                guard n > 0 else { throw NFSStatus.io }
                sent += n
            }
        }
        return xid
    }

    /// Reads one reply; returns its xid and a reader positioned at the procedure's results.
    func receive() throws -> (UInt32, XDRReader) {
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
        XCTAssertEqual(try reader.u32(), 1) // REPLY
        XCTAssertEqual(try reader.u32(), 0) // accepted
        _ = try reader.u32(); _ = try reader.opaque() // verifier
        XCTAssertEqual(try reader.u32(), 0) // SUCCESS
        return (xid, reader)
    }

    private func readExactly(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var total = 0
        while total < count {
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + total, count - total) }
            guard n > 0 else { throw NFSStatus.io }
            total += n
        }
        return bytes
    }
}
