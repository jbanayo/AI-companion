// E14: OpenRig. Teams of agents that the `rig` CLI and its daemon run in tmux, one team (a "rig")
// per project. This file is pure: the `openrig` settings, the shapes `rig ps` and `rig queue list`
// print with --json, and the per-team summary the popover, the alerts and "When agents finish"
// read. Running `rig` lives in the app (RigClient.swift).
import Foundation

// MARK: - Config (settings.json `openrig` key)

public struct OpenRigConfig: Equatable, Sendable {
    /// The `rig` binary. Its first line is `#!/usr/bin/env node`, so it needs Node 22+ on PATH.
    public var rigPath: String
    /// The OpenRig web UI over Tailscale, e.g. "http://my-mac.tail1234.ts.net:7433". nil until set.
    public var dashboardURL: String?
    /// Telegram alerts for teams (E14.4).
    public var alerts: Bool
    /// How long a team's agent waits on a prompt before Telegram hears about it.
    public var waitAlertMinutes: Int
    /// How often the app reads `rig ps`.
    public var pollSeconds: Int

    public init(
        rigPath: String = defaultRigPath(), dashboardURL: String? = nil, alerts: Bool = true,
        waitAlertMinutes: Int = 2, pollSeconds: Int = 60
    ) {
        self.rigPath = rigPath
        self.dashboardURL = dashboardURL
        self.alerts = alerts
        self.waitAlertMinutes = waitAlertMinutes
        self.pollSeconds = pollSeconds
    }
}

/// `rig` in the newest asdf Node that has it, else ~/.local/bin/rig.
public func defaultRigPath() -> String {
    let home = NSHomeDirectory()
    let asdf = "\(home)/.asdf/installs/nodejs"
    let versions = ((try? FileManager.default.contentsOfDirectory(atPath: asdf)) ?? [])
        .filter { !$0.hasPrefix(".") }
        .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    for v in versions where FileManager.default.isExecutableFile(atPath: "\(asdf)/\(v)/bin/rig") {
        return "\(asdf)/\(v)/bin/rig"
    }
    return "\(home)/.local/bin/rig"
}

/// Reads `openrig` from settings.json. Missing keys take their defaults, so this never fails.
public func readOpenRigConfig(path: String) -> OpenRigConfig {
    var cfg = OpenRigConfig()
    guard let data = FileManager.default.contents(atPath: path),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let o = json["openrig"] as? [String: Any] else { return cfg }
    if let p = o["rigPath"] as? String, !p.isEmpty { cfg.rigPath = p.hasPrefix("~/") ? NSHomeDirectory() + p.dropFirst(1) : p }
    if let u = o["dashboardURL"] as? String, !u.isEmpty { cfg.dashboardURL = u }
    if let a = o["alerts"] as? Bool { cfg.alerts = a }
    if let m = (o["waitAlertMinutes"] as? NSNumber)?.intValue, m > 0 { cfg.waitAlertMinutes = m }
    if let s = (o["pollSeconds"] as? NSNumber)?.intValue { cfg.pollSeconds = max(15, s) }
    return cfg
}

// MARK: - What `rig` prints

/// One agent in a team, from `rig ps --nodes -A --json`.
public struct RigSeat: Equatable, Sendable {
    public enum Activity: String, Sendable {
        case running, needsInput = "needs_input", idle, unknown
    }

    public var rig: String
    /// e.g. "dev.build"
    public var logicalId: String
    /// e.g. "dev-build@starter", what `rig capture` and `rig send` take. "" if none.
    public var session: String
    public var activity: Activity
    /// The daemon's own "needs a person" flag (a prompt, a failed start, an error).
    public var needsAttention: Bool
    /// Why it needs input or what it's doing, as the daemon put it. "" if nothing.
    public var reason: String
    public var cwd: String

    public init(
        rig: String, logicalId: String, session: String, activity: Activity, needsAttention: Bool,
        reason: String = "", cwd: String = ""
    ) {
        self.rig = rig
        self.logicalId = logicalId
        self.session = session
        self.activity = activity
        self.needsAttention = needsAttention
        self.reason = reason
        self.cwd = cwd
    }

    public var isWaiting: Bool { activity == .needsInput || needsAttention }
    public var isWorking: Bool { activity == .running && !isWaiting }
}

/// One owned task, from `rig queue list -A --json`.
public struct RigQueueItem: Equatable, Sendable {
    public var id: String
    public var source: String
    public var destination: String
    /// pending, in-progress, blocked, done, failed, denied, canceled or handed-off.
    public var state: String
    public var summary: String

    public init(id: String, source: String, destination: String, state: String, summary: String) {
        self.id = id
        self.source = source
        self.destination = destination
        self.state = state
        self.summary = summary
    }

