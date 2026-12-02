// E16: Teams review. Claude Code reads your Microsoft Teams (chats and channels) through the
// claude.ai Microsoft 365 connector and proposes what concerns you; you pick what goes to The List.
// This file is pure, for fixture-check: the checkpoint state, the prompt, the dedupe and the filing.
// The process run lives in the app (TeamsReviewer).
import Foundation

// MARK: - What a run returns

public enum TeamsSourceKind: String, Codable, Sendable {
    case chat, channel
}

/// Where an item came from.
public struct TeamsSource: Codable, Equatable, Sendable {
    public var kind: TeamsSourceKind
    /// The chat's topic ("Web Devs"), "1:1 with <name>", or "<team> › <channel>".
    public var name: String
    /// Who wrote the message.
    public var from: String
    /// When it was sent, ISO 8601.
    public var at: String
    /// The message's Teams web link, when there is one.
    public var link: String?
    /// The relevant words, quoted.
    public var quote: String

    public init(kind: TeamsSourceKind, name: String, from: String, at: String, link: String? = nil, quote: String) {
        self.kind = kind
        self.name = name
        self.from = from
        self.at = at
        self.link = link
        self.quote = quote
    }
}

/// One thing in Teams that concerns you, proposed as a task.
public struct TeamsItem: Codable, Equatable, Sendable, Identifiable {
    /// `chat:<chatId>/<messageId>` or `channel:<teamId>/<channelId>/<messageId>`.
    public var key: String
    /// The task, as it would read in The List.
    public var title: String
    /// Why this is yours.
    public var why: String
    /// "P0"…"P3".
    public var priority: String
    /// YYYY-MM-DD, when a date was asked for.
    public var due: String?
    public var project: String?
    public var group: String?
    public var source: TeamsSource

    public var id: String { key }

    public init(key: String, title: String, why: String, priority: String = "P2", due: String? = nil,
                project: String? = nil, group: String? = nil, source: TeamsSource) {
        self.key = key
        self.title = title
        self.why = why
        self.priority = priority
        self.due = due
        self.project = project
        self.group = group
        self.source = source
    }
}

/// The run's structured output (`--json-schema teamsReviewSchema`).
public struct TeamsReviewOutput: Codable, Sendable {
    public var items: [TeamsItem]
    /// The whole context file rewritten, or nil when nothing new was learned.
    public var context: String?

    public init(items: [TeamsItem], context: String? = nil) {
        self.items = items
        self.context = context
    }
}

// MARK: - Checkpoint (data/teams-review.json)

public enum TeamsSeenStatus: String, Codable, Sendable {
    /// Proposed, waiting for you to pick.
    case pending
    /// Went to The List.
    case added
    /// Not wanted; never proposed again.
    case skipped
}

public struct TeamsSeen: Codable, Equatable, Sendable {
    public var status: TeamsSeenStatus
    public var title: String
    public var source: String
    /// When it was proposed, then when it was decided.
    public var at: Date
    public var taskId: String?

    public init(status: TeamsSeenStatus, title: String, source: String, at: Date, taskId: String? = nil) {
        self.status = status
        self.title = title
        self.source = source
        self.at = at
        self.taskId = taskId
    }
}

public struct TeamsRun: Codable, Equatable, Sendable {
    public var at: Date
    public var days: Int
    public var model: String
    /// Items the run returned.
    public var found: Int
    /// Items left after the dedupe.
    public var new: Int
    public var seconds: Int
    public var error: String?

    public init(at: Date, days: Int, model: String, found: Int = 0, new: Int = 0, seconds: Int = 0, error: String? = nil) {
        self.at = at
        self.days = days
        self.model = model
        self.found = found
        self.new = new
        self.seconds = seconds
        self.error = error
    }
}

public struct TeamsReviewState: Codable, Equatable, Sendable {
    /// When the context file was first written by a run.
    public var contextBuiltAt: Date?
    /// The stretch of time already reviewed. A run only reads outside it (with an hour's overlap).
    public var coveredFrom: Date?
    public var coveredThrough: Date?
    public var lastRun: TeamsRun?
    /// key → what became of it. The hard guarantee that nothing is proposed twice.
    public var seen: [String: TeamsSeen] = [:]
    /// The last run's items still waiting to be picked.
    public var pending: [TeamsItem] = []

    public init() {}

