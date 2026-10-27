import Combine
import Foundation

/// What the editor says about the stream's alignment, or why it cannot be asked.
enum AlignmentState: Equatable, Sendable {
    case idle
    /// The editor's client API is not reachable, with the reason.
    case unreachable(String)
    /// The editor has no ARKit source on the stream's base port.
    case noSource
    /// The source exists but the editor is not watching its frames yet: no frames have
    /// arrived, or it has no camera with intrinsics or no stage with an origin marker.
    case waiting
    case unaligned(markerVisible: Bool)
    case aligned
}

/// The mapping from what the editor reports to the prompt's state, kept apart from the
/// client so it is tested without a socket.
enum AlignmentMonitorLogic {
    /// How often an unmatched base port is looked up again
    static let resolveRetryInterval: TimeInterval = 2

    static func state(aligned: Bool, markerVisible: Bool, watching: Bool) -> AlignmentState {
        if aligned { return .aligned }
        return watching ? .unaligned(markerVisible: markerVisible) : .waiting
    }

    /// The source whose base port is the stream's, among the ones the editor listed.
    static func sourceId(forBasePort basePort: Int, in sources: [(id: Int, basePort: Int)]) -> Int? {
        sources.first { $0.basePort == basePort }?.id
    }
}

/// Follows the alignment of the stream the editor receives, for the prompt stream mode
/// shows until the stream is aligned. On start it finds the editor's ARKit source for the
/// stream's base port through the client, asks the editor to watch that source for the origin
/// marker, asks for the source's alignment once, then follows the editor's alignment event,
/// which arrives whenever the aligned, watching or marker visible flags change. The watch is
/// released when following stops and dies with the connection otherwise. The editor solves the alignment itself once it has seen the origin
/// marker steadily, so the prompt clears with nobody at the PC. A disconnect shows as
/// unreachable and a reconnect looks the source up again. Following stops with the stream.
@MainActor
final class AlignmentMonitor: ObservableObject {
    @Published private(set) var state: AlignmentState = .idle
    /// The operator put the prompt away while the editor is unreachable.
    @Published var dismissed = false

    private let client: MikanClient
    private var basePort: Int?
    private var sourceId: Int?
    private var resolveTask: Task<Void, Never>?
    private var clientStateSink: AnyCancellable?
    private var registered = false

    nonisolated init(client: MikanClient) {
        self.client = client
    }

    var isActive: Bool { basePort != nil }

    /// Whether the prompt should be up: following, not aligned, not dismissed.
    var showsPrompt: Bool {
        guard isActive, !dismissed else { return false }
        switch state {
        case .idle, .aligned: return false
        case .unreachable, .noSource, .waiting, .unaligned: return true
        }
    }

    func start(basePort: Int) {
        stop()
        dismissed = false
        self.basePort = basePort
        registerIfNeeded()
        followClientState(client.state)
    }

    func stop() {
        basePort = nil
        releaseWatch()
        cancelResolving()
        state = .idle
    }

    /// Tells the editor to stop watching the source this monitor asked about. Best effort:
    /// a connection that is gone has already released the watch on the editor's side.
    private func releaseWatch() {
        guard let sourceId, client.state.isConnected else { return }
        let client = client
        Task {
            _ = try? await client.send(SetVideoSourceAlignmentWatch(video_source_id: sourceId, watch: false))
        }
    }

    // MARK: - Client

    private func registerIfNeeded() {
        guard !registered else { return }
        registered = true

        client.addEventHandler(MikanVideoSourceAlignmentEvent.self) { [weak self] event in
            guard let self, self.isActive, event.video_source_id == self.sourceId else { return }
            self.state = AlignmentMonitorLogic.state(
                aligned: event.is_aligned, markerVisible: event.marker_visible, watching: event.is_watching)
        }

        // Published from the main actor, where the client lives, so the hop is a formality.
        // The published value is the one to act on: a @Published property publishes before
        // it is set, so reading the client's state here would still see the old value.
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
            // A reconnect looks the source up again: the project may have changed meanwhile
            cancelResolving()
            beginResolving()
        case .connecting:
            cancelResolving()
            state = .unreachable("connecting to the editor")
        case .disconnected:
            cancelResolving()
            state = .unreachable("not connected to the editor")
        case .failed(let reason):
            cancelResolving()
            state = .unreachable(reason)
        }
    }

    private func cancelResolving() {
        resolveTask?.cancel()
        resolveTask = nil
        sourceId = nil
    }

    /// Finds the source for the base port, retrying while none matches, then reads its
    /// alignment once. From there the event keeps the state current.
    private func beginResolving() {
        resolveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let basePort = self.basePort else { return }
                do {
                    if let id = try await self.resolveSource(basePort: basePort) {
                        guard !Task.isCancelled else { return }
                        self.sourceId = id
                        _ = try await self.client.send(SetVideoSourceAlignmentWatch(video_source_id: id, watch: true))
                        let reply = try await self.client.send(GetVideoSourceAlignment(video_source_id: id))
                        guard !Task.isCancelled else { return }
                        self.state = AlignmentMonitorLogic.state(
                            aligned: reply.is_aligned, markerVisible: reply.marker_visible, watching: reply.is_watching)
                        self.resolveTask = nil
                        return
                    }
                    self.state = .noSource
                } catch let error as MikanClientError {
                    switch error {
                    case .notConnected, .disconnected:
                        // The client state change that follows restarts the lookup
                        self.resolveTask = nil
                        return
                    case .editor(let rpcError):
                        self.state = .unreachable(rpcError.resultCode ?? rpcError.message)
                    case .timeout:
                        self.state = .unreachable("the editor did not answer")
                    case .malformedReply(let detail), .encoding(let detail):
                        self.state = .unreachable(detail)
                    }
                } catch {
                    self.state = .unreachable(error.localizedDescription)
                }
                try? await Task.sleep(nanoseconds: UInt64(AlignmentMonitorLogic.resolveRetryInterval * 1_000_000_000))
            }
        }
    }

    private func resolveSource(basePort: Int) async throws -> Int? {
        let list = try await client.send(GetComponentListRequest(
            ownerSystem: MikanARKitSource.systemName, componentClassName: MikanARKitSource.componentClassName))
        var sources: [(id: Int, basePort: Int)] = []
        for id in list.componentIdList {
            let reply = try await client.send(PropertyGetValueRequest(
                ownerSystem: MikanARKitSource.systemName, componentId: id, fieldName: MikanARKitSource.basePortField))
            if case .int(let port) = reply.propertyValue.fieldValue {
                sources.append((id: id, basePort: port))
            }
        }
        return AlignmentMonitorLogic.sourceId(forBasePort: basePort, in: sources)
    }
}
