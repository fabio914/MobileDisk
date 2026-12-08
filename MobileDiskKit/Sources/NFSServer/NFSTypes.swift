import Foundation

/// nfsstat3 (RFC 1813, section 2.6).
enum NFSStatus: UInt32, Error {
    case ok = 0
    case perm = 1
    case noent = 2
    case io = 5
    case nxio = 6
    case acces = 13
    case exist = 17
    case xdev = 18
    case nodev = 19
    case notdir = 20
    case isdir = 21
    case inval = 22
    case fbig = 27
    case nospc = 28
    case rofs = 30
    case mlink = 31
    case nametoolong = 63
    case notempty = 66
    case dquot = 69
    case stale = 70
    case badhandle = 10001
    case notSync = 10002
    case badCookie = 10003
    case notsupp = 10004
    case toosmall = 10005
    case serverfault = 10006

    init(errno code: Int32) {
        switch code {
        case EPERM: self = .perm
        case ENOENT: self = .noent
        case EIO: self = .io
        case ENXIO: self = .nxio
        case EACCES: self = .acces
        case EEXIST: self = .exist
        case EXDEV: self = .xdev
        case ENODEV: self = .nodev
        case ENOTDIR: self = .notdir
        case EISDIR: self = .isdir
        case EINVAL: self = .inval
        case EFBIG: self = .fbig
        case ENOSPC: self = .nospc
        case EROFS: self = .rofs
        case EMLINK: self = .mlink
        case ENAMETOOLONG: self = .nametoolong
        case ENOTEMPTY: self = .notempty
        case EDQUOT: self = .dquot
        case ELOOP: self = .inval
        case ENOTSUP: self = .notsupp
        default: self = .io
        }
    }
}

/// NFSv3 procedure numbers.
enum NFSProcedure: UInt32 {
    case null = 0, getattr, setattr, lookup, access, readlink, read, write, create, mkdir, symlink,
         mknod, remove, rmdir, rename, link, readdir, readdirplus, fsstat, fsinfo, pathconf, commit
}

/// MOUNT version 3 procedure numbers.
enum MountProcedure: UInt32 {
    case null = 0, mnt, dump, umnt, umntall, export
}

enum NFSAccess {
    static let read: UInt32 = 0x01
    static let lookup: UInt32 = 0x02
    static let modify: UInt32 = 0x04
    static let extend: UInt32 = 0x08
    static let delete: UInt32 = 0x10
    static let execute: UInt32 = 0x20
}

struct NFSTime: Equatable {
    var seconds: UInt32
    var nanoseconds: UInt32

    init(seconds: UInt32, nanoseconds: UInt32) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    init(_ time: timespec) {
        seconds = UInt32(truncatingIfNeeded: time.tv_sec)
        nanoseconds = UInt32(truncatingIfNeeded: time.tv_nsec)
    }

    var timespec: Darwin.timespec {
        Darwin.timespec(tv_sec: Int(seconds), tv_nsec: Int(nanoseconds))
    }

    init(from reader: inout XDRReader) throws {
        seconds = try reader.u32()
        nanoseconds = try reader.u32()
    }

    func encode(to writer: inout XDRWriter) {
        writer.u32(seconds)
        writer.u32(nanoseconds)
    }
}

/// fattr3: the attributes of a file, from lstat.
struct FileAttributes {
    static let encodedSize = 84

    var type: UInt32
    var mode: UInt32
    var nlink: UInt32
    var uid: UInt32
    var gid: UInt32
    var size: UInt64
    var used: UInt64
    var rdevMajor: UInt32
    var rdevMinor: UInt32
    var fsid: UInt64
    var fileID: UInt64
    var atime: NFSTime
    var mtime: NFSTime
    var ctime: NFSTime

    var isDirectory: Bool { type == 2 }
    var isRegularFile: Bool { type == 1 }

    init(_ st: stat, uid: UInt32, gid: UInt32) {
        switch st.st_mode & S_IFMT {
        case S_IFREG: type = 1
        case S_IFDIR: type = 2
        case S_IFBLK: type = 3
        case S_IFCHR: type = 4
        case S_IFLNK: type = 5
        case S_IFSOCK: type = 6
        case S_IFIFO: type = 7
        default: type = 1
        }
        mode = UInt32(st.st_mode & 0o7777)
        nlink = UInt32(st.st_nlink)
        self.uid = uid
        self.gid = gid
        size = UInt64(max(st.st_size, 0))
        used = UInt64(max(st.st_blocks, 0)) * 512
        rdevMajor = UInt32(truncatingIfNeeded: (st.st_rdev >> 24) & 0xff)
        rdevMinor = UInt32(truncatingIfNeeded: st.st_rdev & 0xffffff)
        fsid = UInt64(UInt32(bitPattern: st.st_dev))
        fileID = st.st_ino
        atime = NFSTime(st.st_atimespec)
        mtime = NFSTime(st.st_mtimespec)
        ctime = NFSTime(st.st_ctimespec)
    }

    func encode(to writer: inout XDRWriter) {
        writer.u32(type)
        writer.u32(mode)
        writer.u32(nlink)
        writer.u32(uid)
        writer.u32(gid)
        writer.u64(size)
        writer.u64(used)
        writer.u32(rdevMajor)
        writer.u32(rdevMinor)
        writer.u64(fsid)
        writer.u64(fileID)
        atime.encode(to: &writer)
        mtime.encode(to: &writer)
        ctime.encode(to: &writer)
    }
}

/// The attributes kept from before an operation, for wcc_data (weak cache consistency).
struct PreOperationAttributes {
    var size: UInt64
    var mtime: NFSTime
    var ctime: NFSTime

    init(_ attributes: FileAttributes) {
        size = attributes.size
        mtime = attributes.mtime
        ctime = attributes.ctime
    }
}

extension XDRWriter {
    /// post_op_attr
    mutating func postOpAttributes(_ attributes: FileAttributes?) {
        if let attributes {
            bool(true)
            attributes.encode(to: &self)
        } else {
            bool(false)
        }
    }

    /// wcc_data
    mutating func wccData(before: PreOperationAttributes?, after: FileAttributes?) {
        if let before {
            bool(true)
            u64(before.size)
            before.mtime.encode(to: &self)
            before.ctime.encode(to: &self)
        } else {
            bool(false)
        }
        postOpAttributes(after)
    }

    /// post_op_fh3
    mutating func postOpHandle(_ handle: [UInt8]?) {
        if let handle {
            bool(true)
            opaque(handle)
        } else {
            bool(false)
        }
    }
}

/// sattr3: attributes a client asks to set.
struct SetAttributes {
    enum TimeChange {
        case dontChange
        case serverTime
        case clientTime(NFSTime)
    }

    var mode: UInt32?
    var uid: UInt32?
    var gid: UInt32?
    var size: UInt64?
    var atime: TimeChange = .dontChange
    var mtime: TimeChange = .dontChange

    init() {}

    init(from reader: inout XDRReader) throws {
        if try reader.bool() { mode = try reader.u32() }
        if try reader.bool() { uid = try reader.u32() }
        if try reader.bool() { gid = try reader.u32() }
        if try reader.bool() { size = try reader.u64() }
        atime = try Self.timeChange(from: &reader)
        mtime = try Self.timeChange(from: &reader)
    }

    private static func timeChange(from reader: inout XDRReader) throws -> TimeChange {
        switch try reader.u32() {
        case 1: return .serverTime
        case 2: return .clientTime(try NFSTime(from: &reader))
        default: return .dontChange
        }
    }
}
