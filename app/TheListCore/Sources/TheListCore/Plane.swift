// E13.1: Plane tags. Turns what the Plane API returns into "you were tagged" records, decides when
// one is resolved, and files them in TODO.md. Network calls live in the app (PlaneWatcher); this
// file is pure so fixture-check can cover it.
import Foundation

// MARK: - API shapes (only the fields used)

public struct PlaneProject: Decodable, Equatable, Sendable {
    public let id: String
    public let identifier: String
    public let name: String
    public let archived_at: String?

    public init(id: String, identifier: String, name: String, archived_at: String? = nil) {
        self.id = id
        self.identifier = identifier
        self.name = name
        self.archived_at = archived_at
    }
}

public struct PlaneIssue: Decodable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let sequence_id: Int
    public let project: String
    public let state: String?
    public let assignees: [String]
    public let description_html: String?
    public let created_at: String
    public let created_by: String?
    public let updated_at: String
    public let updated_by: String?

    public init(id: String, name: String, sequence_id: Int, project: String, state: String? = nil,
                assignees: [String] = [], description_html: String? = nil, created_at: String,
                created_by: String? = nil, updated_at: String, updated_by: String? = nil) {
        self.id = id
        self.name = name
        self.sequence_id = sequence_id
        self.project = project
        self.state = state
        self.assignees = assignees
        self.description_html = description_html
        self.created_at = created_at
        self.created_by = created_by
        self.updated_at = updated_at
        self.updated_by = updated_by
    }
}

public struct PlaneComment: Decodable, Equatable, Sendable {
    public let id: String
    public let comment_html: String?
    public let actor: String?
    public let created_at: String

    public init(id: String, comment_html: String?, actor: String?, created_at: String) {
        self.id = id
        self.comment_html = comment_html
        self.actor = actor
        self.created_at = created_at
    }
}

public struct PlaneActivity: Decodable, Equatable, Sendable {
    public let field: String?
    public let new_identifier: String?
    public let actor: String?
    public let created_at: String

    public init(field: String?, new_identifier: String?, actor: String?, created_at: String) {
        self.field = field
        self.new_identifier = new_identifier
        self.actor = actor
        self.created_at = created_at
    }
}

public struct PlaneState: Decodable, Equatable, Sendable {
    public let id: String
    public let group: String
}

public struct PlaneMember: Decodable, Equatable, Sendable {
    public let id: String
    public let display_name: String?
    public let first_name: String?
    public let last_name: String?

    public var displayName: String {
        let full = [first_name, last_name].compactMap { $0 }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !full.isEmpty { return full }
        return display_name ?? "someone"
    }
}

/// Plane's paged list envelope.
public struct PlanePage<T: Decodable>: Decodable {
    public let results: [T]
    public let next_cursor: String?
    public let next_page_results: Bool?
}

// MARK: - Tags

public enum PlaneTagKind: String, Codable, Sendable {
    case comment, description, assignment

    var prefix: String {
        switch self {
        case .comment: "c"
        case .description: "d"
        case .assignment: "a"
        }
    }
}

/// One "you were tagged" event, before it's filed.
public struct PlaneTag: Equatable, Sendable {
    public let kind: PlaneTagKind
    /// `c-<commentId>`, `d-<issueId>` or `a-<issueId>`: the `plane:` value on the task.
    public let key: String
    public let issueId: String
    public let projectId: String
    /// e.g. WEB-260
    public let ref: String
    public let issueName: String
    /// Plane user id of whoever tagged me.
    public let by: String?
    /// ISO time of the tag.
    public let at: String
    /// Plain text of the comment or description, trimmed.
    public let snippet: String
}

/// What has to be known about one project to read its issues.
public struct TagContext: Sendable {
    public let userId: String
    public let projectIdentifier: String
    /// Keys already filed or deliberately skipped.
    public let known: Set<String>
    /// Mentions and description edits older than this are ignored.
    public let mentionCutoff: String
    /// Assignments older than this are ignored (set to the setup time, so the first run isn't a flood).
    public let assignCutoff: String

    public init(userId: String, projectIdentifier: String, known: Set<String>, mentionCutoff: String, assignCutoff: String) {
        self.userId = userId
        self.projectIdentifier = projectIdentifier
        self.known = known
        self.mentionCutoff = mentionCutoff
        self.assignCutoff = assignCutoff
    }
}