    enum CodingKeys: String, CodingKey {
        case contextBuiltAt, coveredFrom, coveredThrough, lastRun, seen, pending
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contextBuiltAt = try? c.decodeIfPresent(Date.self, forKey: .contextBuiltAt)
        coveredFrom = try? c.decodeIfPresent(Date.self, forKey: .coveredFrom)
        coveredThrough = try? c.decodeIfPresent(Date.self, forKey: .coveredThrough)
        lastRun = try? c.decodeIfPresent(TeamsRun.self, forKey: .lastRun)
        seen = (try? c.decodeIfPresent([String: TeamsSeen].self, forKey: .seen)) ?? [:]
        pending = (try? c.decodeIfPresent([TeamsItem].self, forKey: .pending)) ?? []
    }

    /// Forgets decided items older than `days` (pending ones stay until picked).
    public mutating func prune(now: Date, days: Double = 60) {
        let cutoff = now.addingTimeInterval(-days * 86400)
        seen = seen.filter { $0.value.status == .pending || $0.value.at > cutoff }
    }
}

public func teamsReviewStatePath(forTodoPath todoPath: String) -> String {
    URL(fileURLWithPath: todoPath).deletingLastPathComponent().appendingPathComponent("teams-review.json").path
}

/// What the runs know about you. Written by the first run (Opus), kept up by later ones, and
/// yours to edit.
public func teamsContextPath(forTodoPath todoPath: String) -> String {
    URL(fileURLWithPath: todoPath).deletingLastPathComponent().appendingPathComponent("teams-context.md").path
}

public func readTeamsReviewState(path: String) -> TeamsReviewState {
    guard let data = FileManager.default.contents(atPath: path) else { return TeamsReviewState() }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode(TeamsReviewState.self, from: data)) ?? TeamsReviewState()
}

public func writeTeamsReviewState(_ state: TeamsReviewState, path: String) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(state)
    data.append(0x0A)
    try writeFileAtomic(path, [UInt8](data))
}

/// The context file's text, or nil if there isn't one yet (or it's blank).
public func readTeamsContext(path: String) -> String? {
    guard let s = try? String(contentsOfFile: path, encoding: .utf8),
          !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return s
}

/// Writes the context file, keeping the previous one as `teams-context.md.bak`.
public func writeTeamsContext(_ text: String, path: String) throws {
    if FileManager.default.fileExists(atPath: path) {
        let bak = path + ".bak"
        try? FileManager.default.removeItem(atPath: bak)
        try? FileManager.default.copyItem(atPath: path, toPath: bak)
    }
    var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    body += "\n"
    try writeFileAtomic(path, Array(body.utf8))
}

// MARK: - What to read

/// The parts of `[now − days, now]` not reviewed yet. Each starts an hour before the covered
/// stretch ends, so a message sent while the last run was reading isn't missed.
public func teamsUnreadRanges(days: Int, now: Date, coveredFrom: Date?, coveredThrough: Date?) -> [DateInterval] {
    let start = now.addingTimeInterval(-Double(days) * 86400)
    guard let from = coveredFrom, let through = coveredThrough, from < through, through > start else {
        return [DateInterval(start: start, end: now)]
    }
    var out: [DateInterval] = []
    if start < from { out.append(DateInterval(start: start, end: min(from.addingTimeInterval(3600), now))) }
    let tailStart = max(start, through.addingTimeInterval(-3600))
    if tailStart < now { out.append(DateInterval(start: tailStart, end: now)) }
    return out
}

/// After a run of `[now − days, now]`: the stretch covered now. Joined to the old one when they
/// touch, else the new one replaces it (the recent stretch is the one worth remembering).
public func teamsWidenCovered(days: Int, now: Date, from: Date?, through: Date?) -> (from: Date, through: Date) {
    let start = now.addingTimeInterval(-Double(days) * 86400)
    guard let from, let through, through.addingTimeInterval(3600) >= start else { return (start, now) }
    return (min(from, start), max(through, now))
}

// MARK: - Dedupe

/// Lower-case words only, so "Reply to Sam — re: logos" and "reply to sam re logos" match.
public func normalizedTitle(_ s: String) -> String {
    s.lowercased().unicodeScalars
        .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        .reduce(into: "") { $0.append($1) }
        .split(separator: " ").joined(separator: " ")
}

