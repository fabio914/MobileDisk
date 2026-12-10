import Foundation
import Network

/// Counters the app shows: connections, mounts and bytes moved.
public final class ServerStatistics {
    public struct Snapshot: Equatable {
        public var activeConnections = 0
        public var mounts = 0
        public var bytesRead: UInt64 = 0
        public var bytesWritten: UInt64 = 0
        public var requests: UInt64 = 0

        public init() {}
    }

    private let lock = NSLock()
    private var value = Snapshot()

    public init() {}

    public var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func update(_ change: (inout Snapshot) -> Void) {
        lock.lock()
        change(&value)
        lock.unlock()
    }

    func addRead(_ count: Int) { update { $0.bytesRead += UInt64(count) } }
    func addWritten(_ count: Int) { update { $0.bytesWritten += UInt64(count) } }
    func noteMount() { update { $0.mounts += 1 } }
}

/// An NFSv3 server that exports one folder over TCP.
///
/// NFS and MOUNT share one port, so a Mac mounts it with
/// `mount_nfs -o port=P,mountport=P,tcp,vers=3 host:/ /mount/point`.
///
/// - Clients on the loopback interface are trusted and mount `/`. On iOS that's USB through
///   usbmuxd, which delivers connections from the Mac to the device's loopback address.
/// - Clients on a wired interface (the USB network link iOS brings up with a Mac) are always
///   accepted, and must mount `/<access code>`. The Mac learns the code over usbmuxd.
/// - Other clients (Wi-Fi) are only accepted when `allowRemoteClients` is on, and must mount
///   `/<access code>`.
public final class NFSServer {
    public static let defaultPort: UInt16 = 49049
    public static let bonjourServiceType = "_mobiledisk._tcp"

    public struct Configuration {
        public var rootURL: URL
        public var port: UInt16
        public var allowRemoteClients: Bool
        public var accessCode: String?
        /// Bonjour name for Wi-Fi discovery. Only advertised when remote clients are allowed.
        public var serviceName: String?

        public init(rootURL: URL, port: UInt16 = NFSServer.defaultPort, allowRemoteClients: Bool = false,
                    accessCode: String? = nil, serviceName: String? = nil) {
            self.rootURL = rootURL
            self.port = port
            self.allowRemoteClients = allowRemoteClients
            self.accessCode = accessCode
            self.serviceName = serviceName
        }
    }

    public enum State: Equatable {
        case stopped
        case starting
        case ready(port: UInt16)
        case failed(String)
    }

    /// Read and changed on the server's queue; `update` changes it.
    public private(set) var configuration: Configuration
    public let statistics: ServerStatistics
    /// Called on the server's queue.
    public var stateHandler: ((State) -> Void)?
    /// Called on any queue.
    public var logHandler: ((String) -> Void)?
    /// Called on a work queue when the Mac tool reports its status; returns the app's state.
    /// Must answer quickly.
    public var controlHandler: ((MobileDiskControl.MacStatus) -> MobileDiskControl.AppState)? {
        get { handler.controlHandler }
        set { handler.controlHandler = newValue }
    }