/// The result of reading one issue: tags to file, and keys to remember without filing
/// (self-tags, or ones older than the cutoffs).
public struct IssueTags: Equatable, Sendable {
    public var tags: [PlaneTag] = []
    public var skipped: [String] = []
}

/// True if `html` holds a user mention of `userId`. Plane writes mentions as
/// `<mention-component … entity_identifier="<id>" entity_name="user_mention">`, attributes in any order.
public func mentions(html: String?, userId: String) -> Bool {
    guard let html, html.contains(userId) else { return false }
    var rest = Substring(html)
    while let open = rest.range(of: "<mention-component") {
        let tail = rest[open.upperBound...]
        let end = tail.firstIndex(of: ">") ?? tail.endIndex
        let tag = tail[..<end]
        if tag.contains("entity_identifier=\"\(userId)\""), tag.contains("user_mention") { return true }
        rest = tail[end...]
    }
    return false
}

/// HTML to one line of text: tags dropped, common entities decoded, whitespace squeezed.
public func plainText(_ html: String?, limit: Int = 160) -> String {
    guard let html else { return "" }
    var out = ""
    var inTag = false
    for ch in html {
        if ch == "<" { inTag = true; out.append(" "); continue }
        if ch == ">" { inTag = false; continue }
        if !inTag { out.append(ch) }
    }
    for (entity, char) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
        out = out.replacingOccurrences(of: entity, with: char)
    }
    let squeezed = out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    guard squeezed.count > limit else { return squeezed }
    return String(squeezed.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
}

/// Plane timestamps (`2026-11-19T13:07:33.895670Z`) to Date. Fractions are dropped.
public func planeDate(_ s: String) -> Date? {
    guard s.count >= 19 else { return nil }
    var c = DateComponents()
    c.timeZone = TimeZone(identifier: "UTC")
    let p = Array(s.prefix(19))
    func num(_ r: Range<Int>) -> Int? { Int(String(p[r])) }
    guard let y = num(0..<4), let mo = num(5..<7), let d = num(8..<10), let h = num(11..<13),
          let mi = num(14..<16), let se = num(17..<19) else { return nil }
    (c.year, c.month, c.day, c.hour, c.minute, c.second) = (y, mo, d, h, mi, se)
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return cal.date(from: c)
}

/// Date to a Plane-style UTC timestamp, so string and Date comparisons agree.
public func planeTimestamp(_ date: Date) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.000000Z", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
}

func isOnOrAfter(_ a: String, _ b: String) -> Bool {
    guard let da = planeDate(a), let db = planeDate(b) else { return a >= b }
    return da >= db
}

/// Does reading this issue need its activity log? Only to date an assignment or a description
/// mention that hasn't been seen before.
public func needsActivities(_ issue: PlaneIssue, ctx: TagContext) -> Bool {
    let a = "a-\(issue.id)", d = "d-\(issue.id)"
    if issue.assignees.contains(ctx.userId), !ctx.known.contains(a) { return true }
    if mentions(html: issue.description_html, userId: ctx.userId), !ctx.known.contains(d) { return true }
    return false
}

/// Every new tag of me in one issue. `activities` is needed only when `needsActivities` says so.
public func tagsFrom(issue: PlaneIssue, comments: [PlaneComment], activities: [PlaneActivity], ctx: TagContext) -> IssueTags {
    var out = IssueTags()
    let ref = "\(ctx.projectIdentifier)-\(issue.sequence_id)"
    func tag(_ kind: PlaneTagKind, _ id: String, by: String?, at: String, snippet: String) -> PlaneTag {
        PlaneTag(kind: kind, key: "\(kind.prefix)-\(id)", issueId: issue.id, projectId: issue.project, ref: ref,
                 issueName: issue.name, by: by, at: at, snippet: snippet)
    }

    for c in comments where mentions(html: c.comment_html, userId: ctx.userId) {
        let key = "c-\(c.id)"
        guard !ctx.known.contains(key) else { continue }
        if c.actor == ctx.userId || !isOnOrAfter(c.created_at, ctx.mentionCutoff) {
            out.skipped.append(key)
        } else {
            out.tags.append(tag(.comment, c.id, by: c.actor, at: c.created_at, snippet: plainText(c.comment_html)))
        }
    }

    let descKey = "d-\(issue.id)"
    if mentions(html: issue.description_html, userId: ctx.userId), !ctx.known.contains(descKey) {
        // When was the description last edited, and by whom? A new issue counts as an edit by its creator.
        let edit = activities.filter { $0.field == "description" }.max { ($0.created_at) < ($1.created_at) }
        let by = edit?.actor ?? issue.created_by
        let at = edit?.created_at ?? issue.created_at
        if by == ctx.userId || !isOnOrAfter(at, ctx.mentionCutoff) {
            out.skipped.append(descKey)
        } else {
            out.tags.append(tag(.description, issue.id, by: by, at: at, snippet: plainText(issue.description_html)))
        }
    }

    let assignKey = "a-\(issue.id)"
    if issue.assignees.contains(ctx.userId), !ctx.known.contains(assignKey) {
        // Plane logs a later assignment as an `assignees` activity; one made at creation isn't logged.
        let assigned = activities.filter { $0.field == "assignees" && $0.new_identifier == ctx.userId }
            .max { $0.created_at < $1.created_at }
        let by = assigned?.actor ?? issue.created_by
        let at = assigned?.created_at ?? issue.created_at
        if by == ctx.userId || !isOnOrAfter(at, ctx.assignCutoff) {
            out.skipped.append(assignKey)
        } else {
            out.tags.append(tag(.assignment, issue.id, by: by, at: at, snippet: ""))
        }
    }
    return out
}

