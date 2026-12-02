import Foundation
import Observation
import os
import TheListCore

private let log = Logger(subsystem: "com.jbanayo.thelist", category: "teams")

// E16: Teams review. A button on the Agents screen runs Claude Code headless over your Teams
// chats and channels, through the claude.ai Microsoft 365 connector on the Mac's own Claude login.
// The first run (Opus) writes data/teams-context.md; later runs (Sonnet) build on it. What was
// reviewed and proposed lives in data/teams-review.json, so nothing comes back twice.

protocol TeamsReviewEngine: Sendable {
    func review(prompt: String, model: String, timeout: TimeInterval, handle: ClaudeRunHandle) async throws -> TeamsReviewOutput
}

/// Optional `teamsReview` key in settings.json. Everything has a default, so it works with no setup.
struct TeamsReviewConfig: Equatable {
    var claudePath: String
    var firstModel: String
    var model: String
    var cwd: String

    static func read(settingsPath: String) -> TeamsReviewConfig {
        let json = FileManager.default.contents(atPath: settingsPath)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let t = json["teamsReview"] as? [String: Any] ?? [:]
        let tg = json["telegram"] as? [String: Any] ?? [:]
        func path(_ v: Any?) -> String? {
            guard let s = v as? String, !s.isEmpty else { return nil }
            return s.hasPrefix("~/") ? NSHomeDirectory() + String(s.dropFirst(1)) : s
        }
        var cwd = path(t["cwd"]) ?? path(tg["chatCwd"]) ?? NSHomeDirectory()
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) || !isDir.boolValue { cwd = NSHomeDirectory() }
        return TeamsReviewConfig(
            claudePath: path(t["claudePath"]) ?? path(tg["claudePath"]) ?? NSHomeDirectory() + "/.local/bin/claude",
            firstModel: t["firstModel"] as? String ?? teamsFirstModel,
            model: t["model"] as? String ?? teamsModel,
            cwd: cwd
        )
    }
}

struct TeamsReviewCLI: TeamsReviewEngine {
    let claudePath: String
    let cwd: String
    /// hooks/teams-guard.sh
    let guardScript: String

    func arguments(model: String) -> [String] {
        let hook: [String: Any] = ["type": "command", "command": "'\(guardScript.replacingOccurrences(of: "'", with: "'\\''"))'"]
        let settings: [String: Any] = ["hooks": ["PreToolUse": [["matcher": ".*", "hooks": [hook]]]]]
        let settingsJSON = String(decoding: try! JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        // The prompt goes in on stdin, since `--allowedTools` takes a list and would swallow it.
        return ["-p", "--model", model, "--output-format", "json",
                "--json-schema", teamsReviewSchema,
                "--append-system-prompt", teamsSystemPrompt,
                "--settings", settingsJSON,
                "--disallowedTools", "Bash", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch", "Task",
                "--allowedTools", "mcp__claude_ai_Microsoft_365", "mcp__the-list__list_todos", "mcp__the-list__get_settings"]
    }

    func review(prompt: String, model: String, timeout: TimeInterval, handle: ClaudeRunHandle) async throws -> TeamsReviewOutput {
        var env = childEnvironment()
        // hooks/agent-status.sh skips these runs, so they don't show as "waiting on you".
        env["THE_COMPANION_HEADLESS"] = "1"
        env.removeValue(forKey: "COMPANION_WRITE_OK")
        let output = try await runClaude(path: claudePath, args: arguments(model: model), cwd: cwd, env: env,
                                         stdin: prompt, timeout: timeout, handle: handle)
        if output.cancelled { throw CancellationError() }
        if output.timedOut { throw ChatError(description: "took longer than \(Int(timeout / 60)) minutes. Try fewer days.") }
        return try Self.parse(output.out, stderr: output.err, status: output.status)
    }

    /// `--output-format json --json-schema` puts the answer in `structured_output`.
    static func parse(_ data: Data, stderr: String, status: Int32) throws -> TeamsReviewOutput {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ChatError(description: "Claude Code exited \(status)" + (detail.isEmpty ? "" : ": \(detail.prefix(300))"))
        }
        if json["is_error"] as? Bool == true {
            let text = json["result"] as? String ?? ""
            throw ChatError(description: text.isEmpty ? "Claude Code reported an error (\(json["subtype"] ?? "unknown"))" : String(text.prefix(300)))
        }
        var raw: Data?
        if let structured = json["structured_output"], !(structured is NSNull) {
            raw = try? JSONSerialization.data(withJSONObject: structured)
        } else if let text = json["result"] as? String {
            raw = Data(text.utf8)
        }
        guard let raw, let out = try? JSONDecoder().decode(TeamsReviewOutput.self, from: raw) else {
            throw ChatError(description: "Claude's answer wasn't in the expected shape")
        }
        return out
    }
}

