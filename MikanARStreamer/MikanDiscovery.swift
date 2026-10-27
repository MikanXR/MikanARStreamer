import Foundation
import Network

/// Finds the MikanXR editor on the local network through Bonjour and writes
/// its address into the persisted settings.
///
/// The editor advertises `_mikanxr._tcp` while it allows remote HTTP
/// connections. The SRV port is its HTTP port and the `arkit` TXT key lists its
/// ARKit base ports. The first editor found wins: its address lands in the same
/// `UserDefaults` keys the settings screen edits, so the streaming session, the
/// uploader and the alignment poller read it unchanged.
@MainActor
final class MikanDiscovery: ObservableObject {
    enum Status: Equatable {
        case idle
        case searching
        case found(name: String, host: String, httpPort: Int, basePort: Int?)
        case failed(String)
    }

    @Published private(set) var status: Status = .idle

    /// How long one candidate gets to resolve to an address before the next is tried.
    private static let resolveTimeout: TimeInterval = 5

    private var browser: NWBrowser?
    private var results: [NWBrowser.Result] = []
    private var tried: Set<String> = []
    private var resolving: NWConnection?
    private var resolveToken = 0

    nonisolated init() {}

    // MARK: - Lifecycle

    /// Starts browsing. Does nothing while a search is already running.
    func start() {
        guard browser == nil else { return }
        status = .searching
        tried = []
        results = []

        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: MikanDiscoveryTXT.serviceType, domain: nil),
            using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.browserStateChanged(state) }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.browseResultsChanged(Array(results)) }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    /// Stops browsing and any resolution in flight. A found status is kept.
    func stop() {
        browser?.cancel()
        browser = nil
        cancelResolving()
        if status == .searching { status = .idle }
    }

    // MARK: - Browsing

    private func browserStateChanged(_ state: NWBrowser.State) {
        switch state {
        case .failed(let error):
            browser?.cancel()
            browser = nil
            cancelResolving()
            status = .failed("Search failed: \(error.localizedDescription)")
        case .waiting(let error):
            // Typically the local network permission prompt or a missing network.
            status = .failed("Waiting for network: \(error.localizedDescription)")
        case .ready:
            if case .failed = status { status = .searching }
        default:
            break
        }
    }

    private func browseResultsChanged(_ newResults: [NWBrowser.Result]) {
        results = newResults
        if resolving == nil { resolveNext() }
    }

    // MARK: - Resolution

    private func resolveNext() {
        guard browser != nil, resolving == nil else { return }
        guard let result = results.first(where: { !tried.contains(Self.name(of: $0)) }) else { return }
        tried.insert(Self.name(of: result))

        var basePort: Int?
        var websocketPort: Int?
        if case .bonjour(let txt) = result.metadata {
            basePort = MikanDiscoveryTXT.lowestBasePort(from: txt[MikanDiscoveryTXT.arkitKey])
            websocketPort = MikanDiscoveryTXT.websocketPort(from: txt[MikanDiscoveryTXT.websocketKey])
        }

        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(to: result.endpoint, using: parameters)
        resolving = connection
        resolveToken += 1
        let token = resolveToken

        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.resolveToken == token else { return }
                switch state {
                case .ready:
                    let remote = connection.currentPath?.remoteEndpoint
                    self.resolved(result: result, remote: remote, basePort: basePort, websocketPort: websocketPort)
                case .failed:
                    self.resolutionFailed()
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resolveTimeout) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.resolveToken == token, self.resolving != nil else { return }
                self.resolutionFailed()
            }
        }
    }

    private func resolved(result: NWBrowser.Result, remote: NWEndpoint?, basePort: Int?, websocketPort: Int?) {
        cancelResolving()
        guard case .hostPort(let host, let port) = remote, case .ipv4(let address) = host else {
            resolveNext()
            return
        }
        let hostString = Self.stripInterface("\(address)")
        let httpPort = Int(port.rawValue)
        let name = Self.name(of: result)

        let defaults = UserDefaults.standard
        defaults.set(hostString, forKey: SettingsKey.host)
        defaults.set(httpPort, forKey: SettingsKey.uploadPort)
        if let basePort { defaults.set(basePort, forKey: SettingsKey.basePort) }
        if let websocketPort { defaults.set(websocketPort, forKey: SettingsKey.websocketPort) }

        browser?.cancel()
        browser = nil
        status = .found(name: name, host: hostString, httpPort: httpPort, basePort: basePort)
    }

    private func resolutionFailed() {
        cancelResolving()
        resolveNext()
    }

    private func cancelResolving() {
        resolveToken += 1
        resolving?.stateUpdateHandler = nil
        resolving?.cancel()
        resolving = nil
    }

    // MARK: - Helpers

    private static func name(of result: NWBrowser.Result) -> String {
        if case .service(let name, _, _, _) = result.endpoint { return name }
        return "\(result.endpoint)"
    }

    /// Drops a `%iface` zone suffix from an address string.
    nonisolated static func stripInterface(_ host: String) -> String {
        host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
    }
}
