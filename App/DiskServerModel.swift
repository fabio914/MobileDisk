import Foundation
import NFSServer
import Observation
import UIKit

/// Runs the NFS server that shares the app's Documents folder, and keeps the app able to serve:
/// the screen stays awake while sharing, and when the app leaves the foreground it gets a short
/// grace period before the server stops. Back in the foreground it listens again with the same
/// file handles, so a Mac that kept the disk mounted just reconnects.
@MainActor
@Observable
final class DiskServerModel {
    enum Status: Equatable {
        case off
        case starting
        case sharing(port: UInt16)
        case paused
        case failed(String)
    }

    private(set) var status: Status = .off
    private(set) var statistics = ServerStatistics.Snapshot()
    private(set) var readBytesPerSecond: Double = 0
    private(set) var writtenBytesPerSecond: Double = 0
    private(set) var wifiAddress: String?
    private(set) var freeBytes: Int64?
    private(set) var totalBytes: Int64?
    private(set) var log: [LogLine] = []

    var isSharing = false {
        didSet {
            guard isSharing != oldValue else { return }
            isSharing ? startSharing() : stopSharing()
        }
    }

    var allowWiFi: Bool = UserDefaults.standard.bool(forKey: "allowWiFi") {
        didSet {
            guard allowWiFi != oldValue else { return }
            UserDefaults.standard.set(allowWiFi, forKey: "allowWiFi")
            applyWiFiSettings()
        }
    }

    private(set) var accessCode: String

    struct LogLine: Identifiable {
        let id = UUID()
        let time: Date
        let text: String
    }

    let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let images: DiskImageManager

    private var server: NFSServer?
    private var timer: Timer?
    private var lastSnapshot = ServerStatistics.Snapshot()
    private var lastSampleTime = Date()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var isInForeground = true

    init() {
        images = DiskImageManager(documentsURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
        if let saved = UserDefaults.standard.string(forKey: "accessCode"), !saved.isEmpty {
            accessCode = saved
        } else {
            accessCode = Self.makeAccessCode()
            UserDefaults.standard.set(accessCode, forKey: "accessCode")
        }
        refreshVolume()
        refreshAddress()
    }

    // MARK: - Sharing

    private func startSharing() {
        do {
            let server = try self.server ?? makeServer()
            self.server = server
            appendLog("Sharing \(documentsURL.lastPathComponent)/")
            server.start()
        } catch {
            status = .failed("Can't share the Documents folder: \(error)")
            isSharing = false
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        startTimer()
    }

    private func stopSharing() {
        server?.stop()
        // Forget the server: the next start uses new file handles, so a Mac that still has the
        // disk mounted must mount it again.
        server = nil
        status = .off
        UIApplication.shared.isIdleTimerDisabled = false
        timer?.invalidate()
        timer = nil
        readBytesPerSecond = 0
        writtenBytesPerSecond = 0
        appendLog("Stopped sharing")
    }

    private func makeServer() throws -> NFSServer {
        let server = try NFSServer(configuration: .init(
            rootURL: documentsURL,
            allowRemoteClients: allowWiFi,
            accessCode: accessCode,
            serviceName: UIDevice.current.name
        ))
        server.stateHandler = { [weak self] state in
            Task { @MainActor in self?.serverStateChanged(state) }
        }
        server.logHandler = { [weak self] message in
            Task { @MainActor in self?.appendLog(message) }
        }
        // The Mac tool reports its status (link speed, disk image) and picks up the app's
        // disk-image settings and requests.
        let store = images.store
        server.controlHandler = { [weak self] status in
            Task { @MainActor in self?.images.macReported(status) }
            return store.state
        }
        return server
    }

    private func serverStateChanged(_ state: NFSServer.State) {
        guard isSharing else { return }
        switch state {
        case .starting: status = .starting
        case .ready(let port): status = .sharing(port: port)
        case .stopped: status = isInForeground ? .off : .paused
        case .failed(let message):
            status = .failed(message)
            // iOS takes listening sockets back from suspended apps; listen again when active.
            if isInForeground {
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    if self.isSharing, self.isInForeground { self.server?.start() }
                }
            }
        }
    }

    private func applyWiFiSettings() {
        refreshAddress()
        server?.update(allowRemoteClients: allowWiFi, accessCode: accessCode, serviceName: UIDevice.current.name)
    }

    func regenerateAccessCode() {
        accessCode = Self.makeAccessCode()
        UserDefaults.standard.set(accessCode, forKey: "accessCode")
        applyWiFiSettings()
    }

    private static func makeAccessCode() -> String {
        let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        return String((0..<8).map { _ in alphabet.randomElement()! })
    }

    // MARK: - Foreground and background

    func didBecomeActive() {
        isInForeground = true
        endBackgroundTask()
        refreshAddress()
        refreshVolume()
        if isSharing {
            server?.start() // no-op if still listening
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    func didEnterBackground() {
        isInForeground = false
        guard isSharing, backgroundTask == .invalid else { return }
        // A short grace period (about 30 seconds) for switching apps briefly. When it runs
        // out, stop listening; the Mac's mount waits until the app is back.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MobileDisk sharing") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.appendLog("Paused: the app is in the background")
                self.server?.stop()
                self.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Statistics

    private func startTimer() {
        timer?.invalidate()
        lastSnapshot = server?.statistics.snapshot ?? .init()
        lastSampleTime = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
    }

    private var samplesSinceVolumeRefresh = 0

    private func sample() {
        guard let server else { return }
        let now = Date()
        let snapshot = server.statistics.snapshot
        let elapsed = max(now.timeIntervalSince(lastSampleTime), 0.001)
        // Smooth a little so the numbers are readable.
        let read = Double(snapshot.bytesRead &- lastSnapshot.bytesRead) / elapsed
        let written = Double(snapshot.bytesWritten &- lastSnapshot.bytesWritten) / elapsed
        readBytesPerSecond = readBytesPerSecond * 0.3 + read * 0.7
        writtenBytesPerSecond = writtenBytesPerSecond * 0.3 + written * 0.7
        statistics = snapshot
        lastSnapshot = snapshot
        lastSampleTime = now
        samplesSinceVolumeRefresh += 1
        if samplesSinceVolumeRefresh >= 5 {
            samplesSinceVolumeRefresh = 0
            refreshVolume()
            images.refreshImages()
        }
    }

    private func refreshVolume() {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        let values = try? documentsURL.resourceValues(forKeys: keys)
        freeBytes = values?.volumeAvailableCapacityForImportantUsage
        totalBytes = values?.volumeTotalCapacity.map(Int64.init)
    }

    private func refreshAddress() {
        wifiAddress = NetworkInfo.wifiIPv4Address()
    }

    private func appendLog(_ text: String) {
        log.append(LogLine(time: Date(), text: text))
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }
}

enum NetworkInfo {
    /// The device's IPv4 address on Wi-Fi (en0), if any.
    static func wifiIPv4Address() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: interface.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }
}
