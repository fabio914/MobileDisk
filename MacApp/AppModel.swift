import AppKit
import MobileDiskMac
import Observation
import ServiceManagement

/// Finds devices (USB and Wi-Fi), keeps a controller for each, and holds the app's settings.
@MainActor
@Observable
final class AppModel {
    private(set) var devices: [DeviceController] = []
    /// Set while quitting, or when quitting was stopped by a busy disk.
    var quitMessage: String?
    /// Why Wi-Fi devices can't be found, if they can't.
    private(set) var wifiProblem: String?
    /// An iPhone or iPad is plugged in but not using the cable for data (usually: it's locked).
    private(set) var cableWithoutData = false
    /// Everything was ejected; the app may quit.
    private(set) var readyToQuit = false

    var compactOnEject: Bool = UserDefaults.standard.bool(forKey: "compactOnEject") {
        didSet {
            UserDefaults.standard.set(compactOnEject, forKey: "compactOnEject")
            devices.forEach { $0.compactOnEject = compactOnEject }
        }
    }

    var openAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            guard openAtLogin != oldValue else { return }
            do {
                if openAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                quitMessage = "Couldn't change Open at Login: \(error.localizedDescription)"
            }
        }
    }

    private let wifiBrowser = WiFiBrowser()
    private var wifiServices: [WiFiDiscovery.Service] = []
    private var timer: Timer?
    private var scanning = false

    init() {
        wifiBrowser.onChange = { [weak self] services in
            MainActor.assumeIsolated { self?.wifiServicesChanged(services) }
        }
        wifiBrowser.onProblem = { [weak self] problem in
            MainActor.assumeIsolated { self?.wifiProblem = problem }
        }
        wifiBrowser.start()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        heartbeat()
    }

    /// Devices to show: USB first. A device also seen over Wi-Fi is shown once, over USB.
    var visibleDevices: [DeviceController] {
        let usbNames = Set(devices.filter(\.isUSB).compactMap(\.snapshot.deviceName))
        return devices.filter { device in
            device.isUSB || device.isInUse || !usbNames.contains(device.title)
        }
    }

    var isAnythingMounted: Bool { devices.contains(where: \.isInUse) }

    // MARK: - Discovery

    private func heartbeat() {
        scanUSB()
        devices.forEach { $0.refresh() }
    }

    private func scanUSB() {
        guard !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = (try? USBMux.listDevices().filter(\.isUSB)) ?? []
            let withoutData = found.isEmpty && USBLink.appleDeviceWithoutData()
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.cableWithoutData = withoutData
                self.usbDevicesChanged(found)
            }
        }
    }

    private func usbDevicesChanged(_ found: [USBMux.Device]) {
        // A device that reconnected has a new usbmuxd id; the old controller can't reach it.
        // Replace it, unless something is mounted through it (its heartbeat then notices the
        // old connection is gone and force-unmounts first).
        devices.removeAll { controller in
            guard case .usb(let udid) = controller.kind, !controller.isInUse,
                  let current = found.first(where: { $0.udid == udid }) else { return false }
            return controller.usbDeviceID != current.id
        }
        let udids = Set(found.map(\.udid))
        for device in found where !devices.contains(where: { $0.kind == .usb(udid: device.udid) }) {
            add(DeviceController(usb: device))
        }
        // A device that's gone is removed by its own controller (after force-unmounting);
        // ones with nothing mounted can simply go.
        devices.removeAll { controller in
            if case .usb(let udid) = controller.kind { return !udids.contains(udid) && !controller.isInUse }
            return false
        }
    }

    private func wifiServicesChanged(_ services: [WiFiDiscovery.Service]) {
        wifiServices = services
        for service in services {
            if let existing = devices.first(where: { $0.kind == .wifi(serviceName: service.name) }) {
                existing.updateWiFiService(service)
            } else {
                add(DeviceController(wifi: service))
            }
        }
        let names = Set(services.map(\.name))
        devices.removeAll { controller in
            if case .wifi(let name) = controller.kind { return !names.contains(name) && !controller.isInUse }
            return false
        }
    }

    private func add(_ controller: DeviceController) {
        controller.compactOnEject = compactOnEject
        controller.onGone = { [weak self, weak controller] in
            guard let self, let controller else { return }
            // Keep it briefly so the message can be read, then drop it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                self.devices.removeAll { $0 === controller && !$0.isInUse }
            }
        }
        devices.append(controller)
        controller.refresh()
    }

    // MARK: - Quitting

    /// Ejects everything, then quits. If something is in use, says so and stays.
    func quit() {
        let inUse = devices.filter(\.isInUse)
        guard !inUse.isEmpty else {
            readyToQuit = true
            return NSApp.terminate(nil)
        }
        quitMessage = "Ejecting…"
        var remaining = inUse.count
        var problems: [String] = []
        for device in inUse {
            device.disconnect { problem in
                if let problem { problems.append("\(device.title): \(problem)") }
                remaining -= 1
                if remaining == 0 {
                    if problems.isEmpty {
                        self.readyToQuit = true
                        NSApp.terminate(nil)
                    } else {
                        self.quitMessage = "Not quitting. " + problems.joined(separator: " ")
                    }
                }
            }
        }
    }
}