/// Why an open tag is resolved, or nil if it isn't: I commented on the issue after the tag
/// ("replied"), or the issue reached a completed or cancelled state ("closed").
public func resolution(taggedAt: String, issue: PlaneIssue, comments: [PlaneComment], stateGroup: String?, userId: String) -> String? {
    if let g = stateGroup, g == "completed" || g == "cancelled" { return "closed" }
    let replied = comments.contains { c in
        c.actor == userId && isOnOrAfter(c.created_at, taggedAt) && c.created_at != taggedAt
    }
    return replied ? "replied" : nil
}

/// Plane project identifier → The List's `project` key, from settings.json `plane.projects`
/// (e.g. `{"WEB": "website"}`, any case). Anything unmapped gets no project.
public func projectFor(identifier: String, projects: [String: String]) -> String? {
    let id = identifier.uppercased()
    return projects.first { $0.key.uppercased() == id }?.value
}

/// The task a tag becomes: P1, `src:plane`, linked to the work item, in `group` (settings.json
/// `plane.group`) when one is set.
public func taskInput(for tag: PlaneTag, byName: String, baseURL: String, workspace: String, today: String,
                      projects: [String: String] = [:], group: String? = nil) -> AddInput {
    let title: String
    switch tag.kind {
    case .comment: title = "Reply to \(byName) on \(tag.ref): \(tag.issueName)"
    case .description: title = "\(byName) mentioned you in \(tag.ref): \(tag.issueName)"
    case .assignment: title = "Assigned by \(byName): \(tag.ref) \(tag.issueName)"
    }
    let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
    return AddInput(
        title: title,
        priority: .p1,
        project: projectFor(identifier: String(tag.ref.split(separator: "-").first ?? ""), projects: projects),
        group: group,
        src: "plane",
        link: "\(base)/\(workspace)/browse/\(tag.ref)/",
        note: tag.snippet.isEmpty ? nil : "\(byName): \(tag.snippet)",
        added: today
    )
}

/// Files new tags in TODO.md in one locked write. A tag whose `plane:` key is already on a task
/// (open or done) is left alone. Returns key → task id for every tag that has a task now.
@discardableResult
public func fileTags(todoPath: String, _ tags: [(PlaneTag, AddInput)]) throws -> [String: String] {
    guard !tags.isEmpty else { return [:] }
    return try withTodoFile(at: todoPath) { doc in
        var byKey: [String: String] = [:]
        for case let .item(item) in doc.nodes {
            if let key = item.fields.meta["plane"], let id = item.fields.id { byKey[key] = id }
        }
        var out: [String: String] = [:]
        for (tag, input) in tags {
            if let existing = byKey[tag.key] {
                out[tag.key] = existing
                continue
            }
            let item = addTodo(doc, input)
            item.fields.meta["plane"] = tag.key
            if let id = item.fields.id {
                byKey[tag.key] = id
                out[tag.key] = id
            }
        }
        return out
    }
}

/// Ticks a task by id. Returns false if it's gone or already done.
@discardableResult
public func completeTask(todoPath: String, id: String, today: String = today()) throws -> Bool {
    try withTodoFile(at: todoPath) { doc in
        let open = deriveViews(doc).items.contains { $0.id == id && !$0.done }
        guard open else { return false }
        return completeTodo(doc, id: id, date: today) != nil
    }
}
