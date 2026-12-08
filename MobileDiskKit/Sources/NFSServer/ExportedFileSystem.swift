import Foundation

/// The exported folder, as NFS sees it: file handles, attributes, and every file operation.
///
/// A file handle is 16 bytes: an 8-byte secret chosen when the server starts, then the file's
/// inode number. The secret means a client can only get handles through MOUNT (which checks the
/// access code for clients that aren't on the USB link), and old handles from an earlier run are
/// rejected as stale instead of pointing at the wrong file.
///
/// Paths are found through a table of nodes (inode -> parent inode + name), learned as clients
/// look names up. Because each node only stores its parent, renaming a folder keeps every handle
/// inside it valid.
final class ExportedFileSystem {
    static let handleLength = 16

    let rootPath: String
    let rootID: UInt64
    let fsid: UInt64
    let caseInsensitive: Bool
    /// Changes every run; clients use it to notice that unstable writes may have been lost.
    let writeVerifier: [UInt8]

    private let secret: [UInt8]
    private let lock = NSLock()
    private var nodes: [UInt64: Node] = [:]
    private var directorySnapshots: [UInt64: DirectorySnapshot] = [:]
    private var snapshotOrder: [UInt64] = []
    private var nextSnapshotVerifier: UInt64 = 1
    private var ownerUID: UInt32 = 501
    private var ownerGID: UInt32 = 20
    private var ownerIsSet = false

    private struct Node {
        var parent: UInt64
        var name: String
    }

    private struct DirectorySnapshot {
        var verifier: UInt64
        var names: [String]
    }

    init(rootURL: URL) throws {
        let path = rootURL.standardizedFileURL.resolvingSymlinksInPath().path
        var st = stat()
        guard lstat(path, &st) == 0 else { throw NFSStatus(errno: errno) }
        guard st.st_mode & S_IFMT == S_IFDIR else { throw NFSStatus.notdir }
        rootPath = path
        rootID = st.st_ino
        fsid = UInt64(UInt32(bitPattern: st.st_dev))
        caseInsensitive = pathconf(path, _PC_CASE_SENSITIVE) == 0
        secret = (0..<8).map { _ in UInt8.random(in: 0...255) }
        writeVerifier = (0..<8).map { _ in UInt8.random(in: 0...255) }
        nodes[rootID] = Node(parent: rootID, name: "")
    }

    // MARK: - Ownership

    /// Files are reported as owned by the Mac user who mounted the disk, so Finder lets them edit
    /// everything. (The app's files all belong to the app's own user on the device.)
    func noteCaller(uid: UInt32?, gid: UInt32?, isMount: Bool) {
        guard let uid, let gid, uid != 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if isMount || !ownerIsSet {
            ownerUID = uid
            ownerGID = gid
            ownerIsSet = true
        }
    }

    // MARK: - Handles

    var rootHandle: [UInt8] { handle(for: rootID) }

