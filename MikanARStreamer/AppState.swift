import Foundation
import SwiftUI

final class AppState: ObservableObject, @unchecked Sendable {
    static let shared = AppState()

    /// The single streaming session for the app's lifetime, shared with the settings UI.
    let streamingSession = StreamingSession()

    private init() {}
}
