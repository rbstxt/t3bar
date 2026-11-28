import Foundation

/// Antigravity's limits as its own CLI reports them (`agy -p /usage --output-format json`).
///
/// T3 Code's Antigravity numbers can lag or disagree with the CLI, so when `agy`
/// is installed its reading replaces them. The command runs locally, starts no
/// conversation and uses no tokens; it is spawned every few minutes and exits.
/// `agyPath` in the defaults overrides where the command is looked up.
@MainActor
final class AntigravityUsage {
    var onChange: () -> Void = {}
    private(set) var limits: UsageLimits? {
        didSet { if oldValue != limits { onChange() } }
    }

    private var timer: Timer?
    private var running = false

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
        guard !running, let cli = Self.cli() else { return }
        running = true
        DispatchQueue.global(qos: .utility).async {
            let data = Self.run(cli)
            let next = data.flatMap { Self.decode($0, now: Date()) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.running = false
                if let next { self.limits = next } // a failed run keeps the last reading
            }
        }
    }

    // MARK: -

    private nonisolated static func cli() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [UserDefaults.standard.string(forKey: "agyPath"),
                          "\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        return candidates.compactMap { $0 }
            .map { ($0 as NSString).expandingTildeInPath }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map(URL.init(fileURLWithPath:))
    }

    /// Runs the command with a time limit and returns its stdout, or nil on failure.
    private nonisolated static func run(_ cli: URL) -> Data? {
        let process = Process()
        process.executableURL = cli
        process.arguments = ["-p", "/usage", "--output-format", "json", "--print-timeout", "45s"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["NO_COLOR"] = "1"
        process.environment = env
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return process.terminationStatus == 0 ? data : nil
    }

    /// `command.data.groups[].buckets[]` → windows with ids like `gemini-5h` and `3p-weekly`.
    nonisolated static func decode(_ data: Data, now: Date) -> UsageLimits? {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = raw["command"] as? [String: Any],
              let groups = (command["data"] as? [String: Any])?["groups"] as? [[String: Any]] else { return nil }
        var windows: [LimitWindow] = []
        for group in groups {
            let name = groupName(group["name"] as? String ?? "")
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let id = bucket["id"] as? String,
                      let remaining = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
                let window = bucket["window"] as? String
                let (kind, mins, span): (WindowKind, Int?, String) = switch window {
                case "5h": (.session, 300, "5-hour")
                case "weekly": (.weekly, 7 * 1440, "Weekly")
                default: (.other, nil, window ?? id)
                }
                // An untouched limit reports the epoch as its reset.
                let reset = LimitsDecoder.date(bucket["reset_time"]).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                windows.append(LimitWindow(id: id, kind: kind, label: "\(name) · \(span)",
                                           usedPercent: min(100, max(0, (1 - remaining) * 100)),
                                           resetsAt: reset, durationMins: mins))
            }
        }
        return windows.isEmpty ? nil : UsageLimits(checkedAt: now, windows: windows)
    }

    /// "Gemini Models" → "Gemini", "Claude and GPT models" → "Claude & GPT".
    private nonisolated static func groupName(_ s: String) -> String {
        s.replacingOccurrences(of: " models", with: "", options: [.caseInsensitive, .anchored, .backwards])
            .replacingOccurrences(of: " and ", with: " & ")
    }
}
