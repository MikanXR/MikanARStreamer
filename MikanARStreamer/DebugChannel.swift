import Foundation
import Network

/// Severity of a relayed diagnostic. The names match MikanXR's own logger
/// vocabulary, so a relayed line can be filtered by `log tail <n> <level>` on
/// the editor side exactly like an editor line.
public enum DebugLogLevel: String, Sendable {
    case trace
    case debug
    case info
    case warning
    case error
    case fatal
}

#if DEBUG

/// Debug side channel to the MikanXR editor. Debug builds only: a build for
/// distribution gets the stand-in at the bottom of this file, which dials
/// nothing and answers nothing.
///
/// This app is the client and dials out, because it already knows the editor's
/// host from the streaming config while the editor cannot learn this device's
/// address: video reaches it through a GStreamer udpsrc, which does not surface
/// the peer.
///
/// Two things travel over it. Diagnostics are pushed as they happen and are
/// re-emitted by the editor's own logger, which puts them on one ordered
/// timeline with the editor's lines. In the other direction the editor sends a
/// command and this class answers it from `registerCommand`'s dispatch table,
/// which is what lets a session be inspected or retuned without a rebuild.
///
/// The editor's listener is off by default, so failing to connect is the normal
/// case and must stay quiet: retries back off and are not logged.
public final class DebugChannel: @unchecked Sendable {

    /// Wire protocol version, exchanged in the handshake. Must match
    /// ARKitDebugChannel::k_protocolVersion on the editor side.
    public static let protocolVersion = 1

    /// Matches AppSettingsConfig's arkitDebugChannelPort default. Changing one
    /// side means changing the other; there is deliberately no UI for it.
    public static let defaultPort: UInt16 = 21121

    /// Answers one command. The string is whatever followed the command name,
    /// and the returned lines become the editor's reply.
    public typealias CommandHandler = @Sendable (String) -> [String]

    /// Shared instance. A singleton so diagnostics can be emitted from deep in
    /// the capture and encode path (see ``DebugLog``) without threading a
    /// reference through every type on the way down.
    public static let shared = DebugChannel()

    // All mutable state below is confined to this queue. NWConnection callbacks
    // are delivered here too, because the connection is started on it.
    private let _queue = DispatchQueue(label: "com.mikanxr.mikanarstreamer.DebugChannel")

    private var _connection: NWConnection?
    private var _host: String = ""
    private var _port: UInt16 = DebugChannel.defaultPort
    private var _running = false
    private var _handshakeComplete = false
    private var _readBuffer = Data()
    private var _commandHandlers: [String: CommandHandler] = [:]

    /// Diagnostics emitted before the handshake completes, replayed once it does.
    /// The interesting startup lines (chosen capture format, encoder settings)
    /// are produced while this channel is still connecting, so without this they
    /// would be dropped exactly when they are most wanted. Bounded because a
    /// session that never connects must not accumulate forever.
    private var _pendingLogLines: [String] = []
    private static let maxPendingLogLines = 64

    /// Reconnect backoff. Starts short so a genuine drop recovers quickly, then
    /// grows to a cap so an editor that simply has the channel switched off
    /// costs almost nothing to keep trying.
    private var _reconnectDelay: TimeInterval = 1.0
    private var _reconnectPending = false
    private static let maxReconnectDelay: TimeInterval = 15.0

    private init() {}

    // MARK: - Lifecycle

    /// Begin connecting, and keep reconnecting until ``stop()``.
    ///
    /// Point the channel at an editor and keep it there. Safe to call repeatedly
    /// with the same endpoint, which is what lets the app call it whenever the
    /// preview comes up rather than only when streaming starts.
    ///
    /// A different host or port while already running re-points immediately.
    /// Without that the existing connection, which is to the old address, would
    /// survive until it happened to drop, so editing the host in settings would
    /// appear to do nothing for an unbounded stretch.
    public func start(host: String, port: UInt16 = DebugChannel.defaultPort) {
        _queue.async {
            let endpointChanged = self._running && (self._host != host || self._port != port)
            self._host = host
            self._port = port

            if endpointChanged {
                self.teardownConnection()
                self._reconnectDelay = 1.0
                self.connect()
                return
            }

            guard !self._running else { return }
            self._running = true
            self._reconnectDelay = 1.0
            self.connect()
        }
    }

    public func stop() {
        _queue.async {
            self._running = false
            self.teardownConnection()
        }
    }

    /// Register a handler for one command name. Safe to call before ``start()``.
    public func registerCommand(_ name: String, _ handler: @escaping CommandHandler) {
        _queue.async {
            self._commandHandlers[name] = handler
        }
    }

    // MARK: - Diagnostics

    /// Relay one diagnostic line. Dropped when not connected: the editor's
    /// listener is usually off, and NSLog still carries these to the device
    /// console either way (see ``DebugLog``).
    public func log(_ level: DebugLogLevel, _ message: String) {
        // Newlines would desynchronize the line-oriented protocol, so fold them
        let flattened = message.replacingOccurrences(of: "\n", with: " ")

        _queue.async {
            let line = "log \(level.rawValue) \(flattened)"
            guard self._handshakeComplete else {
                self._pendingLogLines.append(line)
                if self._pendingLogLines.count > DebugChannel.maxPendingLogLines {
                    self._pendingLogLines.removeFirst()
                }
                return
            }
            self.sendLine(line)
        }
    }

