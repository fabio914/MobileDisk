import Foundation

/// ONC RPC version 2 (RFC 5531) message handling, for calls carried over TCP.
enum RPC {
    static let programNFS: UInt32 = 100_003
    static let programMount: UInt32 = 100_005

    static let authNone: UInt32 = 0
    static let authSys: UInt32 = 1

    enum AcceptStatus: UInt32 {
        case success = 0
        case programUnavailable = 1
        case programMismatch = 2
        case procedureUnavailable = 3
        case garbageArguments = 4
        case systemError = 5
    }

    struct Call {
        let xid: UInt32
        let program: UInt32
        let version: UInt32
        let procedure: UInt32
        /// From AUTH_SYS credentials, if the caller sent them.
        let uid: UInt32?
        let gid: UInt32?
        var arguments: XDRReader
    }

    enum ParseError: Error {
        case notACall
        case unsupportedRPCVersion(xid: UInt32)
    }

    static func parseCall(_ bytes: [UInt8]) throws -> Call {
        var reader = XDRReader(bytes)
        let xid = try reader.u32()
        guard try reader.u32() == 0 else { throw ParseError.notACall }
        guard try reader.u32() == 2 else { throw ParseError.unsupportedRPCVersion(xid: xid) }
        let program = try reader.u32()
        let version = try reader.u32()
        let procedure = try reader.u32()

        let credentialFlavor = try reader.u32()
        let credential = try reader.opaque(max: 400)
        var uid: UInt32?
        var gid: UInt32?
        if credentialFlavor == authSys {
            var body = XDRReader(credential)
            _ = try? body.u32() // stamp
            _ = try? body.string(max: 255) // machine name
            uid = try? body.u32()
            gid = try? body.u32()
        }
        _ = try reader.u32() // verifier flavor
        _ = try reader.opaque(max: 400) // verifier body

        return Call(
            xid: xid, program: program, version: version, procedure: procedure,
            uid: uid, gid: gid, arguments: reader
        )
    }

    /// Starts a reply message. The first four bytes are left for the TCP record mark, which
    /// `finishRecord` fills in.
    static func acceptedReply(xid: UInt32, status: AcceptStatus, capacity: Int = 512) -> XDRWriter {
        var writer = XDRWriter(capacity: capacity)
        writer.u32(0) // record mark, filled in later
        writer.u32(xid)
        writer.u32(1) // REPLY
        writer.u32(0) // MSG_ACCEPTED
        writer.u32(authNone) // verifier
        writer.u32(0)
        writer.u32(status.rawValue)
        return writer
    }

    static func programMismatchReply(xid: UInt32, low: UInt32, high: UInt32) -> XDRWriter {
        var writer = acceptedReply(xid: xid, status: .programMismatch)
        writer.u32(low)
        writer.u32(high)
        return writer
    }

    static func rpcVersionMismatchReply(xid: UInt32) -> XDRWriter {
        var writer = XDRWriter()
        writer.u32(0)
        writer.u32(xid)
        writer.u32(1) // REPLY
        writer.u32(1) // MSG_DENIED
        writer.u32(0) // RPC_MISMATCH
        writer.u32(2)
        writer.u32(2)
        return writer
    }

    /// Fills in the record mark: a single, last fragment holding the whole message.
    static func finishRecord(_ writer: inout XDRWriter) {
        writer.setU32(0x8000_0000 | UInt32(writer.count - 4), at: 0)
    }
}