/// The message id at the end of a Teams key or a `teams.microsoft.com/l/message/<chat>/<id>` link.
public func teamsMessageId(key: String) -> String? {
    guard let last = key.split(separator: "/").last, !last.isEmpty, key.contains("/") else { return nil }
    return String(last)
}

public func teamsMessageId(link: String) -> String? {
    guard let r = link.range(of: "/l/message/") else { return nil }
    let parts = link[r.upperBound...].split(separator: "?", maxSplits: 1)[0].split(separator: "/")
    return parts.count >= 2 ? String(parts[1]) : nil
}

/// Open tasks, as the dedupe sees them: their titles, `teams:` keys, and the Teams messages they link to.
public struct OpenTaskIndex: Sendable {
    public var titles: Set<String> = []
    public var keys: Set<String> = []
    public var messageIds: Set<String> = []
    public var titleList: [String] = []

    public init(_ items: [ItemView]) {
        for item in items where !item.done {
            titles.insert(normalizedTitle(item.title))
            titleList.append(item.title)
            if let k = item.meta["teams"] { keys.insert(k) }
            if let link = item.meta["link"], let m = teamsMessageId(link: link) { messageIds.insert(m) }
        }
    }
}

/// Folds a run's output into the state: drops anything seen before, already on the list (same
/// `teams:` key, same Teams message, or same title) or repeated in the run, and adds the rest to
/// `pending`. Returns the new items.
@discardableResult
public func mergeTeamsReview(_ output: TeamsReviewOutput, into state: inout TeamsReviewState, open: OpenTaskIndex,
                             days: Int, now: Date) -> [TeamsItem] {
    var fresh: [TeamsItem] = []
    var batch = Set<String>()
    for var item in output.items {
        item.key = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
        item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !item.key.isEmpty, !item.title.isEmpty, state.seen[item.key] == nil, !open.keys.contains(item.key),
              batch.insert(item.key).inserted else { continue }
        if let m = teamsMessageId(key: item.key), open.messageIds.contains(m) { continue }
        if let link = item.source.link, let m = teamsMessageId(link: link), open.messageIds.contains(m) { continue }
        if open.titles.contains(normalizedTitle(item.title)) { continue }
        if Priority(rawValue: item.priority.uppercased()) == nil { item.priority = "P2" } else { item.priority = item.priority.uppercased() }
        fresh.append(item)
        state.seen[item.key] = TeamsSeen(status: .pending, title: item.title, source: item.source.name, at: now)
    }
    state.pending += fresh
    let covered = teamsWidenCovered(days: days, now: now, from: state.coveredFrom, through: state.coveredThrough)
    state.coveredFrom = covered.from
    state.coveredThrough = covered.through
    return fresh
}

/// Records the picks: added items get their task id, the rest are skipped for good. Both leave `pending`.
public func recordTeamsDecisions(_ state: inout TeamsReviewState, added: [String: String], skipped: [String], items: [TeamsItem], now: Date) {
    let byKey = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    for (key, taskId) in added {
        let item = byKey[key]
        state.seen[key] = TeamsSeen(status: .added, title: item?.title ?? state.seen[key]?.title ?? "",
                                    source: item?.source.name ?? state.seen[key]?.source ?? "", at: now, taskId: taskId)
    }
    for key in skipped where added[key] == nil {
        let item = byKey[key]
        state.seen[key] = TeamsSeen(status: .skipped, title: item?.title ?? state.seen[key]?.title ?? "",
                                    source: item?.source.name ?? state.seen[key]?.source ?? "", at: now)
    }
    let done = Set(added.keys).union(skipped)
    state.pending.removeAll { done.contains($0.key) }
}

// MARK: - Filing

/// The task an item becomes: `src:teams`, its Teams link, and where it came from as the note.
public func teamsTaskInput(for item: TeamsItem, today: String) -> AddInput {
    let quote = item.source.quote.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    let shortQuote = quote.count > 240 ? String(quote.prefix(239)) + "…" : quote
    var note = "From \(item.source.name) · \(item.source.from)"
    if !shortQuote.isEmpty { note += ": \(shortQuote)" }
    let due = item.due.flatMap { d in d.count == 10 && d.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil ? d : nil }
    func clean(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }
    return AddInput(
        title: item.title,
        priority: Priority(rawValue: item.priority.uppercased()) ?? .p2,
        due: due,
        project: clean(item.project)?.lowercased(),
        group: clean(item.group)?.lowercased(),
        src: "teams",
        link: clean(item.source.link),
        note: note,
        added: today
    )
}