    /// Still someone's work: pending, in progress or blocked.
    public var isOpen: Bool { ["pending", "in-progress", "blocked"].contains(state) }
    /// The rig from "seat@rig" (or "seat@rig@host"). "" if there's no "@".
    public var rig: String { rigName(fromSession: destination) }
}

/// "dev-build@starter" → "starter"; "dev-build@starter@mac2" → "starter".
public func rigName(fromSession s: String) -> String {
    let parts = s.split(separator: "@", omittingEmptySubsequences: false)
    return parts.count >= 2 ? String(parts[1]) : ""
}

/// One rig row from `rig ps --json`.
public struct RigRow: Equatable, Sendable {
    public var name: String
    /// running, partial or stopped.
    public var status: String
    public var attentionCount: Int

    public init(name: String, status: String, attentionCount: Int) {
        self.name = name
        self.status = status
        self.attentionCount = attentionCount
    }
}

private func jsonArray(_ data: Data) -> [[String: Any]]? {
    guard let any = try? JSONSerialization.jsonObject(with: data) else { return nil }
    if let rows = any as? [[String: Any]] { return rows }
    // Tolerate a wrapped list ({"nodes": [...]}, {"items": [...]}) in case a version adds one.
    if let obj = any as? [String: Any] {
        for key in ["nodes", "items", "rigs", "entries", "qitems"] {
            if let rows = obj[key] as? [[String: Any]] { return rows }
        }
    }
    return nil
}

private func str(_ v: Any?) -> String { (v as? String) ?? "" }

/// `rig ps --json`: a bare array of every non-archived rig, stopped ones included. nil if it isn't that.
public func parseRigRows(_ data: Data) -> [RigRow]? {
    jsonArray(data)?.compactMap { r in
        let name = str(r["name"]).isEmpty ? str(r["rigName"]) : str(r["name"])
        guard !name.isEmpty else { return nil }
        return RigRow(name: name, status: str(r["status"]), attentionCount: (r["attentionCount"] as? NSNumber)?.intValue ?? 0)
    }
}

/// `rig ps --nodes -A --json`. Infrastructure nodes (no agent) are left out.
public func parseRigSeats(_ data: Data) -> [RigSeat]? {
    jsonArray(data)?.compactMap { n in
        if str(n["nodeKind"]) == "infrastructure" { return nil }
        let rig = str(n["rigName"])
        guard !rig.isEmpty else { return nil }
        let act = n["agentActivity"] as? [String: Any]
        // Newer daemons also serve activityState.needsInput {count, reason}; count > 0 means waiting.
        let needs = (n["activityState"] as? [String: Any])?["needsInput"] as? [String: Any]
        let needsCount = (needs?["count"] as? NSNumber)?.intValue ?? 0
        var activity = RigSeat.Activity(rawValue: str(act?["state"])) ?? .unknown
        if needsCount > 0 { activity = .needsInput }
        let reason = needsCount > 0 ? str(needs?["reason"]) : str(act?["reason"])
        return RigSeat(
            rig: rig, logicalId: str(n["logicalId"]), session: str(n["canonicalSessionName"]),
            activity: activity, needsAttention: (n["needsAttention"] as? Bool) ?? false,
            reason: reason, cwd: str(n["cwd"])
        )
    }
}

/// `rig queue list --json`.
public func parseRigQueue(_ data: Data) -> [RigQueueItem]? {
    jsonArray(data)?.compactMap { q in
        let id = str(q["qitemId"]).isEmpty ? str(q["id"]) : str(q["qitemId"])
        guard !id.isEmpty else { return nil }
        let summary = str(q["summary"]).isEmpty
            ? String(str(q["body"]).split(separator: "\n", maxSplits: 1).first ?? "")
            : str(q["summary"])
        return RigQueueItem(
            id: id, source: str(q["sourceSession"]), destination: str(q["destinationSession"]),
            state: str(q["state"]), summary: summary
        )
    }
}

// MARK: - Per-team summary

/// OpenRig's own team, which sets up the others. Shown apart from the project teams.
public let kernelRigName = "kernel"

public struct RigTeam: Equatable, Sendable {
    public var name: String
    public var status: String
    public var seats: [RigSeat]
    public var openItems: [RigQueueItem]

    public init(name: String, status: String, seats: [RigSeat], openItems: [RigQueueItem]) {
        self.name = name
        self.status = status
        self.seats = seats
        self.openItems = openItems
    }