    // MARK: - Connection

    private func connect() {
        guard _running, !_host.isEmpty, let port = NWEndpoint.Port(rawValue: _port) else { return }

        let connection = NWConnection(
            host: NWEndpoint.Host(_host),
            port: port,
            using: .tcp
        )
        _connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            // Ignore anything from a connection we have already replaced. Without
            // this, a drop that schedules two reconnects leaves an older
            // NWConnection alive whose .ready fires onConnected(), which then
            // sends the handshake through `_connection` - by now a different,
            // not-yet-ready socket. The editor accepts a peer that never says
            // hello and the channel wedges silently.
            guard let self, self._connection === connection else { return }
            switch state {
            case .ready:
                self.onConnected()
            case .failed, .cancelled:
                self.scheduleReconnect()
            default:
                break
            }
        }

        connection.start(queue: _queue)
        receiveNext()
    }

    private func onConnected() {
        _reconnectDelay = 1.0
        _readBuffer.removeAll()
        _handshakeComplete = false

        sendLine("hello \(DebugChannel.protocolVersion) \(handshakeDeviceName())")
    }

    private func teardownConnection() {
        _connection?.stateUpdateHandler = nil
        _connection?.cancel()
        _connection = nil
        _handshakeComplete = false
        _readBuffer.removeAll()
    }

    private func scheduleReconnect() {
        // One drop can surface twice, from the state handler and from the receive
        // completion. Collapsing them keeps a single connection attempt in flight.
        guard _running, !_reconnectPending else { return }
        _reconnectPending = true

        teardownConnection()

        let delay = _reconnectDelay
        _reconnectDelay = min(_reconnectDelay * 2.0, DebugChannel.maxReconnectDelay)

        _queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self._reconnectPending = false
            guard self._running else { return }
            self.connect()
        }
    }

    // MARK: - Receive

    private func receiveNext() {
        guard let connection = _connection else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            // Same staleness guard as the state handler: a superseded connection
            // must not feed bytes into the live one's parser
            guard let self, self._connection === connection else { return }

            if let data, !data.isEmpty {
                self._readBuffer.append(data)
                self.drainLines()
            }

            if error != nil || isComplete {
                self.scheduleReconnect()
                return
            }

            self.receiveNext()
        }
    }

    private func drainLines() {
        while let newlineIndex = _readBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = _readBuffer[_readBuffer.startIndex..<newlineIndex]
            _readBuffer.removeSubrange(_readBuffer.startIndex...newlineIndex)

            var line = String(decoding: lineData, as: UTF8.self)
            if line.hasSuffix("\r") {
                line.removeLast()
            }

            handleLine(line)
        }
    }

    private func handleLine(_ line: String) {
        guard _handshakeComplete else {
            // The editor answers the handshake with "ok <version>", or refuses
            // with an error line and closes
            if line == "ok \(DebugChannel.protocolVersion)" {
                _handshakeComplete = true
                for pending in _pendingLogLines {
                    sendLine(pending)
                }
                _pendingLogLines.removeAll()
            } else {
                NSLog("[DebugChannel] Handshake refused: \(line)")
            }
            return
        }

        guard line.hasPrefix("cmd ") else { return }

        let command = String(line.dropFirst(4))
        let (name, arguments) = splitFirstWord(command)

        guard let handler = _commandHandlers[name] else {
            sendReply(["unknown command '\(name)'"])
            return
        }

        sendReply(handler(arguments))
    }

    // MARK: - Send

    private func sendReply(_ lines: [String]) {
        var payload = "reply \(lines.count)\n"
        for line in lines {
            payload += line.replacingOccurrences(of: "\n", with: " ") + "\n"
        }
        sendRaw(payload)
    }

    private func sendLine(_ line: String) {
        sendRaw(line + "\n")
    }

    private func sendRaw(_ text: String) {
        guard let connection = _connection, let data = text.data(using: .utf8) else { return }

        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            self?.scheduleReconnect()
        })
    }

    // MARK: - Helpers

    private func splitFirstWord(_ text: String) -> (String, String) {
        guard let spaceIndex = text.firstIndex(of: " ") else {
            return (text, "")
        }

        let name = String(text[text.startIndex..<spaceIndex])
        let rest = String(text[text.index(after: spaceIndex)...]).trimmingCharacters(in: .whitespaces)
        return (name, rest)
    }

    /// Device name for the handshake, with spaces folded so it stays one token
    /// on a space-separated line.
    private func handshakeDeviceName() -> String {
        let raw = ProcessInfo.processInfo.hostName
        return raw.replacingOccurrences(of: " ", with: "-")
    }
}

#else

/// Stand-in for the debug channel in a build for distribution. It keeps the
/// call sites unconditional while the app opens no connection to the editor,
/// relays no diagnostics and drops every command handler it is handed, so
/// nothing outside the device can inspect or drive a shipped app.
public final class DebugChannel: Sendable {

    public typealias CommandHandler = @Sendable (String) -> [String]

    public static let shared = DebugChannel()

    private init() {}

    public func start(host: String) {}

    public func stop() {}

    public func registerCommand(_ name: String, _ handler: @escaping CommandHandler) {}

    public func log(_ level: DebugLogLevel, _ message: String) {}
}

#endif
