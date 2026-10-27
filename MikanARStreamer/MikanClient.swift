import Combine
import Foundation
import Network
import UIKit

/// The editor connection as the UI sees it.
enum MikanClientState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(serverVersion: Int, httpPort: Int)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

enum MikanClientError: Error, Equatable {
    case notConnected
    case disconnected
    case timeout
    /// The editor answered with an error; `resultCode` names the `MikanAPIResult`.
    case editor(MikanRpcError)
    case malformedReply(String)
    case encoding(String)
}

/// The app's client connection to the editor's websocket API, JSON-RPC 2.0 over a
/// `NWConnection` with the websocket protocol and the `Mikan-1` sub-protocol.
///
/// Like the debug channel, this app dials out: it knows the editor's host from discovery or
/// settings, and the editor opens its websocket to the LAN under the same setting that opens
/// its HTTP server. Once the editor sends `MikanConnectedEvent` the client introduces itself
/// with `InitClientRequest`, after which requests are awaited by id and events are handed to
/// whoever registered for their method. A drop reconnects with backoff while a host is set.
///
/// Everything here runs on the main actor; the connection is started on the main queue so
/// its callbacks arrive there too, the way `MikanDiscovery` runs its browser.
@MainActor
final class MikanClient: ObservableObject {
    static let subprotocol = "Mikan-1"
    static let requestTimeout: TimeInterval = 10
    private static let maxReconnectDelay: TimeInterval = 15

    @Published private(set) var state: MikanClientState = .disconnected
    /// This device's address on the path to the editor, once connected. It is what the
    /// editor's return video feed is sent to.
    @Published private(set) var localAddress: String?

    private typealias RawEventHandler = @MainActor (Data) -> Void

    private var connection: NWConnection?
    private var host = ""
    private var port: UInt16 = 8080
    private var running = false
    private var reconnectDelay: TimeInterval = 1
    private var reconnectPending = false
    private var nextRequestId = 1
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var eventHandlers: [String: [RawEventHandler]] = [:]
    private var clientId = ""
    private var clientInitialized = false

    nonisolated init() {}

    // MARK: - Lifecycle

    /// Point the client at an editor and keep it there, reconnecting until ``disconnect()``.
    /// Safe to call repeatedly with the same endpoint; a changed endpoint reconnects at once.
    func connect(host: String, port: Int) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let port = UInt16(exactly: port), port > 0 else { return }

        let endpointChanged = running && (self.host != trimmed || self.port != port)
        self.host = trimmed
        self.port = port

        if endpointChanged {
            teardown(reason: "editor moved")
            reconnectDelay = 1
            open()
            return
        }