    public var working: Int { seats.filter(\.isWorking).count }
    public var waiting: Int { seats.filter(\.isWaiting).count }
    public var idle: Int { seats.count - working - waiting }
    /// A seat running, or work still queued for one: the team isn't done.
    public var isBusy: Bool { working > 0 || !openItems.isEmpty }
    /// "2 working · 1 waiting · 3 tasks", or "stopped" / "idle".
    public var line: String {
        if status == "stopped" { return "stopped" }
        var parts: [String] = []
        if working > 0 { parts.append("\(working) working") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if !openItems.isEmpty { parts.append("\(openItems.count) task\(openItems.count == 1 ? "" : "s")") }
        return parts.isEmpty ? "idle" : parts.joined(separator: " · ")
    }
}

public struct RigSnapshot: Equatable, Sendable {
    /// false when the daemon didn't answer.
    public var daemonUp: Bool
    /// Project teams, by name. The kernel isn't among them.
    public var teams: [RigTeam]
    public var kernel: RigTeam?
    /// Why the last read failed, for the popover. nil when it worked.
    public var error: String?

    public init(daemonUp: Bool = false, teams: [RigTeam] = [], kernel: RigTeam? = nil, error: String? = nil) {
        self.daemonUp = daemonUp
        self.teams = teams
        self.kernel = kernel
        self.error = error
    }

    public static let down = RigSnapshot(daemonUp: false, error: "OpenRig isn't running")

    /// Every seat in a running team that's waiting on a person.
    public var waitingSeats: [RigSeat] { teams.flatMap { $0.seats.filter(\.isWaiting) } }
    /// Any project team still working or holding queued work (E14.6).
    public var anyBusy: Bool { teams.contains(where: \.isBusy) }
}

// MARK: - Telegram alerts (E14.4)

/// Kept in companion-state.json under `rigs`.
public struct RigAlertState: Codable, Equatable, Sendable {
    /// seat session ("dev-build@qa") → when it was first seen waiting, this time round.
    public var waitingSince: [String: Date] = [:]
    /// seat session → when the alert for this wait went out. Cleared once the seat moves on, so
    /// the next wait alerts again.
    public var alerted: [String: Date] = [:]
    /// queue item id → its last seen state, for items I or the operator handed out.
    public var queueSeen: [String: String] = [:]
    /// When each item in `queueSeen` was last seen, for pruning.
    public var queueSeenAt: [String: Date] = [:]
    /// The first read only records what's there, so turning this on doesn't replay history.
    public var primed = false

    public init() {}

    public mutating func prune(now: Date, days: Double = 14) {
        let cutoff = now.addingTimeInterval(-days * 86400)
        for (id, at) in queueSeenAt where at < cutoff {
            queueSeen.removeValue(forKey: id)
            queueSeenAt.removeValue(forKey: id)
        }
    }
}

public struct RigAlertPlan: Equatable, Sendable {
    /// Seats that have waited long enough and haven't been alerted for this wait.
    public var waits: [RigSeat] = []
    /// Tasks I (or the kernel's operator) handed out that just closed.
    public var closed: [RigQueueItem] = []

    public init(waits: [RigSeat] = [], closed: [RigQueueItem] = []) {
        self.waits = waits
        self.closed = closed
    }

