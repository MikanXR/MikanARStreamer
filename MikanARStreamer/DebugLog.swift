import Foundation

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