@MainActor
@Observable
final class TeamsReviewer {
    static let dayChoices = [1, 3, 7, 14, 30]

    private(set) var running = false
    private(set) var startedAt: Date?
    private(set) var runningModel: String?
    /// The last run's failure, shown until the next run.
    private(set) var error: String?
    private(set) var pending: [TeamsItem] = []
    private(set) var lastRun: TeamsRun?
    private(set) var hasContext = false
    private(set) var deciding = false
    var days: Int {
        didSet { defaults.set(days, forKey: "teamsReviewDays") }
    }

    @ObservationIgnored let todoPath: String
    @ObservationIgnored let statePath: String
    @ObservationIgnored let contextPath: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let injected: TeamsReviewEngine?
    @ObservationIgnored private var handle: ClaudeRunHandle?
    @ObservationIgnored var now: () -> Date = Date.init

    init(todoPath: String, defaults: UserDefaults = .standard, engine: TeamsReviewEngine? = nil) {
        self.todoPath = todoPath
        self.statePath = teamsReviewStatePath(forTodoPath: todoPath)
        self.contextPath = teamsContextPath(forTodoPath: todoPath)
        self.defaults = defaults
        self.injected = engine
        let stored = defaults.integer(forKey: "teamsReviewDays")
        self.days = Self.dayChoices.contains(stored) ? stored : 7
        reload()
    }

    /// Re-reads the state file and whether the context file exists.
    func reload() {
        let state = readTeamsReviewState(path: statePath)
        pending = state.pending
        lastRun = state.lastRun
        hasContext = readTeamsContext(path: contextPath) != nil
    }

    var config: TeamsReviewConfig { TeamsReviewConfig.read(settingsPath: settingsPath(forTodoPath: todoPath)) }

    /// The model the next run uses: Opus to build the context, Sonnet once it exists.
    func nextModel(rebuild: Bool = false) -> String {
        let c = config
        return rebuild || !hasContext ? c.firstModel : c.model
    }

    private func engine() -> TeamsReviewEngine {
        if let injected { return injected }
        let c = config
        let repo = URL(fileURLWithPath: todoPath).deletingLastPathComponent().deletingLastPathComponent()
        return TeamsReviewCLI(claudePath: c.claudePath, cwd: c.cwd, guardScript: repo.appendingPathComponent("hooks/teams-guard.sh").path)
    }

    struct Result {
        var model: String
        var output: TeamsReviewOutput
        var fresh: [TeamsItem]
        var prompt: String
    }

