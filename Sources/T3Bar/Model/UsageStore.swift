import Foundation

/// Holds the latest limits from T3 Code and what the menu bar and popover show.
@MainActor
final class UsageStore {
    enum Connection: Equatable {
        case connecting
        case live
        case serverDown
        case authFailed(String)
        case incompatible
        case failed(String)
    }

    private(set) var groups: [DriverGroup] = [] {
        didSet { if oldValue != groups { observers.notify() } }
    }
    private(set) var connection: Connection = .connecting {
        didSet { if oldValue != connection { observers.notify() } }
    }
    private(set) var updatedAt: Date? {
        didSet { if oldValue != updatedAt { observers.notify() } }
    }
    private(set) var isRefreshing = false {
        didSet { if oldValue != isRefreshing { observers.notify() } }
    }

    private let observers = Observers()
    private var providers: [ProviderStatus] = []
    private var sources: [HubSource] = []
    private let client = T3Client()
    private let router = RouterUsage()
    private let antigravity = AntigravityUsage()
    private var clock: Timer?

    /// The default initializer connects to the local server. Tests pass an
    /// initial state so they can exercise the banner and empty-state paths.
    init(groups: [DriverGroup] = [], connection: Connection = .connecting) {
        self.groups = groups
        self.connection = connection
        client.onState = { [weak self] state in self?.apply(state) }
        client.onEvent = { [weak self] event in self?.apply(event) }
        client.onRefreshFinished = { [weak self] in self?.isRefreshing = false }
        router.onChange = { [weak self] in self?.rebuild() }
        antigravity.onChange = { [weak self] in self?.rebuild() }
    }

    /// Multiple views (menu bar, popover) can listen at once; the token removes it.
    func observe(_ handler: @escaping () -> Void) -> ObserverToken {
        observers.add(handler)
    }

    /// Test seam: how many observers are currently attached.
    var observerCount: Int { observers.count }

    func start() {
        client.start()
        router.start()
        antigravity.start()
        // Pace and session/weekly interplay depend on the time, so recompute now and then.
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        timer.tolerance = 6
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    func refresh() {
        router.fetch()
        antigravity.fetch()
        guard connection == .live else {
            client.reconnect()
            return
        }
        isRefreshing = true
        client.refresh()
        // The server answers once every provider was probed; never spin forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in self?.isRefreshing = false }
    }

    func reconnect(resetToken: Bool = false) {
        if resetToken { TokenStore.clear() }
        client.reconnect()
    }

    var hasData: Bool { !groups.isEmpty }

    // MARK: -

    /// Applies a connection state. Internal so tests can drive transitions.
    func apply(_ state: T3Client.State) {
        switch state {
        case .connecting: if connection != .live { connection = .connecting }
        case .connected: connection = .live
        case .serverDown: connection = .serverDown
        case .authFailed(let m): connection = .authFailed(m)
        case .incompatible: connection = .incompatible
        case .failed(let m): connection = .failed(m)
        }
    }

    /// Merges a server event. Internal so tests can feed snapshots.
    func apply(_ event: [String: Any]) {
        let payload = event["payload"] as? [String: Any]
        switch event["type"] as? String {
        case "snapshot":
            let config = event["config"] as? [String: Any]
            providers = LimitsDecoder.providers(config?["providers"])
            if let s = config?["usageLimitSources"] { sources = LimitsDecoder.sources(s) }
        case "providerStatuses":
            providers = LimitsDecoder.providers(payload?["providers"])
        case "providerStatusDeltas":
            // Not requested, but merge if a server sends them anyway.
            for delta in LimitsDecoder.providers(payload?["providers"]) {
                if let i = providers.firstIndex(where: { $0.instanceId == delta.instanceId }) {
                    providers[i] = delta
                } else {
                    providers.append(delta)
                }
            }
        case "usageLimitSourcesUpdated":
            sources = LimitsDecoder.sources(payload?["sources"])
        default:
            return
        }
        updatedAt = Date()
        rebuild()
    }

    private func rebuild() {
        let (list, hubs) = Self.overridingAntigravity(providers, sources, with: antigravity.limits)
        let next = Aggregator.groups(providers: list + [router.status].compactMap { $0 }, sources: hubs, now: Date())
        if next != groups { groups = next }
    }

    /// The `agy` CLI's reading replaces whatever T3 Code reports for Antigravity:
    /// one account, keeping T3 Code's name, plan and color when it has them.
    static func overridingAntigravity(_ providers: [ProviderStatus], _ sources: [HubSource],
                                      with limits: UsageLimits?) -> ([ProviderStatus], [HubSource]) {
        guard let limits else { return (providers, sources) }
        let driver = "antigravity"
        let known = providers.first { $0.driver == driver && $0.enabled } ?? providers.first { $0.driver == driver }
        var status = known ?? ProviderStatus(instanceId: driver, driver: driver, displayName: nil, enabled: true,
                                             installed: true, status: "ready", email: nil, plan: nil,
                                             workspaceId: nil, accentColor: nil, limits: nil)
        status.enabled = true
        status.installed = true
        status.status = "ready"
        status.limits = limits
        var list = providers.filter { $0.driver != driver }
        let at = providers.firstIndex { $0.driver == driver }.map { i in providers[..<i].filter { $0.driver != driver }.count }
        list.insert(status, at: at ?? list.count)
        let hubs = sources.map { s -> HubSource in
            var s = s
            s.accounts.removeAll { $0.driver == driver }
            return s
        }
        return (list, hubs)
    }
}