        guard !running else { return }
        running = true
        reconnectDelay = 1
        open()
    }

    func disconnect() {
        running = false
        if clientInitialized, let frame = try? MikanRpc.encodeNotification(
            method: DisposeClientRequest.method, params: DisposeClientRequest(clientId: clientId)) {
            // A notification: the editor releases the client and sends nothing back, which is
            // all this side wants on its way out
            sendText(frame)
        }
        teardown(reason: "disconnected")
        state = .disconnected
    }

    /// One line per fact, for the `client status` debug command.
    func statusLines() -> [String] {
        var lines: [String] = []
        switch state {
        case .disconnected: lines.append("state disconnected")
        case .connecting: lines.append("state connecting")
        case .connected(let serverVersion, let httpPort):
            lines.append("state connected")
            lines.append("serverVersion \(serverVersion)")
            lines.append("httpPort \(httpPort)")
        case .failed(let reason): lines.append("state failed \(reason)")
        }
        lines.append("endpoint \(host):\(port)")
        lines.append("clientId \(clientId.isEmpty ? "-" : clientId)")
        lines.append("initialized \(clientInitialized)")
        lines.append("localAddress \(localAddress ?? "-")")
        lines.append("pendingRequests \(pending.count)")
        return lines
    }

    // MARK: - Requests and events

    /// Sends a request and awaits its typed reply. Throws `MikanClientError.editor` when the
    /// editor answers with an error, and `.notConnected`, `.disconnected` or `.timeout` when
    /// no reply can come.
    func send<R: MikanRequest>(_ request: R) async throws -> R.Response {
        guard state.isConnected, connection != nil else { throw MikanClientError.notConnected }

        let id = nextRequestId
        nextRequestId += 1

        let frame: Data
        do {
            frame = try MikanRpc.encodeRequest(method: R.method, params: request, id: id)
        } catch {
            throw MikanClientError.encoding("\(R.method): \(error)")
        }

        let resultData: Data = try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            sendText(frame)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.requestTimeout * 1_000_000_000))
                self?.failPending(id: id, with: .timeout)
            }
        }

        do {
            return try JSONDecoder().decode(R.Response.self, from: resultData)
        } catch {
            throw MikanClientError.malformedReply("\(R.method): \(error)")
        }
    }

    /// Registers for an event by its method. Handlers run on the main actor and stay for
    /// the client's lifetime; a frame that does not decode as `E` is logged and dropped.
    func addEventHandler<E: MikanEvent>(_ type: E.Type, _ handler: @escaping @MainActor (E) -> Void) {
        eventHandlers[E.method, default: []].append { data in
            do {
                handler(try JSONDecoder().decode(E.self, from: data))
            } catch {
                DebugLog.warning("MikanClient", "\(E.method) did not decode: \(error)")
            }
        }
    }

    // MARK: - Connection

    private func open() {
        guard running, !host.isEmpty, let url = URL(string: "ws://\(host):\(port)/") else { return }

        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.setSubprotocols([Self.subprotocol])
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)

        // A URL endpoint, not a host and port: the websocket protocol takes its request
        // target from the URL and never sends the upgrade request without one
        let connection = NWConnection(to: .url(url), using: parameters)
        self.connection = connection
        state = .connecting

        connection.stateUpdateHandler = { [weak self] newState in
            MainActor.assumeIsolated {
                // A superseded connection says nothing about the live one
                guard let self, self.connection === connection else { return }
                switch newState {
                case .ready:
                    self.reconnectDelay = 1
                    self.localAddress = Self.localAddress(of: connection)
                    DebugLog.info("MikanClient", "websocket open to \(self.host):\(self.port)")
                case .failed(let error):
                    self.scheduleReconnect(reason: error.localizedDescription)
                case .cancelled:
                    self.scheduleReconnect(reason: "cancelled")
                default:
                    break
                }
            }
        }

        connection.start(queue: .main)
        receiveNext(on: connection)
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated {
                guard let self, self.connection === connection else { return }
                if let error {
                    self.scheduleReconnect(reason: error.localizedDescription)
                    return
                }

                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
                switch metadata?.opcode {
                case .text?:
                    if let data, let text = String(data: data, encoding: .utf8) {
                        self.handleFrame(text)
                    }
                case .close?:
                    self.scheduleReconnect(reason: "closed by the editor")
                    return
                case .binary?:
                    DebugLog.warning("MikanClient", "dropped a binary frame, the API carries text only")
                default:
                    break
                }

                self.receiveNext(on: connection)
            }
        }
    }

    private func sendText(_ data: Data) {
        guard let connection else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func teardown(reason: String) {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        clientInitialized = false
        localAddress = nil
        failAllPending(with: .disconnected)
        if running {
            state = .failed(reason)
        }
    }

    private func scheduleReconnect(reason: String) {
        // One drop can surface twice, from the state handler and from the receive
        // completion; one reconnect attempt is enough
        guard running, !reconnectPending else { return }
        reconnectPending = true
        teardown(reason: reason)

        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, Self.maxReconnectDelay)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            self.reconnectPending = false
            guard self.running else { return }
            self.open()
        }
    }

    // MARK: - Frames

    private func handleFrame(_ text: String) {
        switch MikanRpc.classify(text) {
        case .result(let id, let result):
            pending.removeValue(forKey: id)?.resume(returning: result)
        case .error(let id, let error):
            if let id {
                pending.removeValue(forKey: id)?.resume(throwing: MikanClientError.editor(error))
            } else {
                DebugLog.warning("MikanClient", "editor rejected a frame: \(error.message)")
            }
        case .event(let method, let params):
            if method == MikanConnectedEvent.method {
                handleConnected(params)
            }
            for handler in eventHandlers[method] ?? [] {
                handler(params)
            }
        case .invalid(let reason):
            DebugLog.warning("MikanClient", "dropped a frame: \(reason)")
        }
    }

    private func handleConnected(_ params: Data) {
        guard let event = try? JSONDecoder().decode(MikanConnectedEvent.self, from: params) else {
            DebugLog.warning("MikanClient", "MikanConnectedEvent did not decode")
            return
        }
        state = .connected(serverVersion: event.serverVersion.version, httpPort: event.httpPort)
        if !event.isClientCompatible {
            DebugLog.warning(
                "MikanClient",
                "editor wants client API \(event.minClientVersion.version) or newer, this app offers \(Self.subprotocol)")
        }

        // The introduction the editor expects from a client; it only needs the id to be
        // non-empty, and nothing is refused before it, so a failure is logged rather than fatal
        clientId = Self.makeClientId()
        let info = Self.makeClientInfo(clientId: clientId)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.send(InitClientRequest(clientInfo: info))
                self.clientInitialized = true
                DebugLog.info("MikanClient", "initialized as \(self.clientId)")
            } catch {
                DebugLog.warning("MikanClient", "InitClientRequest failed: \(error)")
            }
        }
    }

    private func failPending(id: Int, with error: MikanClientError) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func failAllPending(with error: MikanClientError) {
        let continuations = pending.values
        pending.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Identity

    private static func makeClientId() -> String {
        let name = UIDevice.current.name
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return "MikanARStreamer-" + (name.isEmpty ? "iPhone" : name)
    }

    private static func makeClientInfo(clientId: String) -> MikanClientInfo {
        let bundle = Bundle.main
        return MikanClientInfo(
            clientId: clientId,
            engineName: "iOS",
            engineVersion: UIDevice.current.systemVersion,
            applicationName: bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "MikanARStreamer",
            applicationVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            xrDeviceName: UIDevice.current.model,
            graphicsAPI: "Metal",
            supportsRGB24: false,
            supportsRGBA32: false,
            supportsBGRA32: false,
            supportsDepth: false)
    }

    private static func localAddress(of connection: NWConnection) -> String? {
        guard case .hostPort(let host, _)? = connection.currentPath?.localEndpoint else { return nil }
        // An address may carry its interface, as in 192.168.1.209%en0, which no receiver wants
        return "\(host)".split(separator: "%").first.map(String.init)
    }
}
