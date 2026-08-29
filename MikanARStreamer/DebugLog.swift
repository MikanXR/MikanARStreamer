import Foundation
import os

/// Diagnostic logging that goes two places at once.
///
/// Every line still reaches the device console through NSLog, which is what
/// works when the phone is on a bench with Xcode attached and nothing else. The
/// same line is also handed to ``DebugChannel``, so when the editor's debug
/// channel is up it lands in MikanXR's own log. That second path is the point:
/// it puts phone-side timing on one ordered timeline with the editor's, instead
/// of leaving two logs to be reconciled by hand afterwards.
///
/// Relaying is best effort. When the channel is not connected, which is the
/// normal case since the editor's listener is off by default, the line simply
/// goes to NSLog alone.
enum DebugLog {
    /// Whether per-frame diagnostics are relayed. Off by default: one line per
    /// frame fills the editor's 2000-line log ring in about a minute at 30fps,
    /// evicting the editor's own diagnostics right when they are wanted. Toggle
    /// it for the span of an experiment with `arkit send verbose on`.
    private static let verboseState = OSAllocatedUnfairLock(initialState: false)

    static var verbose: Bool {
        get { verboseState.withLock { $0 } }
        set { verboseState.withLock { $0 = newValue } }
    }

    /// A trace line emitted only while ``verbose`` is on. For per-frame output;
    /// anything that fires once per session should use ``trace`` instead.
    static func verboseTrace(_ category: String, _ message: String) {
        guard verbose else { return }
        emit(.trace, category, message)
    }

    static func trace(_ category: String, _ message: String) {
        emit(.trace, category, message)
    }

    static func debug(_ category: String, _ message: String) {
        emit(.debug, category, message)
    }

    static func info(_ category: String, _ message: String) {
        emit(.info, category, message)
    }

    static func warning(_ category: String, _ message: String) {
        emit(.warning, category, message)
    }

    static func error(_ category: String, _ message: String) {
        emit(.error, category, message)
    }

    private static func emit(_ level: DebugLogLevel, _ category: String, _ message: String) {
        let line = "[\(category)] \(message)"

        // NSLog rather than print: it flushes immediately and is thread safe, so
        // a per-frame diagnostic actually shows up in real time on device
        NSLog("%@", line)

        DebugChannel.shared.log(level, line)
    }
}