    private let handler: NFSHandler
    private let queue = DispatchQueue(label: "MobileDisk.NFSServer")
    private let workQueue = DispatchQueue(label: "MobileDisk.NFSServer.work", qos: .userInitiated, attributes: .concurrent)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ClientConnection] = [:]

    public init(configuration: Configuration) throws {
        self.configuration = configuration
        let fileSystem = try ExportedFileSystem(rootURL: configuration.rootURL)
        let statistics = ServerStatistics()
        self.statistics = statistics
        handler = NFSHandler(fileSystem: fileSystem, statistics: statistics, accessCode: { nil }, log: { _ in })
        let accessCode = accessCode
        accessCode.value = configuration.accessCode
        handler.accessCode = { accessCode.value }
        handler.log = { [weak self] message in self?.logHandler?(message) }
    }

    private let accessCode = LockedValue<String?>(nil)

    /// Changes the Wi-Fi settings and restarts the listener. File handles stay valid, so mounted
    /// clients reconnect and carry on.
    public func update(allowRemoteClients: Bool, accessCode code: String?, serviceName: String?) {
        queue.async { [self] in
            configuration.allowRemoteClients = allowRemoteClients
            configuration.accessCode = code
            configuration.serviceName = serviceName
            accessCode.value = code
            if listener != nil {
                stopOnQueue()
                start()
            }
        }
    }

    public func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            stateHandler?(.starting)
            do {
                let listener = try makeListener()
                self.listener = listener
                listener.start(queue: queue)
            } catch {
                stateHandler?(.failed(error.localizedDescription))
            }
        }
    }

    /// Stops listening and drops every connection. `start` resumes with the same file handles.
    public func stop() {
        queue.async { [self] in stopOnQueue() }
    }

    private func stopOnQueue() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        statistics.update { $0.activeConnections = 0 }
        stateHandler?(.stopped)
    }

    private func makeListener() throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: configuration.port) else { throw NFSStatus.inval }

        // Listen on every interface; `admission` decides per connection.
        let listener = try NWListener(using: parameters, on: port)
        if configuration.allowRemoteClients, let name = configuration.serviceName {
            listener.service = NWListener.Service(name: name, type: Self.bonjourServiceType)
        }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.listener else { return }
            switch state {
            case .ready:
                self.stateHandler?(.ready(port: listener.port?.rawValue ?? self.configuration.port))
            case .failed(let error):
                self.logHandler?("Listener failed: \(error)")
                listener.cancel()
                self.listener = nil
                self.stateHandler?(.failed(error.localizedDescription))
            case .waiting(let error):
                self.logHandler?("Listener waiting: \(error)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        return listener
    }

    private func accept(_ nwConnection: NWConnection) {
        let connection = ClientConnection(connection: nwConnection, queue: queue, workQueue: workQueue, handler: handler)
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        // Decided once the connection is ready and its path (interface) is known.
        connection.admit = { [weak self] path in
            guard let self else { return nil }
            let admission = self.admission(for: nwConnection.endpoint, path: path)
            switch admission {
            case .local:
                self.logHandler?("Client connected: \(nwConnection.endpoint) (USB/local)")
            case .usbLink(let interface):
                self.logHandler?("Client connected: \(nwConnection.endpoint) (USB network link, \(interface))")
            case .remote:
                self.logHandler?("Client connected: \(nwConnection.endpoint)")
            case nil:
                let interface = path.flatMap { Self.interface(of: nwConnection.endpoint, path: $0) }
                self.logHandler?("Refused \(nwConnection.endpoint)\(interface.map { " on \($0.name)" } ?? ""): Wi-Fi sharing is off")
            }
            if admission != nil {
                self.statistics.update { $0.activeConnections = self.connections.count }
            }
            return admission.map { $0 == .local }
        }
        connection.onClose = { [weak self] admitted in
            guard let self else { return }
            self.connections[id] = nil
            self.statistics.update { $0.activeConnections = self.connections.count }
            if admitted { self.logHandler?("Client disconnected: \(nwConnection.endpoint)") }
        }
        connection.start()
    }

    enum Admission: Equatable {
        /// On the device itself (USB through usbmuxd): trusted.
        case local
        /// The wired USB network link: needs the access code, accepted even with Wi-Fi off.
        case usbLink(String)
        /// Wi-Fi or another network: needs the access code and `allowRemoteClients`.
        case remote
    }

    /// Who a connection comes from, or nil to refuse it. A wired interface counts as the USB
    /// link: on an iPhone that's the only one, and those clients still need the access code.
    private func admission(for endpoint: NWEndpoint, path: NWPath?) -> Admission? {
        if Self.isLoopback(endpoint) { return .local }
        if let path, let interface = Self.interface(of: endpoint, path: path), Self.isUSBLink(interface) {
            return .usbLink(interface.name)
        }
        return configuration.allowRemoteClients ? .remote : nil
    }

    /// The interface a connection arrived on: from a scoped (link-local) address, or its path.
    static func interface(of endpoint: NWEndpoint, path: NWPath) -> NWInterface? {
        if case .hostPort(.ipv6(let address), _) = endpoint, let interface = address.interface {
            return interface
        }
        return path.availableInterfaces.first
    }

    static func isUSBLink(_ interface: NWInterface) -> Bool {
        switch interface.type {
        case .wiredEthernet: return true
        case .other:
            // Not tunnels (VPNs) or peer-to-peer Wi-Fi.
            return !["utun", "ipsec", "awdl", "llw", "lo"].contains { interface.name.hasPrefix($0) }
        default: return false
        }
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address):
            if address.isLoopback { return true }
            // An IPv4 loopback address mapped into IPv6 (::ffff:127.0.0.1).
            return address.asIPv4?.isLoopback ?? false
        default: return false
        }
    }
}

final class LockedValue<Value> {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// One client's TCP connection: reads RPC records, runs them on the work queue (several at a
/// time, as NFS clients pipeline requests) and sends the replies back.
final class ClientConnection {
    private static let maxRecordSize = NFSHandler.maxTransferSize + 64 * 1024

    let connection: NWConnection
    /// Called on the queue when the connection is ready: nil refuses it, otherwise whether the
    /// client is trusted.
    var admit: ((NWPath?) -> Bool?)?
    /// Called once, with whether the connection had been admitted.
    var onClose: ((Bool) -> Void)?
    private var trusted = false
    private var admitted = false

    private let queue: DispatchQueue
    private let workQueue: DispatchQueue
    private let handler: NFSHandler
    private var record: [UInt8] = []
    private var closed = false

    init(connection: NWConnection, queue: DispatchQueue, workQueue: DispatchQueue, handler: NFSHandler) {
        self.connection = connection
        self.queue = queue
        self.workQueue = workQueue
        self.handler = handler
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.admitted else { return }
                guard let trusted = self.admit?(self.connection.currentPath) else {
                    self.close()
                    return
                }
                self.trusted = trusted
                self.admitted = true
                self.admit = nil
                self.readFragmentHeader()
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        connection.cancel()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?(admitted)
        onClose = nil
        admit = nil
    }

    private func readFragmentHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard let data, data.count == 4, error == nil else {
                self.close()
                return
            }
            let header = data.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let isLast = header & 0x8000_0000 != 0
            let length = Int(header & 0x7fff_ffff)
            guard self.record.count + length <= Self.maxRecordSize else {
                self.close()
                return
            }
            if length == 0 {
                self.fragmentReceived(isLast: isLast)
            } else {
                self.readFragment(length: length, isLast: isLast)
            }
            _ = isComplete
        }
    }

    private func readFragment(length: Int, isLast: Bool) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            guard let self else { return }
            guard let data, data.count == length, error == nil else {
                self.close()
                return
            }
            self.record.append(contentsOf: data)
            self.fragmentReceived(isLast: isLast)
        }
    }

    private func fragmentReceived(isLast: Bool) {
        if isLast {
            let message = record
            record = []
            let trusted = trusted
            workQueue.async { [weak self, handler] in
                guard let reply = handler.handle(message, clientIsTrusted: trusted) else { return }
                self?.send(reply)
            }
        }
        readFragmentHeader()
    }

    private func send(_ reply: [UInt8]) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.connection.send(content: Data(reply), completion: .contentProcessed { [weak self] error in
                if error != nil { self?.close() }
            })
        }
    }
}