    func handle(for id: UInt64) -> [UInt8] {
        var bytes = secret
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: id >> UInt64(shift)))
        }
        return bytes
    }

    private func id(from handle: [UInt8]) -> UInt64? {
        guard handle.count == Self.handleLength, handle.prefix(8).elementsEqual(secret) else {
            return nil
        }
        return handle.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    /// A resolved file handle.
    struct Item {
        let id: UInt64
        let path: String
        let attributes: FileAttributes
    }

    func resolve(_ handle: [UInt8]) throws -> Item {
        guard let id = id(from: handle) else {
            // Wrong length means a malformed handle; the right length with the wrong secret is a
            // handle from an earlier run of the server.
            throw handle.count == Self.handleLength ? NFSStatus.stale : NFSStatus.badhandle
        }
        guard let path = path(for: id) else { throw NFSStatus.stale }
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if errno == ENOENT { forget(id) }
            throw NFSStatus.stale
        }
        guard st.st_ino == id else { throw NFSStatus.stale }
        return Item(id: id, path: path, attributes: attributes(st))
    }

    func resolveDirectory(_ handle: [UInt8]) throws -> Item {
        let item = try resolve(handle)
        guard item.attributes.isDirectory else { throw NFSStatus.notdir }
        return item
    }

    private func path(for id: UInt64) -> String? {
        lock.lock()
        defer { lock.unlock() }
        var components: [String] = []
        var current = id
        while current != rootID {
            guard let node = nodes[current], components.count < 4096 else { return nil }
            components.append(node.name)
            current = node.parent
        }
        if components.isEmpty { return rootPath }
        return rootPath + "/" + components.reversed().joined(separator: "/")
    }

    private func register(_ id: UInt64, parent: UInt64, name: String) {
        guard id != rootID else { return }
        lock.lock()
        nodes[id] = Node(parent: parent, name: name)
        lock.unlock()
    }

    private func forget(_ id: UInt64) {
        guard id != rootID else { return }
        lock.lock()
        nodes[id] = nil
        lock.unlock()
    }

    func parentID(of id: UInt64) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return nodes[id]?.parent ?? rootID
    }

    // MARK: - Attributes

    func attributes(_ st: stat) -> FileAttributes {
        lock.lock()
        let uid = ownerUID
        let gid = ownerGID
        lock.unlock()
        return FileAttributes(st, uid: uid, gid: gid)
    }

    func attributes(atPath path: String) -> FileAttributes? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return attributes(st)
    }

    func currentAttributes(of item: Item) -> FileAttributes? { attributes(atPath: item.path) }

    // MARK: - Names

    private func childPath(_ directory: Item, _ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw name.isEmpty ? NFSStatus.noent : NFSStatus.inval
        }
        guard name.utf8.count <= 255 else { throw NFSStatus.nametoolong }
        return directory.path == "/" ? "/" + name : directory.path + "/" + name
    }

    func lookup(_ directory: Item, name: String) throws -> Item {
        guard directory.attributes.isDirectory else { throw NFSStatus.notdir }
        if name == "." { return directory }
        if name == ".." {
            let parent = directory.id == rootID ? rootID : parentID(of: directory.id)
            return try resolve(handle(for: parent))
        }
        let path = try childPath(directory, name)
        var st = stat()
        guard lstat(path, &st) == 0 else { throw NFSStatus(errno: errno) }
        register(st.st_ino, parent: directory.id, name: name)
        return Item(id: st.st_ino, path: path, attributes: attributes(st))
    }

    // MARK: - Creating and removing

    enum CreateMode {
        case unchecked(SetAttributes)
        case guarded(SetAttributes)
        case exclusive(verifier: [UInt8])
    }

    func create(in directory: Item, name: String, mode createMode: CreateMode) throws -> Item {
        let path = try childPath(directory, name)
        var flags = O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC
        var setAttributes = SetAttributes()
        var exclusiveTimes: NFSTime?
        switch createMode {
        case .unchecked(let attributes):
            setAttributes = attributes
        case .guarded(let attributes):
            setAttributes = attributes
            flags |= O_EXCL
        case .exclusive(let verifier):
            flags |= O_EXCL
            var reader = XDRReader(verifier)
            let seconds = (try? reader.u32()) ?? 0
            let nanoseconds = ((try? reader.u32()) ?? 0) % 1_000_000_000
            exclusiveTimes = NFSTime(seconds: seconds, nanoseconds: nanoseconds)
        }
        let permissions = mode_t(setAttributes.mode ?? 0o644) & 0o7777
        let fd = open(path, flags, permissions)
        if fd < 0 {
            let error = errno
            // A retransmitted exclusive create finds the file it made, marked with its verifier.
            if error == EEXIST, let exclusiveTimes, let existing = attributes(atPath: path),
               existing.atime == exclusiveTimes, existing.isRegularFile {
                var st = stat()
                lstat(path, &st)
                register(st.st_ino, parent: directory.id, name: name)
                return Item(id: st.st_ino, path: path, attributes: existing)
            }
            throw NFSStatus(errno: error)
        }
        close(fd)
        if let exclusiveTimes {
            var times = [exclusiveTimes.timespec, exclusiveTimes.timespec]
            utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW)
        } else {
            setAttributes.mode = nil // applied by open
            try apply(setAttributes, toPath: path, isRegularFile: true)
        }
        return try registeredItem(atPath: path, parent: directory.id, name: name)
    }

    func makeDirectory(in directory: Item, name: String, attributes setAttributes: SetAttributes) throws -> Item {
        let path = try childPath(directory, name)
        guard mkdir(path, mode_t(setAttributes.mode ?? 0o755) & 0o7777) == 0 else {
            throw NFSStatus(errno: errno)
        }
        var remaining = setAttributes
        remaining.mode = nil
        remaining.size = nil
        try apply(remaining, toPath: path, isRegularFile: false)
        return try registeredItem(atPath: path, parent: directory.id, name: name)
    }

    func makeSymbolicLink(in directory: Item, name: String, target: String) throws -> Item {
        let path = try childPath(directory, name)
        guard symlink(target, path) == 0 else { throw NFSStatus(errno: errno) }
        return try registeredItem(atPath: path, parent: directory.id, name: name)
    }

    func readLink(_ item: Item) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(item.path, &buffer, Int(PATH_MAX))
        guard count >= 0 else { throw NFSStatus(errno: errno) }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func remove(in directory: Item, name: String, isDirectory: Bool) throws {
        let path = try childPath(directory, name)
        var st = stat()
        let existed = lstat(path, &st) == 0
        let result = isDirectory ? rmdir(path) : unlink(path)
        guard result == 0 else {
            let error = errno
            if !isDirectory, error == EPERM, existed, st.st_mode & S_IFMT == S_IFDIR {
                throw NFSStatus.isdir
            }
            throw NFSStatus(errno: error)
        }
        if existed, st.st_nlink <= 1 || isDirectory { forget(st.st_ino) }
    }

    func rename(from source: Item, name sourceName: String, to destination: Item, name destinationName: String) throws {
        let sourcePath = try childPath(source, sourceName)
        let destinationPath = try childPath(destination, destinationName)
        var sourceStat = stat()
        guard lstat(sourcePath, &sourceStat) == 0 else { throw NFSStatus(errno: errno) }
        var destinationStat = stat()
        let replaced = lstat(destinationPath, &destinationStat) == 0 ? destinationStat.st_ino : nil
        guard Darwin.rename(sourcePath, destinationPath) == 0 else { throw NFSStatus(errno: errno) }
        if let replaced, replaced != sourceStat.st_ino { forget(replaced) }
        register(sourceStat.st_ino, parent: destination.id, name: destinationName)
    }

    private func registeredItem(atPath path: String, parent: UInt64, name: String) throws -> Item {
        var st = stat()
        guard lstat(path, &st) == 0 else { throw NFSStatus(errno: errno) }
        register(st.st_ino, parent: parent, name: name)
        return Item(id: st.st_ino, path: path, attributes: attributes(st))
    }

    // MARK: - Attributes

    func setAttributes(_ setAttributes: SetAttributes, of item: Item) throws {
        if setAttributes.size != nil {
            if item.attributes.isDirectory { throw NFSStatus.isdir }
            if !item.attributes.isRegularFile { throw NFSStatus.inval }
        }
        try apply(setAttributes, toPath: item.path, isRegularFile: item.attributes.isRegularFile,
                  isSymbolicLink: item.attributes.type == 5)
    }

    private func apply(_ attributes: SetAttributes, toPath path: String, isRegularFile: Bool,
                       isSymbolicLink: Bool = false) throws {
        if let mode = attributes.mode, !isSymbolicLink {
            guard chmod(path, mode_t(mode) & 0o7777) == 0 else { throw NFSStatus(errno: errno) }
        }
        // Ownership can't change on the device; it's ignored rather than refused, so tools that
        // copy ownership (cp -p, rsync -a) keep working.
        if let size = attributes.size, isRegularFile {
            guard truncate(path, off_t(size)) == 0 else { throw NFSStatus(errno: errno) }
        }
        let omit = timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
        let now = timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))
        func spec(_ change: SetAttributes.TimeChange) -> timespec {
            switch change {
            case .dontChange: return omit
            case .serverTime: return now
            case .clientTime(let time): return time.timespec
            }
        }
        var times = [spec(attributes.atime), spec(attributes.mtime)]
        if times[0].tv_nsec != omit.tv_nsec || times[1].tv_nsec != omit.tv_nsec {
            guard utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw NFSStatus(errno: errno)
            }
        }
    }

    // MARK: - Reading and writing

    /// Reads into `buffer` from `offset`. Returns the number of bytes read.
    func read(_ item: Item, offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard item.attributes.isRegularFile else {
            throw item.attributes.isDirectory ? NFSStatus.isdir : NFSStatus.inval
        }
        let fd = open(item.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NFSStatus(errno: errno) }
        defer { close(fd) }
        var total = 0
        while total < buffer.count {
            let count = pread(fd, buffer.baseAddress! + total, buffer.count - total, off_t(offset) + off_t(total))
            if count < 0 {
                if errno == EINTR { continue }
                throw NFSStatus(errno: errno)
            }
            if count == 0 { break }
            total += count
        }
        return total
    }

    /// Writes `data` at `offset`. `sync` flushes it to storage before returning.
    func write(_ item: Item, offset: UInt64, data: ArraySlice<UInt8>, sync: Bool) throws {
        guard item.attributes.isRegularFile else {
            throw item.attributes.isDirectory ? NFSStatus.isdir : NFSStatus.inval
        }
        let fd = open(item.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NFSStatus(errno: errno) }
        defer { close(fd) }
        try data.withUnsafeBytes { buffer in
            var total = 0
            while total < buffer.count {
                let count = pwrite(fd, buffer.baseAddress! + total, buffer.count - total, off_t(offset) + off_t(total))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw NFSStatus(errno: errno)
                }
                total += count
            }
        }
        if sync, fsync(fd) != 0 { throw NFSStatus(errno: errno) }
    }

    func commit(_ item: Item) throws {
        guard item.attributes.isRegularFile else { return }
        let fd = open(item.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NFSStatus(errno: errno) }
        defer { close(fd) }
        if fsync(fd) != 0 { throw NFSStatus(errno: errno) }
    }

    // MARK: - Directories

    /// The names in a directory, from a snapshot taken when the client starts reading it
    /// (cookie 0). Later pages come from the same snapshot, so entries don't shift or repeat
    /// while a client removes files as it reads.
    func directoryNames(_ directory: Item, cookie: UInt64, verifier: UInt64) throws -> (names: [String], verifier: UInt64) {
        lock.lock()
        if cookie != 0, let snapshot = directorySnapshots[directory.id], snapshot.verifier == verifier {
            lock.unlock()
            return (snapshot.names, snapshot.verifier)
        }
        lock.unlock()

        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        } catch {
            throw NFSStatus.io
        }

        lock.lock()
        defer { lock.unlock() }
        let newVerifier = nextSnapshotVerifier
        nextSnapshotVerifier += 1
        directorySnapshots[directory.id] = DirectorySnapshot(verifier: newVerifier, names: names)
        snapshotOrder.removeAll { $0 == directory.id }
        snapshotOrder.append(directory.id)
        if snapshotOrder.count > 64 {
            directorySnapshots[snapshotOrder.removeFirst()] = nil
        }
        return (names, newVerifier)
    }

    /// The entry for `name` in `directory`, registering its handle. Nil if it has gone.
    func entry(in directory: Item, name: String) -> Item? {
        let path = directory.path == "/" ? "/" + name : directory.path + "/" + name
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        register(st.st_ino, parent: directory.id, name: name)
        return Item(id: st.st_ino, path: path, attributes: attributes(st))
    }

    // MARK: - Volume

    struct VolumeStatistics {
        var totalBytes: UInt64
        var freeBytes: UInt64
        var availableBytes: UInt64
        var totalFiles: UInt64
        var freeFiles: UInt64
    }

    private let importantCapacity = LockedValue<(value: UInt64?, updated: Date?, refreshing: Bool)>((nil, nil, false))
    private static let importantCapacityLifetime: TimeInterval = 30

    /// The cached "available for important usage" capacity; starts a background refresh when
    /// it's missing or older than 30 seconds. Never waits for the refresh.
    private func importantUsageCapacity() -> UInt64? {
        let current = importantCapacity.value
        let stale = current.updated.map { Date().timeIntervalSince($0) > Self.importantCapacityLifetime } ?? true
        if stale && !current.refreshing {
            importantCapacity.value = (current.value, current.updated, true)
            let url = URL(fileURLWithPath: rootPath)
            DispatchQueue.global(qos: .utility).async { [importantCapacity] in
                let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                let value = values?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? UInt64($0) : nil }
                importantCapacity.value = (value, Date(), false)
            }
        }
        return current.value
    }

    func volumeStatistics() throws -> VolumeStatistics {
        var fs = statfs()
        guard statfs(rootPath, &fs) == 0 else { throw NFSStatus(errno: errno) }
        let blockSize = UInt64(fs.f_bsize)
        var statistics = VolumeStatistics(
            totalBytes: UInt64(fs.f_blocks) * blockSize,
            freeBytes: UInt64(fs.f_bfree) * blockSize,
            availableBytes: UInt64(fs.f_bavail) * blockSize,
            totalFiles: UInt64(fs.f_files),
            freeFiles: UInt64(fs.f_ffree)
        )
        // On iOS, space the system can purge (caches, offloaded apps) counts as available for
        // things the user asked for. Working that out can take seconds, and clients ask for
        // free space very often (a disk image checks before many writes), so FSSTAT answers
        // from the last known value and refreshes it in the background.
        if let important = importantUsageCapacity(), important > statistics.availableBytes {
            statistics.availableBytes = important
            statistics.freeBytes = max(statistics.freeBytes, important)
        }
        return statistics
    }
}