/// Files the picked items in TODO.md in one locked write. An item whose `teams:` key is already on
/// a task (open or done) is left alone. Returns key → task id for every item that has a task now.
@discardableResult
public func fileTeamsItems(todoPath: String, _ items: [TeamsItem], today: String) throws -> [String: String] {
    guard !items.isEmpty else { return [:] }
    return try withTodoFile(at: todoPath) { doc in
        var byKey: [String: String] = [:]
        for case let .item(node) in doc.nodes {
            if let key = node.fields.meta["teams"], let id = node.fields.id { byKey[key] = id }
        }
        var out: [String: String] = [:]
        for item in items {
            if let existing = byKey[item.key] {
                out[item.key] = existing
                continue
            }
            let node = addTodo(doc, teamsTaskInput(for: item, today: today))
            node.fields.meta["teams"] = item.key
            if let id = node.fields.id {
                byKey[item.key] = id
                out[item.key] = id
            }
        }
        return out
    }
}

// MARK: - The run's instructions

public let teamsFirstModel = "claude-opus-5-5"
public let teamsModel = "claude-sonnet-5-5"

/// Appended to the system prompt of every Teams review run.
public let teamsSystemPrompt = """
You are reviewing Microsoft Teams for the signed-in user (the person get_me returns) for The Companion, their menu bar todo app. Your job: find what in Teams needs them, so they can pick what goes on their todo list. Call them by their first name.

Tools: the Microsoft 365 connector (read-only) and The List's list_todos and get_settings. Nothing else runs. Never send, reply, react or change anything.
How to read Teams:
- get_me once, to know who they are and their id.
- chat_message_search with afterDateTime/beforeDateTime for each range you're given, query "*", paging with offset until done. It covers chats and channels. Also search with their name as recipient and as the query, so direct asks surface.
- teams_list_chats for chat names and members; teams_list_teams and teams_list_channels, then teams_list_channel_messages, for channels they belong to (check replies with parentMessageId when a thread looks like it involves them). If listing teams is forbidden, rely on chat_message_search for channels.
- read_resource on a teams:/// uri for a message's full body, mentions and replies, whenever the preview isn't enough to judge.

What concerns them (return these):
- an @mention of them, or a question or request addressed to them by name or in a 1:1
- an approval, review, sign-off or decision waiting on them
- something they said they would do ("I'll send…", "will check…")
- a deadline or meeting prep that involves them
- a 1:1 or small group thread where the last message is someone else's and waits on their answer
Don't return: FYI chatter, announcements, things addressed to others, asks they already answered or did after they were made (check for their later reply), automated or bot posts, and anything you were told was already surfaced or is already on their list.

Each item:
- key: chat:<chatId>/<messageId> or channel:<teamId>/<channelId>/<messageId>, of the message that makes it theirs (the ask, not a later reply). Keys must be exact ids from the tools.
- title: an imperative task in their voice, under 100 characters, naming the person: "Reply to Sam on the website launch date".
- why: one short line on why it's theirs.
- priority: P0 due today, overdue or blocking someone now; P1 within 7 days or someone is waiting on them; P2 has a next step, no date; P3 nice-to-have.
- due: YYYY-MM-DD only if a date was asked for, else null.
- project and group: from get_settings groups and their projects (e.g. group "work", project "website"), or null.
- source: kind (chat or channel); name (the chat topic, "1:1 with <name>", or "<team> › <channel>"); from (sender's display name); at (ISO time sent); link (the message's webUrl if you have it, else null); quote (the relevant words, under 300 characters).
Merge several messages about one ask into one item. Return an empty items list if nothing new needs them; that's a fine answer.
"""

