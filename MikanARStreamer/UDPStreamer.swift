import Foundation
import Network
import QuartzCore

/// Connection status reported by a ``UDPStreamer``.
public enum UDPStreamerState: Sendable, Equatable {
    /// Connection is being established (resolving host, etc.).
    case connecting
    /// Connection is ready to send datagrams.
    case ready
    /// Connection failed (e.g. host resolution error). The string is the error description.
    case failed(String)
    /// Connection was explicitly stopped.
    case cancelled

    public static func == (lhs: UDPStreamerState, rhs: UDPStreamerState) -> Bool {
        switch (lhs, rhs) {
        case (.connecting, .connecting), (.ready, .ready), (.cancelled, .cancelled):
            return true
        case let (.failed(a), .failed(b)):
            return a == b
        default:
            return false
        }
    }
}

/// A UDP datagram sender backed by ``Network`` framework's ``NWConnection``.
///
/// All mutable state is confined to a dedicated serial ``DispatchQueue``.
///
/// - Sending while the connection is not ``.ready`` silently drops the packet
///   — UDP is lossy; dropping a few early packets during setup is acceptable.
/// - Host-resolution failures surface as a ``.failed`` state change with a
///   human-readable error description.
///
/// > Important: Do not call back into the streamer (e.g. ``send(_:)``) from
/// > the ``stateChanged`` callback — the callback is invoked on the streamer's
/// > internal queue and would deadlock.
public final class UDPStreamer: @unchecked Sendable {
    // MARK: - Configuration

    /// Target host (IP address or hostname).
    public let host: String
    /// Target UDP port.
    public let port: UInt16

    // MARK: - State

    /// Current connection state.
    public private(set) var state: UDPStreamerState = .connecting

    /// Optional callback invoked when ``state`` changes.
    /// Called on the streamer's internal serial queue — keep it fast.
    public var stateChanged: ((UDPStreamerState) -> Void)? {
        didSet {
            _queue.async { [weak self] in
                self?._stateChanged = self?.stateChanged
            }
        }
    }
    private var _stateChanged: ((UDPStreamerState) -> Void)?

    // MARK: - Stats

    /// Total datagrams successfully sent.
    public var packetsSent: UInt64 { _queue.sync { _packetsSent } }
    /// Total bytes successfully sent.
    public var bytesSent: UInt64 { _queue.sync { _bytesSent } }
    /// Total sends that failed in the `NWConnection` completion callback.
    public var sendErrors: UInt64 { _queue.sync { _sendErrors } }
    /// Worst datagram queue wait seen so far, in milliseconds.
    public var maxQueueDelayMs: Double { _queue.sync { _maxQueueDelayMs } }
    /// Mean datagram queue wait so far, in milliseconds.
    public var meanQueueDelayMs: Double {
        _queue.sync { _queueDelaySamples > 0 ? _totalQueueDelayMs / Double(_queueDelaySamples) : 0 }
    }

    // MARK: - Internal

    private let _queue: DispatchQueue
    private lazy var _connection: NWConnection = {
        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .udp
        )
        conn.stateUpdateHandler = { [weak self] newState in
            self?.handleStateChange(newState)
        }
        return conn
    }()

    /// Longest and mean wait between `send()` enqueueing a datagram and the send
    /// actually being issued on `_queue`. Guarded like the other counters.
    private var _maxQueueDelayMs: Double = 0
    private var _totalQueueDelayMs: Double = 0
    private var _queueDelaySamples: UInt64 = 0

    private var _packetsSent: UInt64 = 0
    private var _bytesSent: UInt64 = 0
    private var _sendErrors: UInt64 = 0

    // MARK: - Init

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        self._queue = DispatchQueue(
            label: "com.mikanxr.mikanarstreamer.UDP.\(port)",
            target: .global(qos: .userInitiated)
        )
    }

    // MARK: - Lifecycle

    /// Start the UDP connection. Call once before sending.
    public func start() {
        _queue.async { @Sendable [weak self] in
            guard let self else { return }
            self.setState(.connecting)
            self._connection.start(queue: self._queue)
        }
    }

    /// Cancel the connection. Idempotent; safe to call multiple times.
    public func stop() {
        _queue.async { @Sendable [weak self] in
            guard let self else { return }
            self._connection.cancel()
            // .cancelled state is delivered via stateUpdateHandler.
        }
    }

    // MARK: - Send

    /// Send a UDP datagram. Silently drops if the connection is not ``.ready``.
    public func send(_ data: Data) {
        let dataCopy = data
        let port = self.port

        // Timestamped at enqueue so doSend can report how long this datagram sat
        // behind others on _queue. Sends are serialized there, so a keyframe that
        // enqueues hundreds of packets at once delays everything behind it - which
        // is what a once-per-keyframe gap on the wire would look like from here.
        let enqueuedAt = CACurrentMediaTime()

        _queue.async { @Sendable [weak self] in
            guard let self else { return }
            self.noteDequeued(enqueuedAt)
            self.doSend(dataCopy, port: port)
        }
    }

    /// Fold one datagram's queue wait into the send-backlog statistics.
    /// Already on _queue, so these are unsynchronized by design.
    private func noteDequeued(_ enqueuedAt: CFTimeInterval) {
        let delayMs = (CACurrentMediaTime() - enqueuedAt) * 1000.0
        if delayMs > _maxQueueDelayMs {
            _maxQueueDelayMs = delayMs
        }
        _totalQueueDelayMs += delayMs
        _queueDelaySamples &+= 1
    }

    private nonisolated func doSend(_ data: Data, port: UInt16) {
        guard state == .ready else { return }
        _connection.send(
            content: data,
            contentContext: NWConnection.ContentContext(identifier: "datagram"),
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.logSendError(port, error)
                } else {
                    self.recordSend(data.count)
                }
            }
        )
    }

    private nonisolated func logSendError(_ port: UInt16, _ error: Error) {
        print("[UDPStreamer:port=\(port)] Send error: \(error.localizedDescription)")
        _queue.async { @Sendable [weak self] in
            self?._sendErrors &+= 1
        }
    }

    private func recordSend(_ byteCount: Int) {
        _queue.async { @Sendable [weak self] in
            guard let self else { return }
            self._packetsSent &+= 1
            self._bytesSent &+= UInt64(byteCount)
        }
    }

    // MARK: - State machine

    private nonisolated func handleStateChange(_ newState: NWConnection.State) {
        switch newState {
        case .ready:
            setState(.ready)
        case .failed(let error):
            setState(.failed(error.localizedDescription))
        case .cancelled:
            setState(.cancelled)
        case .preparing, .waiting:
            setState(.connecting)
        case .setup:
            setState(.connecting)
        @unknown default:
            break
        }
    }

    /// Transition to a new state and fire the callback (if changed).
    private nonisolated func setState(_ newState: UDPStreamerState) {
        guard state != newState else { return }
        state = newState
        _stateChanged?(newState)
    }
}
