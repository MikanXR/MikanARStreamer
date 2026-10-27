import Combine
import Foundation
import Network

/// What the return feed is doing, for the status bar and the stats overlay.
enum ReturnFeedState: Equatable, Sendable {
    case off
    /// Listening on the port, nothing has arrived yet
    case listening
    case receiving(fps: Double)
    /// Packets stopped arriving
    case noSignal
    case failed(String)
}

/// Receives the editor's composited output as H.264 RTP over UDP and shows it on a display
/// layer. While active and the client is connected it asks the editor to send to this
/// device's address and port with `SetCompositorReturnFeed`, re-asks on every reconnect,
/// and tells the editor to stop when it stops. The destination lives on the client
/// connection on the editor side, so a dropped connection ends the feed by itself.
/// Main actor, like the client and the display layer.
@MainActor
final class ReturnFeedReceiver: ObservableObject {
    static let silenceSeconds: TimeInterval = 2
    static let defaultPort = 5004

    @Published private(set) var state: ReturnFeedState = .off

    let decoder = H264StreamDecoder()

    private let client: MikanClient
    private var listener: NWListener?
    private var flows: [NWConnection] = []
    private var depacketizer = RtpH264Depacketizer()
    private var port = 0
    private var clientStateSink: AnyCancellable?
    private var registered = false
    private var feedRequested = false
    private var ticker: Task<Void, Never>?
    private var lastPacketTime: TimeInterval = 0
    private var windowStart: TimeInterval = 0
    private var windowFrames = 0
    private var fps: Double = 0

    nonisolated init(client: MikanClient) {
        self.client = client
    }

    var isActive: Bool { listener != nil }

    /// Counters for the `client status` command.
    func statusLines() -> [String] {
        [
            "returnFeed \(state)",
            "returnFeedPort \(port)",
            "returnFeedPackets \(depacketizer.packetsReceived) lost \(depacketizer.packetsLost)",
            "returnFeedFrames \(decoder.framesEnqueued) dropped \(depacketizer.accessUnitsDropped) failed \(decoder.framesFailed)",
        ] + decoder.statusLines()
    }

    func start(port: Int) {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else {
            state = .failed("invalid port \(port)")
            return
        }
        self.port = port
        depacketizer = RtpH264Depacketizer()
        decoder.reset()

        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: nwPort)
        } catch {
            state = .failed("cannot listen on \(port): \(error.localizedDescription)")
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] newState in
            MainActor.assumeIsolated {
                guard let self, self.listener === listener else { return }
                if case .failed(let error) = newState {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
        // Each sender shows up as its own flow; the editor is the only one expected
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.listener === listener else {
                    connection.cancel()
                    return
                }
                self.flows.append(connection)
                connection.start(queue: .main)
                self.receiveNext(on: connection)
            }
        }
        listener.start(queue: .main)
        state = .listening
        lastPacketTime = 0
        windowStart = Date().timeIntervalSinceReferenceDate
        windowFrames = 0
        fps = 0

        registerIfNeeded()
        followClientState(client.state)
        startTicker()
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        if feedRequested, client.state.isConnected {
            requestFeed(enable: false)
        }
        for flow in flows {
            flow.cancel()
        }
        flows.removeAll()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        decoder.reset()
        state = .off
    }

    // MARK: - Editor

    private func registerIfNeeded() {
        guard !registered else { return }
        registered = true
        // The published value is the one to act on, since the property publishes before it is set
        clientStateSink = client.$state
            .dropFirst()
            .sink { [weak self] newState in
                MainActor.assumeIsolated {
                    self?.followClientState(newState)
                }
            }
    }

    private func followClientState(_ clientState: MikanClientState) {
        guard isActive else { return }
        switch clientState {
        case .connected:
            requestFeed(enable: true)
        default:
            // The editor drops the destination with the connection
            feedRequested = false
        }
    }

    // The caller knows the connection is up. The client's published state still holds
    // the old value while its sink runs, so it is not re-read here.
    private func requestFeed(enable: Bool) {
        guard let host = client.localAddress else { return }
        let request = SetCompositorReturnFeed(compositor_id: -1, host: host, port: port, enable: enable)
        feedRequested = enable
        let client = client
        Task {
            do {
                _ = try await client.send(request)
                DebugLog.info("ReturnFeed", enable ? "asked the editor to send to \(host):\(request.port)" : "asked the editor to stop")
            } catch {
                DebugLog.warning("ReturnFeed", "SetCompositorReturnFeed failed: \(error)")
            }
        }
    }

    // MARK: - Packets

    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, self.flows.contains(where: { $0 === connection }) else { return }
                if let data, !data.isEmpty {
                    self.handle(data)
                }
                if error != nil {
                    self.flows.removeAll { $0 === connection }
                    connection.cancel()
                    return
                }
                self.receiveNext(on: connection)
            }
        }
    }

    private func handle(_ datagram: Data) {
        lastPacketTime = Date().timeIntervalSinceReferenceDate
        if let accessUnit = depacketizer.feed(datagram) {
            decoder.decode(accessUnit)
            windowFrames += 1
        }
    }

    private func startTicker() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        let now = Date().timeIntervalSinceReferenceDate
        if now - windowStart >= 1 {
            fps = Double(windowFrames) / (now - windowStart)
            windowFrames = 0
            windowStart = now
        }
        if case .failed = state { return }
        if lastPacketTime == 0 {
            state = .listening
        } else if now - lastPacketTime > Self.silenceSeconds {
            state = .noSignal
        } else {
            state = .receiving(fps: fps)
        }
    }
}
