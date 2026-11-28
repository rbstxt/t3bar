import Foundation

/// Remaining quota of the provider 1zrouter routes to right now.
///
/// The router picks the provider and trims the windows (GET /v1/usage), so this
/// only fetches a few hundred bytes every few minutes. It stays off unless an
/// API key file exists: `~/.config/opencode/1zrouter.key` by default, or the
/// `routerKeyFile` default. `routerURL` overrides the server.
@MainActor
final class RouterUsage {
    static let driver = "1zrouter"

    var onChange: () -> Void = {}
    private(set) var status: ProviderStatus? {
        didSet { if oldValue != status { onChange() } }
    }

    private var timer: Timer?
    private var inFlight = false
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config)
    }()

    func start() {
        fetch()
        let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fetch() }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func fetch() {
        guard !inFlight else { return }
        guard let key = Self.key() else {
            status = nil
            return
        }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("v1/usage"))
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        inFlight = true
        Task {
            defer { inFlight = false }
            guard let (data, response) = try? await session.data(for: request),
                  let code = (response as? HTTPURLResponse)?.statusCode else { return } // offline: keep the last reading
            if code == 401 || code == 403 {
                status = Self.notice("API キーが使えません（HTTP \(code)）")
            } else if code == 200, let next = Self.decode(data) {
                status = next
            }
        }
    }

    // MARK: -

    private static var baseURL: URL {
        UserDefaults.standard.string(forKey: "routerURL").flatMap(URL.init(string:))
            ?? URL(string: "https://router.1zworks.com")!
    }

    private static func key() -> String? {
        let path = UserDefaults.standard.string(forKey: "routerKeyFile") ?? "~/.config/opencode/1zrouter.key"
        guard let s = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) else { return nil }
        let key = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// `{model, provider: {id, name}, usageLimits}`; usageLimits has T3 Code's shape.
    static func decode(_ data: Data) -> ProviderStatus? {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var limits = LimitsDecoder.limits(raw["usageLimits"]) else { return nil }
        // A pay-as-you-go provider has no windows; say so instead of hiding the section.
        if limits.unavailableReason == "unsupported" { limits.unavailableReason = "probeFailed" }
        let provider = raw["provider"] as? [String: Any]
        var status = base(plan: provider?["name"] as? String)
        status.limits = limits
        return status
    }

    private static func notice(_ message: String) -> ProviderStatus {
        var status = base(plan: nil)
        status.limits = UsageLimits(checkedAt: Date(), windows: [],
                                    unavailableReason: "probeFailed", unavailableMessage: message)
        return status
    }

    private static func base(plan: String?) -> ProviderStatus {
        ProviderStatus(instanceId: driver, driver: driver, displayName: "1zrouter", enabled: true,
                       installed: true, status: "ready", email: nil, plan: plan, workspaceId: nil,
                       accentColor: nil, limits: nil)
    }
}
