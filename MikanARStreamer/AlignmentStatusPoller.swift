import Combine
import Foundation

/// What the editor said about the stream's alignment, or why it could not say.
enum AlignmentPollState: Equatable, Sendable {
    case idle
    /// The editor did not answer, with the reason.
    case unreachable(String)
    /// The editor has no ARKit source on the stream's port yet.
    case noSource
    case unaligned(markerVisible: Bool)
    case aligned
}

/// Asks the editor about once a second whether the stream it receives is
/// aligned to its stage, for the prompt stream mode shows until it is:
///
///     GET http://<host>:<port>/arkit/alignment?port=<base port>
///
/// replies `{"marker_visible": bool, "aligned": bool}`, or 404 while the editor
/// has no ARKit source on that port. The editor solves the alignment itself
/// once it has seen the origin marker steadily, so the prompt clears without
/// anyone at the PC. Polling stops with the stream.
@MainActor
final class AlignmentStatusPoller: ObservableObject {
    static let pollInterval: TimeInterval = 1.0

    @Published private(set) var state: AlignmentPollState = .idle
    /// The operator put the prompt away while the editor is unreachable.
    @Published var dismissed = false

    private var task: Task<Void, Never>?

    nonisolated init() {}

    /// Whether the prompt should be up: polling, not aligned, not dismissed.
    var showsPrompt: Bool {
        guard task != nil, !dismissed else { return false }
        switch state {
        case .idle, .aligned: return false
        case .unreachable, .noSource, .unaligned: return true
        }
    }

    nonisolated static func statusURL(host: String, port: Int, basePort: Int) -> URL? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = trimmed
        components.port = port
        components.path = "/arkit/alignment"
        components.percentEncodedQuery = "port=\(basePort)"
        return components.url
    }

    /// The state one reply means.
    nonisolated static func parse(statusCode: Int, body: Data) -> AlignmentPollState {
        switch statusCode {
        case 200:
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let aligned = object["aligned"] as? Bool else {
                return .unreachable("unexpected reply")
            }
            if aligned { return .aligned }
            return .unaligned(markerVisible: object["marker_visible"] as? Bool ?? false)
        case 404:
            return .noSource
        default:
            return .unreachable("HTTP \(statusCode)")
        }
    }

    func start(host: String, port: Int, basePort: Int) {
        stop()
        dismissed = false
        guard let url = Self.statusURL(host: host, port: port, basePort: basePort) else {
            state = .unreachable("no host")
            return
        }
        state = .unreachable("connecting")

        task = Task { [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = 3
            while !Task.isCancelled {
                let next: AlignmentPollState
                do {
                    let (data, response) = try await URLSession.shared.data(for: request)
                    next = Self.parse(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
                } catch {
                    next = .unreachable(error.localizedDescription)
                }
                guard !Task.isCancelled, let self else { return }
                self.state = next
                try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        state = .idle
    }
}
