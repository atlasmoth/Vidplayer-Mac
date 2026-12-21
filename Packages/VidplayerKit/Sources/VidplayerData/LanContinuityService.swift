import Foundation
import Network
import VidplayerModels

@MainActor
@Observable
public final class LanContinuityService {
    public private(set) var discoveredPeers: [DiscoveredLanPeer] = []
    public private(set) var lastStatusMessage: String?

    private var browser: NWBrowser?

    public init() {}

    public func startDiscovery() {
        stopDiscovery()
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: .bonjour(type: "_vids._tcp", domain: "local."), using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let peers: [DiscoveredLanPeer] = results.compactMap { result in
                if case let .service(name, _, _, _) = result.endpoint {
                    return DiscoveredLanPeer(id: name, name: name, host: "\(name).local", port: 8080)
                }
                return nil
            }
            Task { @MainActor in
                self?.discoveredPeers = peers
            }
        }
        newBrowser.start(queue: .global(qos: .utility))
        browser = newBrowser
    }

    public func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    public func handoff(videoTitle: String, positionMs: Int64, to peer: DiscoveredLanPeer) async -> Bool {
        guard let url = URL(string: "http://\(peer.host):\(peer.port)/api/handoff") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = ["title": videoTitle, "positionMs": positionMs]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            lastStatusMessage = ok ? "Handed off to \(peer.name)" : "Handoff failed"
            return ok
        } catch {
            lastStatusMessage = error.localizedDescription
            return false
        }
    }
}
