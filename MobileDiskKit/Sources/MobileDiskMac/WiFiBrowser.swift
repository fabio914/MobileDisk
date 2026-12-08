#if os(macOS)
import Foundation
import Network
import NFSServer

/// Keeps a live list of MobileDisk apps sharing over Wi-Fi (Bonjour), each resolved to an
/// IPv4 address and port.
public final class WiFiBrowser: @unchecked Sendable {
    /// Called on the main queue whenever the list changes.
    public var onChange: (([WiFiDiscovery.Service]) -> Void)?
    /// Called on the main queue with a problem that stops browsing (such as no Local Network
    /// permission), or nil once browsing works.
    public var onProblem: ((String?) -> Void)?

    private let queue = DispatchQueue(label: "MobileDisk.WiFiBrowser")
    private var browser: NWBrowser?
    private var services: [String: WiFiDiscovery.Service] = [:]
    private var resolving: [String: NWConnection] = [:]

    public init() {}

    public func start() {
        queue.async { [self] in
            guard browser == nil else { return }
            let browser = NWBrowser(for: .bonjour(type: NFSServer.bonjourServiceType, domain: nil), using: NWParameters())
            browser.browseResultsChangedHandler = { [weak self] results, _ in self?.update(results) }
            browser.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.report(nil)
                case .waiting(let error):
                    // PolicyDenied: the app isn't allowed on the local network.
                    if case .dns(let code) = error, code == -65570 /* kDNSServiceErr_PolicyDenied */ {
                        self?.report("Allow MobileDisk under Privacy & Security › Local Network in System Settings to find devices over Wi-Fi.")
                    } else {
                        self?.report("Can't look for devices over Wi-Fi: \(error.localizedDescription)")
                    }
                case .failed:
                    self?.restart()
                default:
                    break
                }
            }
            self.browser = browser
            browser.start(queue: queue)
        }
    }

    public func stop() {
        queue.async { [self] in
            browser?.cancel()
            browser = nil
            resolving.values.forEach { $0.cancel() }
            resolving.removeAll()
            services.removeAll()
            publish()
        }
    }

    private func restart() {
        browser?.cancel()
        browser = nil
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.start() }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var names = Set<String>()
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            names.insert(name)
            if services[name] == nil, resolving[name] == nil { resolve(name: name, endpoint: result.endpoint) }
        }
        for name in services.keys where !names.contains(name) { services[name] = nil }
        for (name, connection) in resolving where !names.contains(name) {
            connection.cancel()
            resolving[name] = nil
        }
        publish()
    }

    private func resolve(name: String, endpoint: NWEndpoint) {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let connection = NWConnection(to: endpoint, using: parameters)
        resolving[name] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                    var address = "\(host)"
                    if let percent = address.firstIndex(of: "%") { address = String(address[..<percent]) }
                    self.services[name] = WiFiDiscovery.Service(name: name, host: address, port: port.rawValue)
                    self.publish()
                }
                connection.cancel()
                self.resolving[name] = nil
            case .failed, .cancelled:
                self.resolving[name] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func report(_ problem: String?) {
        DispatchQueue.main.async { [weak self] in self?.onProblem?(problem) }
    }

    private func publish() {
        let list = services.values.sorted { $0.name < $1.name }
        DispatchQueue.main.async { [weak self] in self?.onChange?(list) }
    }
}
#endif