    /// Runs a review of the last `days` days. With `dryRun`, nothing is written.
    @discardableResult
    func run(rebuild: Bool = false, dryRun: Bool = false) async -> Result? {
        guard !running else { return nil }
        let days = self.days
        let context = readTeamsContext(path: contextPath)
        hasContext = context != nil
        let model = nextModel(rebuild: rebuild)
        let started = now()
        let open = OpenTaskIndex((try? readTodoFile(at: todoPath)).map { deriveViews($0).items } ?? [])
        let prompt = teamsReviewPrompt(days: days, now: started, state: readTeamsReviewState(path: statePath),
                                       context: context, open: open, rebuild: rebuild)
        let handle = ClaudeRunHandle()
        self.handle = handle
        running = true
        startedAt = started
        runningModel = model
        error = nil
        defer {
            running = false
            startedAt = nil
            runningModel = nil
            self.handle = nil
        }
        log.info("review: \(days) days with \(model, privacy: .public)")
        let firstRun = context == nil || rebuild
        let output: TeamsReviewOutput
        do {
            output = try await engine().review(prompt: prompt, model: model, timeout: firstRun ? 15 * 60 : 10 * 60, handle: handle)
        } catch is CancellationError {
            error = "Cancelled"
            return nil
        } catch {
            self.error = "\(error)"
            log.error("review failed: \(String(describing: error), privacy: .public)")
            if !dryRun { saveRun(TeamsRun(at: started, days: days, model: model, seconds: Int(now().timeIntervalSince(started)), error: "\(error)")) }
            return nil
        }
        // Re-read: picks made while this ran are in the file now.
        var state = readTeamsReviewState(path: statePath)
        let fresh = mergeTeamsReview(output, into: &state, open: open, days: days, now: started)
        if dryRun { return Result(model: model, output: output, fresh: fresh, prompt: prompt) }

        if let text = output.context, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                try writeTeamsContext(text, path: contextPath)
                if state.contextBuiltAt == nil || rebuild { state.contextBuiltAt = started }
            } catch {
                log.error("context save failed: \(String(describing: error), privacy: .public)")
            }
        }
        state.lastRun = TeamsRun(at: started, days: days, model: model, found: output.items.count, new: fresh.count,
                                 seconds: Int(now().timeIntervalSince(started)))
        state.prune(now: started)
        save(state)
        reload()
        log.info("review: \(output.items.count) found, \(fresh.count) new")
        return Result(model: model, output: output, fresh: fresh, prompt: prompt)
    }

    func cancel() {
        handle?.cancel()
    }

    /// Files `add` (as edited in the window) and skips `skip` for good. Returns false if the write failed.
    @discardableResult
    func decide(add: [TeamsItem], skip: [String]) async -> Bool {
        guard !deciding else { return false }
        deciding = true
        defer { deciding = false }
        let path = todoPath, today = TheListCore.today(now())
        let ids: [String: String]
        do {
            ids = try await Task.detached { try fileTeamsItems(todoPath: path, add, today: today) }.value
        } catch {
            self.error = "Couldn't add: \(error)"
            return false
        }
        var state = readTeamsReviewState(path: statePath)
        recordTeamsDecisions(&state, added: ids, skipped: skip, items: add + pending, now: now())
        save(state)
        reload()
        return true
    }

    private func saveRun(_ run: TeamsRun) {
        var state = readTeamsReviewState(path: statePath)
        state.lastRun = run
        save(state)
        reload()
    }

    private func save(_ state: TeamsReviewState) {
        do { try writeTeamsReviewState(state, path: statePath) } catch {
            log.error("state save failed: \(String(describing: error), privacy: .public)")
            self.error = "Couldn't save the checkpoint: \(error)"
        }
    }

    // MARK: - Labels

    static func daysLabel(_ d: Int) -> String {
        switch d {
        case 1: "1 day"
        case 7: "1 week"
        case 14: "2 weeks"
        case 30: "30 days"
        default: "\(d) days"
        }
    }

    static func modelName(_ id: String) -> String {
        if id.contains("opus") { return "Opus" }
        if id.contains("sonnet") { return "Sonnet" }
        if id.contains("haiku") { return "Haiku" }
        return id
    }

    /// "Mon 14:30", or "14:30" today.
    static func when(_ date: Date, now: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: date)
    }

    /// The popover row's subtitle when nothing is running.
    var idleLine: String {
        if let error, error != "Cancelled" { return error }
        if !hasContext && lastRun == nil { return "First run uses Opus to learn your context" }
        guard let last = lastRun else { return "Not run yet" }
        if let e = last.error { return "Failed \(Self.when(last.at)): \(e)" }
        var parts = ["Last \(Self.when(last.at))"]
        parts.append(pending.isEmpty ? "nothing to pick" : "\(pending.count) to pick")
        return parts.joined(separator: " · ")
    }
}

/// `TheList --teams-review [--days N] [--rebuild] [--dry-run]`
enum TeamsReviewCLIEntry {
    @MainActor
    static func run(_ args: [String]) async -> Int32 {
        let suite = UserDefaults(suiteName: "teams-review-cli-\(getpid())")!
        let reviewer = TeamsReviewer(todoPath: ListStore.defaultTodoPath(), defaults: suite)
        if let i = args.firstIndex(of: "--days"), args.indices.contains(i + 1), let d = Int(args[i + 1]), d > 0 {
            reviewer.days = d
        } else {
            reviewer.days = 7
        }
        let dry = args.contains("--dry-run"), rebuild = args.contains("--rebuild")
        print("Reviewing \(TeamsReviewer.daysLabel(reviewer.days)) of Teams with \(reviewer.nextModel(rebuild: rebuild))\(dry ? " (dry run, nothing written)" : "")…")
        let started = Date()
        guard let r = await reviewer.run(rebuild: rebuild, dryRun: dry) else {
            print("Failed: \(reviewer.error ?? "unknown")")
            return 1
        }
        print("Done in \(Int(Date().timeIntervalSince(started)))s. \(r.output.items.count) found, \(r.fresh.count) new.\n")
        for item in r.fresh {
            print("[\(item.priority)] \(item.title)")
            print("    \(item.source.kind == .channel ? "#" : "💬") \(item.source.name) · \(item.source.from) · \(item.source.at)")
            print("    why: \(item.why)")
            if !item.source.quote.isEmpty { print("    “\(item.source.quote)”") }
            print("    key: \(item.key)")
        }
        if let ctx = r.output.context {
            print("\n--- context\(dry ? " (not written)" : " (written to \(reviewer.contextPath))") ---\n\(ctx)")
        }
        return 0
    }
}
