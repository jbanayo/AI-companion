// E13.3: Telegram. Config in settings.json, the state file, the Bot API shapes, and how a message
// is routed to a Claude Code session. Pure, for fixture-check; the network and processes live in the app.
import Foundation

// MARK: - Config (settings.json `plane` and `telegram` keys)

public struct PlaneConfig: Equatable, Sendable {
    public var baseURL: String
    public var workspace: String
    public var userId: String
    public var tokenPath: String
    /// The name the Plane MCP server has in Claude Code (`claude mcp list`), for the chat runs.
    public var mcpServer: String = "plane"
    /// Plane project identifier → The List project, for filed tags (`plane.projects`).
    public var projects: [String: String] = [:]
    /// The List group filed tags go in (`plane.group`), or none.
    public var group: String? = nil
}

public struct TelegramConfig: Equatable, Sendable {
    public var enabled: Bool
    public var chatId: Int64
    public var userId: Int64
    public var tokenPath: String
    public var times: [String]
    public var weekdays: [Int]
    public var model: String
    public var claudePath: String
    public var chatCwd: String
}

public struct CompanionConfig: Equatable, Sendable {
    public var plane: PlaneConfig?
    public var telegram: TelegramConfig?
    /// settings.json `owner.name`: who the prompts talk about. "the user" when not set.
    public var owner: String

    public init(plane: PlaneConfig? = nil, telegram: TelegramConfig? = nil, owner: String = defaultOwnerName) {
        self.plane = plane
        self.telegram = telegram
        self.owner = owner
    }
}

public let defaultOwnerName = "the user"

/// settings.json `owner.name`, or "the user".
public func readOwnerName(settingsPath: String) -> String {
    guard let data = FileManager.default.contents(atPath: settingsPath),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return defaultOwnerName }
    return ownerName(json)
}