/// The JSON Schema for `--json-schema`. Every key is required; optional values are nullable.
public let teamsReviewSchema = #"""
{"type":"object","additionalProperties":false,"required":["items","context"],"properties":{
"items":{"type":"array","items":{"type":"object","additionalProperties":false,
"required":["key","title","why","priority","due","project","group","source"],"properties":{
"key":{"type":"string"},"title":{"type":"string"},"why":{"type":"string"},
"priority":{"type":"string","enum":["P0","P1","P2","P3"]},
"due":{"type":["string","null"]},"project":{"type":["string","null"]},"group":{"type":["string","null"]},
"source":{"type":"object","additionalProperties":false,"required":["kind","name","from","at","link","quote"],"properties":{
"kind":{"type":"string","enum":["chat","channel"]},"name":{"type":"string"},"from":{"type":"string"},
"at":{"type":"string"},"link":{"type":["string","null"]},"quote":{"type":"string"}}}}}},
"context":{"type":["string","null"]}}}
"""#

private func isoLocal(_ d: Date, _ tz: TimeZone) -> String {
    let f = ISO8601DateFormatter()
    f.timeZone = tz
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: d)
}

/// The run's message (on stdin): the window and what's left to read in it, what it knows about
/// the user, what it already surfaced, their recent picks and their open tasks.
public func teamsReviewPrompt(days: Int, now: Date, state: TeamsReviewState, context: String?, open: OpenTaskIndex,
                              rebuild: Bool, timeZone: TimeZone = .current) -> String {
    var p: [String] = []
    let start = now.addingTimeInterval(-Double(days) * 86400)
    p.append("Review the user's Teams for the last \(days == 1 ? "day" : "\(days) days"): \(isoLocal(start, timeZone)) to \(isoLocal(now, timeZone)) (their time zone is \(timeZone.identifier)).")
    let ranges = teamsUnreadRanges(days: days, now: now, coveredFrom: state.coveredFrom, coveredThrough: state.coveredThrough)
    if ranges.count == 1, ranges[0].start == start {
        p.append("Read messages sent in that whole window.")
    } else {
        p.append("Messages from \(isoLocal(state.coveredFrom!, timeZone)) to \(isoLocal(state.coveredThrough!, timeZone)) were reviewed already. Read only messages sent in:")
        for r in ranges { p.append("- \(isoLocal(r.start, timeZone)) to \(isoLocal(r.end, timeZone))") }
        p.append("You may open older messages for context, e.g. to see whether they answered.")
    }

    p.append("")
    if let context, !rebuild {
        p.append("## What you know about the user (teams-context.md, which they may have edited; trust it)")
        p.append(context.trimmingCharacters(in: .whitespacesAndNewlines))
        p.append("")
        p.append("Set `context` to null unless you learned something lasting (a new person, chat, role or pattern). Then return the whole file, rewritten with it, keeping their edits and the same sections. Keep it under 6000 characters.")
    } else {
        p.append("## Build their context first")
        if let context { p.append("They asked for a fresh context. The old one, for reference:\n\(context.trimmingCharacters(in: .whitespacesAndNewlines))\n") }
        p.append("""
        No context file yet: this run sets it up for every later run, so read widely (all their chats and channels in the window, their members, get_settings) before judging. Return `context` as Markdown under 6000 characters with these sections:
        # Me in Teams
        ## About me (name, role, the products or projects I own or work on, how I work)
        ## People (who's who: name, role, what they usually need from me)
        ## Chats and channels (each one that matters: what it's for, its product, and how relevant it is to me: high, medium, low or ignore)
        ## What counts as mine (patterns of asks that are mine to act on, and lookalikes that aren't)
        ## Learned from picks (leave empty for now)
        """)
    }

    let decided = state.seen.filter { $0.value.status != .pending }.sorted { $0.value.at > $1.value.at }
    let picks = decided.prefix(30)
    if !picks.isEmpty {
        p.append("")
        p.append("## Their recent picks (learn what they want; fold lasting patterns into `context`)")
        for (_, s) in picks { p.append("- \(s.status == .added ? "added" : "skipped"): \(s.title) (\(s.source))") }
    }

    let surfaced = state.seen.sorted { $0.value.at > $1.value.at }.prefix(200)
    if !surfaced.isEmpty {
        p.append("")
        p.append("## Already surfaced. Don't return these keys, or the same ask under another key")
        for (key, s) in surfaced { p.append("- \(key): \(s.title)") }
    }

    if !open.titleList.isEmpty {
        p.append("")
        p.append("## Already on their list (open tasks). Don't return these again")
        for t in open.titleList.prefix(150) { p.append("- \(t)") }
    }

    p.append("")
    p.append("Answer with the structured output only.")
    return p.joined(separator: "\n")
}
