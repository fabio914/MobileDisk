import Foundation
import NFSServer

/// The Mac tool's side of the control channel: reports status to the app every couple of
/// seconds and picks up the app's settings and requests. Reconnects when the connection drops
/// (for example while the app is in the background).
final class ControlSession {
    private let connect: () throws -> Int32
    private var client: NFSClient?
    private(set) var appState: MobileDiskControl.AppState?
    private var handledRequestIDs: Set<String> = []

    var status: MobileDiskControl.MacStatus

    init(status: MobileDiskControl.MacStatus, connect: @escaping () throws -> Int32) {
        self.status = status
        self.connect = connect
    }

    /// Sends the current status; returns the app's state (also kept in `appState`), or nil if
    /// the app can't be reached right now.
    @discardableResult
    func exchange() -> MobileDiskControl.AppState? {
        do {
            if client == nil { client = NFSClient(socket: try connect()) }
            let state = try client!.exchange(status)
            appState = state
            return state
        } catch {
            client = nil
            return nil
        }
    }

    /// The app's pending request, if it's one not handled yet.
    func takeNewRequest() -> MobileDiskControl.Request? {
        guard let request = appState?.request, !handledRequestIDs.contains(request.id) else { return nil }
        handledRequestIDs.insert(request.id)
        return request
    }

    func complete(_ request: MobileDiskControl.Request, result: String) {
        status.activity = nil
        status.completedRequestID = request.id
        status.completedRequestResult = result
        exchange()
    }
}

extension DiskImage {
    /// Gives space freed inside the image back to the device. The image must not be attached.
    /// Returns hdiutil's summary.
    static func compact(_ path: String) -> (ok: Bool, summary: String) {
        let result = Mounter.run("/usr/bin/hdiutil", ["compact", path, "-batteryallowed"])
        let lines = result.output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        let summary = lines.last(where: { $0.localizedCaseInsensitiveContains("reclaimed") }) ?? lines.last ?? ""
        return (result.status == 0, summary.trimmingCharacters(in: .whitespaces))
    }
}