private func ownerName(_ json: [String: Any]) -> String {
    let name = ((json["owner"] as? [String: Any])?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty ? defaultOwnerName : name
}

/// The owner's first name in lower case, for OpenRig's `--source <handle>@external`. "owner" when not set.
public func ownerHandle(_ owner: String) -> String {
    guard owner != defaultOwnerName else { return "owner" }
    let first = owner.split(separator: " ").first.map(String.init) ?? ""
    let handle = first.lowercased().filter { $0.isLetter || $0.isNumber }
    return handle.isEmpty ? "owner" : handle
}

private func expandTilde(_ p: String) -> String {
    p.hasPrefix("~/") ? NSHomeDirectory() + String(p.dropFirst(1)) : p
}

private func int64(_ v: Any?) -> Int64? {
    if let n = v as? NSNumber { return n.int64Value }
    if let s = v as? String { return Int64(s) }
    return nil
}

/// Reads `plane` and `telegram` from settings.json. Either is nil when missing or incomplete.
public func readCompanionConfig(path: String) -> CompanionConfig {
    guard let data = FileManager.default.contents(atPath: path),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return CompanionConfig() }
    var out = CompanionConfig(owner: ownerName(json))
    if let p = json["plane"] as? [String: Any], let user = p["userId"] as? String,
       let base = p["baseUrl"] as? String, !base.isEmpty, let workspace = p["workspace"] as? String, !workspace.isEmpty {
        let server = (p["mcpServer"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "plane"
        out.plane = PlaneConfig(
            baseURL: base.hasSuffix("/") ? String(base.dropLast()) : base,
            workspace: workspace,
            userId: user,
            tokenPath: expandTilde(p["tokenPath"] as? String ?? "~/.config/the-companion/plane-token"),
            mcpServer: server,
            projects: p["projects"] as? [String: String] ?? [:],
            group: (p["group"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }
    if let t = json["telegram"] as? [String: Any], let chat = int64(t["chatId"]), let user = int64(t["userId"]) {
        out.telegram = TelegramConfig(
            enabled: t["enabled"] as? Bool ?? true,
            chatId: chat,
            userId: user,
            tokenPath: expandTilde(t["tokenPath"] as? String ?? "~/.config/the-companion/telegram-token"),
            times: (t["times"] as? [String]) ?? ["09:00", "16:30"],
            weekdays: (t["weekdays"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? [1, 2, 3, 4, 5],
            model: t["model"] as? String ?? "claude-sonnet-5-5",
            claudePath: expandTilde(t["claudePath"] as? String ?? "~/.local/bin/claude"),
            chatCwd: expandTilde(t["chatCwd"] as? String ?? NSHomeDirectory())
        )
    }
    return out
}

/// Merges `values` into settings.json at the top level, keeping every other key. A file that
/// isn't valid JSON is left alone, as `addGroup` does.
public func mergeSettings(_ values: [String: Any], path: String) throws {
    var json: [String: Any] = [:]
    if let data = FileManager.default.contents(atPath: path), !data.isEmpty {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SettingsError.unreadable(path)
        }
        json = parsed
    }
    for (k, v) in values { json[k] = v }
    var data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(0x0A)
    try writeFileAtomic(path, [UInt8](data))
}

/// Sets `telegram.enabled`, keeping the rest of the `telegram` object.
public func setTelegramEnabled(_ on: Bool, path: String) throws {
    guard let data = FileManager.default.contents(atPath: path),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          var t = json["telegram"] as? [String: Any] else { throw SettingsError.unreadable(path) }
    t["enabled"] = on
    try mergeSettings(["telegram": t], path: path)
}

// MARK: - State (data/companion-state.json)

public struct TagRecord: Codable, Equatable, Sendable {
    public var taskId: String
    public var issueId: String
    public var projectId: String
    public var taggedAt: String
    /// nil while open; "replied", "closed", "done" (Telegram) or "ticked" (The List).
    public var resolved: String?

    public init(taskId: String, issueId: String, projectId: String, taggedAt: String, resolved: String? = nil) {
        self.taskId = taskId
        self.issueId = issueId
        self.projectId = projectId
        self.taggedAt = taggedAt
        self.resolved = resolved
    }
}

/// What a Telegram message the bot sent stands for, so a reply to it lands in the right place.
public struct ThreadRecord: Codable, Equatable, Sendable {
    public var sessionId: String?
    public var taskId: String?
    public var at: Date

    public init(sessionId: String? = nil, taskId: String? = nil, at: Date) {
        self.sessionId = sessionId
        self.taskId = taskId
        self.at = at
    }
}

public struct PendingAction: Codable, Equatable, Sendable {
    public var sessionId: String
    public var action: String
    public var at: Date

    public init(sessionId: String, action: String, at: Date) {
        self.sessionId = sessionId
        self.action = action
        self.at = at
    }
}

public struct CompanionState: Codable, Equatable, Sendable {
    /// When `--telegram-setup` ran: assignments before this are never filed.
    public var setupAt: String?
    public var lastScan: String?
    public var telegramOffset: Int64 = 0
    /// slot ("09:00") → day it was last sent ("2026-11-20").
    public var lastDigest: [String: String] = [:]
    /// `plane:` key → record, for every filed tag.
    public var tags: [String: TagRecord] = [:]
    /// Keys deliberately not filed (my own tags, or older than the cutoffs).
    public var skipped: [String] = []
    /// task id → digests that have shown it.
    public var reminders: [String: Int] = [:]
    /// Telegram message id → what it stands for.
    public var threads: [String: ThreadRecord] = [:]
    /// Confirm button id → the action waiting on it.
    public var pending: [String: PendingAction] = [:]
    /// The last chat session and when it was used, for follow-ups that aren't replies.
    public var lastChat: ThreadRecord?
    /// E14.4: what the OpenRig alerts have seen and sent.
    public var rigs = RigAlertState()

    public init() {}

    enum CodingKeys: String, CodingKey {
        case setupAt, lastScan, telegramOffset, lastDigest, tags, skipped, reminders, threads, pending, lastChat, rigs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        setupAt = try c.decodeIfPresent(String.self, forKey: .setupAt)
        lastScan = try c.decodeIfPresent(String.self, forKey: .lastScan)
        telegramOffset = try c.decodeIfPresent(Int64.self, forKey: .telegramOffset) ?? 0
        lastDigest = try c.decodeIfPresent([String: String].self, forKey: .lastDigest) ?? [:]
        tags = try c.decodeIfPresent([String: TagRecord].self, forKey: .tags) ?? [:]
        skipped = try c.decodeIfPresent([String].self, forKey: .skipped) ?? []
        reminders = try c.decodeIfPresent([String: Int].self, forKey: .reminders) ?? [:]
        threads = try c.decodeIfPresent([String: ThreadRecord].self, forKey: .threads) ?? [:]
        pending = try c.decodeIfPresent([String: PendingAction].self, forKey: .pending) ?? [:]
        lastChat = try c.decodeIfPresent(ThreadRecord.self, forKey: .lastChat)
        rigs = (try? c.decodeIfPresent(RigAlertState.self, forKey: .rigs)) ?? RigAlertState()
    }

    /// Every key the scan shouldn't file again.
    public var knownKeys: Set<String> { Set(tags.keys).union(skipped) }

    /// Drops threads and pending confirms older than `days`, so the file doesn't grow forever.
    public mutating func prune(now: Date, days: Double = 14) {
        let cutoff = now.addingTimeInterval(-days * 86400)
        threads = threads.filter { $0.value.at > cutoff }
        pending = pending.filter { $0.value.at > cutoff }
        rigs.prune(now: now, days: days)
    }
}

public func companionStatePath(forTodoPath todoPath: String) -> String {
    URL(fileURLWithPath: todoPath).deletingLastPathComponent().appendingPathComponent("companion-state.json").path
}

public func readCompanionState(path: String) -> CompanionState {
    guard let data = FileManager.default.contents(atPath: path) else { return CompanionState() }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode(CompanionState.self, from: data)) ?? CompanionState()
}

public func writeCompanionState(_ state: CompanionState, path: String) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    var data = try encoder.encode(state)
    data.append(0x0A)
    try writeFileAtomic(path, [UInt8](data))
}

// MARK: - Bot API shapes

public struct TGUser: Decodable, Equatable, Sendable {
    public let id: Int64
}

public struct TGChat: Decodable, Equatable, Sendable {
    public let id: Int64
}

public final class TGMessage: Decodable, @unchecked Sendable {
    public let message_id: Int64
    public let date: Int64
    public let chat: TGChat
    public let from: TGUser?
    public let text: String?
    public let reply_to_message: TGMessage?
}

public struct TGCallback: Decodable, Sendable {
    public let id: String
    public let from: TGUser
    public let message: TGMessage?
    public let data: String?
}

public struct TGUpdate: Decodable, Sendable {
    public let update_id: Int64
    public let message: TGMessage?
    public let callback_query: TGCallback?
}

public struct TGResponse<T: Decodable>: Decodable {
    public let ok: Bool
    public let result: T?
    public let description: String?
}

/// Only my own chat, from my own account, gets through.
public func isFromOwner(chatId: Int64, fromId: Int64?, config: TelegramConfig) -> Bool {
    chatId == config.chatId && fromId == config.userId
}

// MARK: - Chat routing

public enum ChatRoute: Equatable, Sendable {
    /// A reply to one of the bot's answers: continue that session.
    case resume(String)
    /// A reply to a digest row: a new session about that task.
    case aboutTask(String)
    /// Not a reply, but the last chat was recent: continue it.
    case continueRecent(String)
    /// Anything else, or `/new`.
    case new
}

/// Decides which Claude Code session a message goes to.
public func routeMessage(text: String, replyTo: Int64?, threads: [String: ThreadRecord], lastChat: ThreadRecord?,
                         now: Date, recentWindow: TimeInterval = 30 * 60) -> ChatRoute {
    if text.hasPrefix("/new") { return .new }
    if let replyTo, let t = threads[String(replyTo)] {
        if let s = t.sessionId { return .resume(s) }
        if let task = t.taskId { return .aboutTask(task) }
    }
    if let last = lastChat, let s = last.sessionId, now.timeIntervalSince(last.at) < recentWindow {
        return .continueRecent(s)
    }
    return .new
}

/// Splits Claude's answer from its last `PROPOSE: …` line, if it has one.
public func extractProposal(_ text: String) -> (answer: String, proposal: String?) {
    var lines = text.components(separatedBy: "\n")
    while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
    guard let idx = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("PROPOSE:") }) else {
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
    }
    let proposal = lines[idx].trimmingCharacters(in: .whitespaces).dropFirst("PROPOSE:".count).trimmingCharacters(in: .whitespaces)
    lines.remove(at: idx)
    let answer = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    return (answer, proposal.isEmpty ? nil : proposal)
}

/// The instructions appended to every Telegram chat run. `owner` is settings.json `owner.name`;
/// `planeServer` is the Plane MCP server's name in Claude Code.
public func telegramSystemPrompt(owner: String = defaultOwnerName, planeServer: String = "plane") -> String {
    """
    You are answering \(owner) through a Telegram bot run by The Companion on their Mac. They are reading on their phone.
    - Answer briefly in plain text: short paragraphs or simple dashes. No Markdown tables, no headings.
    - You can read Plane (\(planeServer) tools), The List (the-list tools) and the files in this folder. Look things up instead of guessing.
    - Never change anything yourself: no Plane comments or edits, no task changes, no file edits. Write tools are blocked in this mode.
    - When an action would help (post a Plane comment, add or tick a task, update a work item), write the exact text you'd use in your answer, then end with exactly one line: PROPOSE: <one sentence saying what you'll do>. They get a Confirm button; if they tap it you'll be told to do it.
    - When the message starts with "Confirmed:", do the proposed action now, then say in one line what you did.
    """
}

/// E14.5: appended after `telegramSystemPrompt`. OpenRig runs the owner's agent teams, one per project.
public func rigSystemPrompt(owner: String = defaultOwnerName) -> String {
    """
    OpenRig teams (agent teams in tmux on this Mac, one rig per project). You may run single rig commands with Bash, one per call, with no ; & | $ < > or backslashes:
    - rig ps -A (every team and its status), rig ps --nodes -A (every agent and what it's doing), rig ps --nodes --rig <rig>
    - rig capture <seat>@<rig> --lines 30 (read an agent's screen)
    - rig queue list -A (open tasks), rig queue list -A -a --limit 20 (recent, closed too), rig queue show <id> --full
    - rig status, rig parked
    For "what's every team doing", read rig ps -A and rig ps --nodes -A, then summarise per team in a few lines: who's working, who's waiting on \(owner) and why, open tasks.
    To hand a team work, find its lead seat from rig ps --nodes --rig <rig> (the seat whose role is lead or orchestrator, else the first agent), write the task, and end with: PROPOSE: queue for <seat>@<rig>: <one-line summary>. When confirmed, run exactly: rig queue create --source \(ownerHandle(owner))@external --destination <seat>@<rig> --summary "<summary>" --body "<the task, what done looks like, and to report back>". Keep quotes out of the summary and body text.
    You can't type into agents or answer their permission prompts, and never will here. When an agent is waiting on a prompt, say which and what it asks, and tell \(owner) to answer it in the OpenRig dashboard.
    """
}

/// The first message of a session about one task.
public func taskPrompt(_ item: ItemView, question: String) -> String {
    var lines = ["This is about a task in The List: \"\(item.title)\" (id \(item.id ?? "?"))."]
    if let link = item.meta["link"] { lines.append("Link: \(link)") }
    if let note = item.meta["note"] { lines.append("Note: \(note)") }
    if let key = item.meta["plane"] { lines.append("Plane tag key: \(key)") }
    lines.append("")
    lines.append(question)
    return lines.joined(separator: "\n")
}
