import Foundation

/// Pure parsing for the TXT record MikanXR advertises with its Bonjour service.
enum MikanDiscoveryTXT {
    /// The Bonjour service type the editor registers.
    static let serviceType = "_mikanxr._tcp"

    /// TXT key listing the editor's ARKit base ports, comma-separated.
    static let arkitKey = "arkit"

    /// The lowest base port in a comma-separated `arkit` value, or nil when
    /// the value is missing or holds no usable port. Blank, non-numeric and
    /// out-of-range entries are skipped.
    nonisolated static func lowestBasePort(from value: String?) -> Int? {
        guard let value else { return nil }
        return value
            .split(separator: ",", omittingEmptySubsequences: true)
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .filter { (1...65535).contains($0) }
            .min()
    }
}