    public var isEmpty: Bool { waits.isEmpty && closed.isEmpty }
}

/// Whose tasks get a "finished" alert: ones handed out from outside the teams (Telegram, me)
/// or by the kernel's operator (the goal it gave a team's lead). Seat-to-seat handoffs inside a
/// team stay quiet.
public func isAlertableTask(_ item: RigQueueItem) -> Bool {
    item.source.hasSuffix("@external") || rigName(fromSession: item.source) == kernelRigName
}

/// Decides which alerts to send and records them in `state` as sent. `history` is a recent
/// `rig queue list -a` read (closed items included), or nil to skip closures this time.
public func planRigAlerts(
    snapshot: RigSnapshot, history: [RigQueueItem]?, state: inout RigAlertState, waitMinutes: Int, now: Date = Date()
) -> RigAlertPlan {
    var plan = RigAlertPlan()
    guard snapshot.daemonUp else { return plan }

    // Waits: a seat counts from the first read that saw it waiting.
    let waiting = snapshot.waitingSeats.filter { !$0.session.isEmpty }
    let now_ = Set(waiting.map(\.session))
    for s in state.waitingSince.keys where !now_.contains(s) {
        state.waitingSince.removeValue(forKey: s)
        state.alerted.removeValue(forKey: s)
    }
    for seat in waiting {
        let since = state.waitingSince[seat.session] ?? now
        state.waitingSince[seat.session] = since
        if state.alerted[seat.session] == nil, now.timeIntervalSince(since) >= TimeInterval(waitMinutes * 60) {
            plan.waits.append(seat)
            state.alerted[seat.session] = now
        }
    }

    // Closures: an alertable task seen open before, closed now (done, failed, denied, canceled;
    // handed-off just moves it to another seat).
    if let history {
        for item in history where isAlertableTask(item) {
            let before = state.queueSeen[item.id]
            if state.primed, let before, ["pending", "in-progress", "blocked"].contains(before),
               ["done", "failed", "denied", "canceled"].contains(item.state) {
                plan.closed.append(item)
            }
            state.queueSeen[item.id] = item.state
            state.queueSeenAt[item.id] = now
        }
        state.primed = true
    }
    return plan
}

/// The alert text for a waiting seat (Telegram HTML). `screen` is the end of `rig capture`.
public func rigWaitAlertHTML(_ seat: RigSeat, screen: String) -> String {
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    let who = seat.session.split(separator: "@").first.map(String.init) ?? seat.logicalId
    var html = "⏸ <b>\(esc(seat.rig))</b> · \(esc(who)) is waiting on you"
    if !seat.reason.isEmpty { html += ": \(esc(seat.reason))" }
    let tail = screen.split(separator: "\n", omittingEmptySubsequences: false).suffix(8).joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty { html += "\n<pre>\(esc(String(tail.prefix(900))))</pre>" }
    return html
}

/// "✅ qa finished: Run B10" (failed, denied and canceled say so).
public func rigClosedAlertText(_ item: RigQueueItem) -> String {
    let mark = item.state == "done" ? "✅" : "⚠️"
    let verb = item.state == "done" ? "finished" : item.state
    let what = item.summary.isEmpty ? item.id : item.summary
    return "\(mark) \(item.rig.isEmpty ? item.destination : item.rig) \(verb): \(what)"
}

/// The digest's "Teams" lines: who's waiting and what's open, per busy team. nil when there's
/// nothing to say.
public func rigDigestHTML(_ snapshot: RigSnapshot) -> String? {
    guard snapshot.daemonUp else { return nil }
    let lines = snapshot.teams.filter { $0.waiting > 0 || !$0.openItems.isEmpty }.map { "• <b>\($0.name)</b>: \($0.line)" }
    return lines.isEmpty ? nil : "<b>Teams</b>\n" + lines.joined(separator: "\n")
}

// MARK: - Waiting on you, one row per team (E14.3)

/// A team's sessions that are waiting on me, shown as one row.
public struct RigWaitGroup: Equatable, Sendable {
    public var rig: String
    /// Blocked ones first, then the longest-waiting (as `agentWaits` sorts them).
    public var waits: [AgentWait]

    public init(rig: String, waits: [AgentWait]) {
        self.rig = rig
        self.waits = waits
    }

    public var blocked: Int { waits.filter { $0.state == .waiting }.count }
    public var finished: Int { waits.count - blocked }
    public var since: Date { waits.map(\.since).min() ?? Date() }
    /// "2 waiting · 1 finished".
    public var line: String {
        var parts: [String] = []
        if blocked > 0 { parts.append("\(blocked) waiting") }
        if finished > 0 { parts.append("\(finished) finished") }
        return parts.joined(separator: " · ")
    }
}

/// Splits "Waiting on you" into my own sessions and one group per OpenRig team, so ten seats
/// don't push everything else off the popover. Groups with a blocked seat come first.
public func splitRigWaits(_ waits: [AgentWait]) -> (plain: [AgentWait], rigs: [RigWaitGroup]) {
    let plain = waits.filter { !$0.isRigSeat }
    var order: [String] = []
    var byRig: [String: [AgentWait]] = [:]
    for w in waits where w.isRigSeat {
        if byRig[w.rig] == nil { order.append(w.rig) }
        byRig[w.rig, default: []].append(w)
    }
    let groups = order.map { RigWaitGroup(rig: $0, waits: byRig[$0]!) }
        .sorted { ($0.blocked > 0) != ($1.blocked > 0) ? $0.blocked > 0 : $0.since < $1.since }
    return (plain, groups)
}

/// Folds the three reads into one team per rig. Stopped rigs stay listed; archived ones never
/// reach here (`rig ps` hides them).
public func buildRigSnapshot(rows: [RigRow], seats: [RigSeat], queue: [RigQueueItem]) -> RigSnapshot {
    let open = queue.filter(\.isOpen)
    var teams: [RigTeam] = []
    var kernel: RigTeam?
    for row in rows {
        let team = RigTeam(
            name: row.name, status: row.status,
            seats: row.status == "stopped" ? [] : seats.filter { $0.rig == row.name },
            openItems: open.filter { $0.rig == row.name }
        )
        if row.name == kernelRigName { kernel = team } else { teams.append(team) }
    }
    teams.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    return RigSnapshot(daemonUp: true, teams: teams, kernel: kernel)
}
