import Foundation
import SwiftUI

final class AppState: ObservableObject, @unchecked Sendable {
    static let shared = AppState()

    private init() {}
}
