import Foundation
import Observation
import os
import TheListCore

private let log = Logger(subsystem: "com.jbanayo.thelist", category: "telegram")

/// E13: Plane tags into The List, a Telegram digest at set times, and chat with Claude Code from
/// Telegram. State lives in data/companion-state.json; settings in data/settings.json (`plane`,
/// `telegram`). Runs only while the app is open.
@MainActor
@Observable
final class TelegramCompanion {
    /// Set up (settings and tokens present).
    private(set) var configured = false
    private(set) var enabled = false
    /// "Checked 14:30 · 3 tags open", or what went wrong.
    private(set) var status: String?
    private(set) var answering = 0
    /// A digest is being checked and sent; the popover shows a spinner and won't start another.
    private(set) var digestBusy = false

    @ObservationIgnored let todoPath: String
    @ObservationIgnored let settingsPath: String
    @ObservationIgnored let statePath: String
    @ObservationIgnored private(set) var state: CompanionState
    @ObservationIgnored private var config = CompanionConfig()
    @ObservationIgnored private var plane: PlaneSource?
    @ObservationIgnored private var telegram: TelegramClient?
    @ObservationIgnored private var chat: ChatEngine?
    /// Swapped out by SelfTest; otherwise built from settings and token files.
    @ObservationIgnored private let injected: (plane: PlaneSource, telegram: TelegramClient, chat: ChatEngine)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var lastScanRun: Date?
    @ObservationIgnored private var queue: [ChatJob] = []
    @ObservationIgnored private var chatBusy = false
    @ObservationIgnored var now: () -> Date = Date.init
    /// E14.4: the latest OpenRig read, for the digest's Teams block.
    @ObservationIgnored private(set) var lastRigSnapshot = RigSnapshot()
    @ObservationIgnored private var rigAlerting = false
    @ObservationIgnored private var lastQueueHistoryRead: Date?

    struct ChatJob {
        var prompt: String
        var resume: String?
        var taskId: String?
        var replyTo: Int64?
        var allowWrites: Bool
        var late: Bool
    }

    struct ScanResult {
        var added: [PlaneTag] = []
        var resolved: [(key: String, why: String)] = []
        var skipped: [String] = []
    }

    init(todoPath: String, injected: (plane: PlaneSource, telegram: TelegramClient, chat: ChatEngine)? = nil) {
        self.todoPath = todoPath
        self.settingsPath = TheListCore.settingsPath(forTodoPath: todoPath)
        self.statePath = companionStatePath(forTodoPath: todoPath)
        self.injected = injected
        self.state = readCompanionState(path: companionStatePath(forTodoPath: todoPath))
    }

    // MARK: - Lifecycle

    func start() {
        loadConfig()
        guard configured, enabled, timer == nil else { return }
        // Once a minute: is a digest due? Every 30 minutes: scan Plane.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        poller = Task { [weak self] in await self?.pollLoop() }
        Task { await self.tick() }
        log.info("started")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        poller?.cancel()
        poller = nil
    }

    /// The popover's switch.
    func setEnabled(_ on: Bool) {
        do {
            try setTelegramEnabled(on, path: settingsPath)
        } catch {
            status = "Couldn't save: \(error)"
            return
        }
        stop()
        start()
        if !on { loadConfig() }
    }

    /// Reads settings and tokens without starting timers (the CLI flags use this).
    func loadConfig() {
        config = readCompanionConfig(path: settingsPath)
        guard let p = config.plane, let t = config.telegram else {
            configured = false
            enabled = false
            status = nil
            return
        }
        if let injected {
            plane = injected.plane
            telegram = injected.telegram
            chat = injected.chat
        } else {
            guard let planeToken = readToken(p.tokenPath), let botToken = readToken(t.tokenPath) else {
                configured = false
                status = "Telegram: token file missing. Run TheList --telegram-setup."
                return
            }
            plane = PlaneHTTP(baseURL: p.baseURL, workspace: p.workspace, token: planeToken)
            telegram = TelegramHTTP(token: botToken)
            let repo = URL(fileURLWithPath: todoPath).deletingLastPathComponent().deletingLastPathComponent()
            chat = ClaudeCLI(claudePath: t.claudePath, model: t.model, cwd: t.chatCwd,
                             guardScript: repo.appendingPathComponent("hooks/telegram-guard.sh").path,
                             owner: config.owner, planeServer: p.mcpServer)
        }
        configured = true
        enabled = t.enabled
        if !enabled { status = "Telegram is off" }
    }

    private func readToken(_ path: String) -> String? {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private func save() {
        state.prune(now: now())
        do { try writeCompanionState(state, path: statePath) } catch {
            log.error("state save failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Once a minute: send a digest if one is due, else scan if the last one was 30 minutes ago.
    func tick() async {
        guard enabled, let t = config.telegram else { return }
        if let slot = dueSlot(now: now(), times: t.times, weekdays: t.weekdays, lastSent: state.lastDigest) {
            await runDigest(slot: slot)
        } else if lastScanRun.map({ now().timeIntervalSince($0) >= 30 * 60 }) ?? true {
            _ = try? await scan()
        }
    }

    // MARK: - Plane scan

    /// Reads every Plane issue changed since the last scan, files new tags as tasks, and resolves
    /// tags I replied to or whose issue closed. With `dryRun`, reports without writing anything.
    @discardableResult
    func scan(dryRun: Bool = false) async throws -> ScanResult {
        guard let plane, let pc = config.plane else { throw ChatError(description: "Plane isn't set up") }
        if scanning {
            // Another check is running (the 30-minute one, or a digest's): wait for it, since it
            // files the same tags.
            while scanning { try await Task.sleep(for: .milliseconds(300)) }
            return ScanResult()
        }
        scanning = true
        defer { scanning = false }
        if !dryRun { status = "Checking Plane…" }
        let started = now()

        let setup = state.setupAt.flatMap(planeDate) ?? started
        let mentionCutoff = planeTimestamp(setup.addingTimeInterval(-3 * 86400))
        let since = state.lastScan.flatMap(planeDate).map { planeTimestamp($0.addingTimeInterval(-600)) } ?? mentionCutoff

        let projects: [PlaneProject]
        do {
            projects = try await plane.projects().filter { p in
            let name = p.name.lowercased()
            return p.archived_at == nil && !name.contains("archived") && !name.hasPrefix("archive")
            }
        } catch {
            if !dryRun { status = "Plane check failed: \(error)" }
            throw error
        }
        let names = Dictionary((try? await plane.members())?.map { ($0.id, $0.displayName) } ?? [], uniquingKeysWith: { a, _ in a })
        let open = state.tags.filter { $0.value.resolved == nil }
        let openByIssue = Dictionary(grouping: open, by: { $0.value.issueId })

        var result = ScanResult()
        var known = state.knownKeys
        for (n, project) in projects.enumerated() {
            if !dryRun { status = "Checking Plane · \(n + 1)/\(projects.count) projects" }
            let issues: [PlaneIssue]
            do {
                issues = try await plane.issues(project: project.id, since: since)
            } catch let e as HTTPError where e.status == 403 || e.status == 404 {
                continue // not a member of this project
            }
            guard !issues.isEmpty else { continue }
            var stateGroups: [String: String]?
            for issue in issues {
                let ctx = TagContext(userId: pc.userId, projectIdentifier: project.identifier, known: known,
                                     mentionCutoff: mentionCutoff, assignCutoff: planeTimestamp(setup))
                let comments = try await plane.comments(project: project.id, issue: issue.id)
                let activities = needsActivities(issue, ctx: ctx) ? try await plane.activities(project: project.id, issue: issue.id) : []
                let found = tagsFrom(issue: issue, comments: comments, activities: activities, ctx: ctx)
                result.added += found.tags
                result.skipped += found.skipped
                known.formUnion(found.tags.map { $0.key } + found.skipped)

                for (key, record) in openByIssue[issue.id] ?? [] {
                    if stateGroups == nil {
                        stateGroups = Dictionary((try await plane.states(project: project.id)).map { ($0.id, $0.group) },
                                                 uniquingKeysWith: { a, _ in a })
                    }
                    let group = issue.state.flatMap { stateGroups?[$0] }
                    if let why = resolution(taggedAt: record.taggedAt, issue: issue, comments: comments, stateGroup: group, userId: pc.userId) {
                        result.resolved.append((key, why))
                    }
                }
            }
        }
        lastScanRun = started
        if dryRun { return result }

        let today = TheListCore.today(started)
        let inputs = result.added.map { tag in
            (tag, taskInput(for: tag, byName: tag.by.flatMap { names[$0] } ?? "someone", baseURL: pc.baseURL, workspace: pc.workspace, today: today,
                          projects: pc.projects, group: pc.group))
        }
        let path = todoPath
        let ids = try await Task.detached { try fileTags(todoPath: path, inputs) }.value
        for tag in result.added {
            if let id = ids[tag.key] {
                state.tags[tag.key] = TagRecord(taskId: id, issueId: tag.issueId, projectId: tag.projectId, taggedAt: tag.at)
            }
        }
        state.skipped = Array(Set(state.skipped).union(result.skipped)).sorted()
        for (key, why) in result.resolved {
            guard let id = state.tags[key]?.taskId else { continue }
            state.tags[key]?.resolved = why
            _ = try? await Task.detached { try completeTask(todoPath: path, id: id, today: today) }.value
        }
        syncWithList()
        state.lastScan = planeTimestamp(started)
        save()
        let openNow = state.tags.values.filter { $0.resolved == nil }.count
        status = "Checked \(Self.clock(started)) · \(openNow == 1 ? "1 tag" : "\(openNow) tags") open"
        log.info("scan: \(result.added.count) new, \(result.resolved.count) resolved")
        return result
    }

    /// A tag whose task I ticked (or deleted) in The List is resolved too; reminder counts for
    /// finished tasks are dropped.
    private func syncWithList() {
        let items = (try? readTodoFile(at: todoPath)).map { deriveViews($0).items } ?? []
        let openIds = Set(items.filter { !$0.done }.compactMap(\.id))
        for (key, record) in state.tags where record.resolved == nil && !openIds.contains(record.taskId) {
            state.tags[key]?.resolved = "ticked"
        }
        state.reminders = state.reminders.filter { openIds.contains($0.key) }
    }

    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    // MARK: - OpenRig alerts (E14.4)

    /// After every `rig` read. A team's agent waiting on a prompt for `waitAlertMinutes` gets one
    /// alert with the end of its screen and the dashboard link; a task I or the operator handed
    /// out that closes gets a quiet one-liner (on digest weekdays). Prompts are answered in the
    /// dashboard, never from here.
    func rigsUpdated(_ snap: RigSnapshot, sessions: [AgentWait], reader: RigReading, config rc: OpenRigConfig) {
        lastRigSnapshot = snap
        guard enabled, rc.alerts, let telegram, let t = config.telegram, !rigAlerting else { return }
        rigAlerting = true
        Task { @MainActor in
            defer { rigAlerting = false }
            var history: [RigQueueItem]?
            if lastQueueHistoryRead.map({ now().timeIntervalSince($0) >= 120 }) ?? true {
                history = await reader.queueHistory(limit: 50)
                lastQueueHistoryRead = now()
            }
            var rigState = state.rigs
            let plan = planRigAlerts(snapshot: snap, history: history, state: &rigState, waitMinutes: rc.waitAlertMinutes, now: now())
            let changed = rigState != state.rigs
            state.rigs = rigState
            for var seat in plan.waits {
                if seat.reason.isEmpty, let hook = sessions.first(where: { "\($0.seat)@\($0.rig)" == seat.session }) {
                    seat.reason = hook.reason
                }
                var html = rigWaitAlertHTML(seat, screen: await reader.capture(seat.session, lines: 40))
                if let url = rc.dashboardURL { html += "\n<a href=\"\(url)\">Open the dashboard</a> to answer it." }
                do {
                    _ = try await telegram.send(chat: t.chatId, html: html, text: nil, buttons: [], silent: false, replyTo: nil)
                } catch {
                    log.error("rig alert failed: \(String(describing: error), privacy: .public)")
                }
            }
            let weekday = (Calendar.current.component(.weekday, from: now()) + 5) % 7 + 1 // 1 = Monday
            if t.weekdays.contains(weekday) {
                for item in plan.closed {
                    _ = try? await telegram.send(chat: t.chatId, html: nil, text: rigClosedAlertText(item), buttons: [], silent: true, replyTo: nil)
                }
            }
            if changed || !plan.isEmpty { save() }
        }
    }

    // MARK: - Digest

    private func runDigest(slot: String) async {
        guard let telegram, let t = config.telegram, !digestBusy else { return }
        digestBusy = true
        defer { digestBusy = false }
        do {
            try await scan()
        } catch {
            _ = try? await telegram.send(chat: t.chatId, html: nil, text: "Plane check failed: \(error)", buttons: [], silent: false, replyTo: nil)
        }
        await sendDigest(slot: slot, manual: false)
        state.lastDigest[slot] = TheListCore.today(now())
        save()
    }

    /// The popover's "Send digest": scan first, then send.
    func sendDigestNow() async {
        guard !digestBusy else { return }
        digestBusy = true
        defer { digestBusy = false }
        do { try await scan() } catch { status = "Plane check failed: \(error)" }
        await sendDigest(manual: true)
    }

    /// The digest as it would go out now, without sending it.
    func previewDigest(slot: String? = nil) -> Digest? {
        let today = TheListCore.today(now())
        let items = (try? readTodoFile(at: todoPath)).map { deriveViews($0).items } ?? []
        return renderDigest(digestItems(items, today: today), today: today, reminders: state.reminders, slot: slot ?? Self.clock(now()))
    }

    /// Sends the digest now. `manual` (the popover button, /list) says so when nothing is open.
    func sendDigest(slot: String? = nil, manual: Bool) async {
        guard let telegram, let t = config.telegram else { return }
        syncWithList()
        // E14.4: who's waiting and what's open in each OpenRig team.
        let teams = rigDigestHTML(lastRigSnapshot)
        guard let digest = previewDigest(slot: slot) else {
            if let teams {
                _ = try? await telegram.send(chat: t.chatId, html: teams, text: nil, buttons: [], silent: !manual, replyTo: nil)
                status = "Teams sent · \(Self.clock(now()))"
            } else if manual {
                _ = try? await telegram.send(chat: t.chatId, html: nil, text: "Nothing open from Plane, and nothing due today.", buttons: [], silent: false, replyTo: nil)
                status = "Nothing to send · \(Self.clock(now()))"
            }
            return
        }
        status = "Sending digest…"
        do {
            _ = try await telegram.send(chat: t.chatId, html: digest.header, text: nil, buttons: [], silent: false, replyTo: nil)
            for row in digest.rows {
                let id = try await telegram.send(chat: t.chatId, html: row.text, text: nil,
                                                 buttons: [[TGButton(text: "✓ Done", data: "done:\(row.taskId)")]], silent: true, replyTo: nil)
                state.threads[String(id)] = ThreadRecord(taskId: row.taskId, at: now())
                state.reminders[row.taskId, default: 0] += 1
            }
            if let overflow = digest.overflow {
                _ = try await telegram.send(chat: t.chatId, html: overflow, text: nil, buttons: [], silent: true, replyTo: nil)
            }
            if let teams {
                _ = try await telegram.send(chat: t.chatId, html: teams, text: nil, buttons: [], silent: true, replyTo: nil)
            }
            let n = digest.rows.count
            let count = digest.overflow != nil ? "\(n)+ tasks" : (n == 1 ? "1 task" : "\(n) tasks")
            status = "Digest sent \(Self.clock(now())) · \(count)"
        } catch {
            status = "Digest failed: \(error)"
            log.error("digest failed: \(String(describing: error), privacy: .public)")
        }
        save()
    }

    // MARK: - Telegram updates

    private func pollLoop() async {
        while !Task.isCancelled {
            guard let telegram else { return }
            do {
                let updates = try await telegram.getUpdates(offset: state.telegramOffset, timeout: 50)
                for update in updates {
                    state.telegramOffset = max(state.telegramOffset, update.update_id + 1)
                    save()
                    await handle(update)
                }
            } catch {
                if Task.isCancelled { return }
                log.error("getUpdates: \(String(describing: error), privacy: .public)")
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func handle(_ update: TGUpdate) async {
        guard let t = config.telegram else { return }
        if let cb = update.callback_query {
            guard let msg = cb.message, isFromOwner(chatId: msg.chat.id, fromId: cb.from.id, config: t) else { return }
            await handleCallback(cb, message: msg)
        } else if let msg = update.message, let text = msg.text {
            guard isFromOwner(chatId: msg.chat.id, fromId: msg.from?.id, config: t) else {
                log.info("ignored a message from another chat")
                return
            }
            await handleText(text, message: msg)
        }
    }

    private func handleCallback(_ cb: TGCallback, message: TGMessage) async {
        guard let telegram, let t = config.telegram, let data = cb.data else { return }
        let parts = data.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "done":
            let id = parts[1], path = todoPath, today = TheListCore.today(now())
            let title = (try? readTodoFile(at: path)).flatMap { deriveViews($0).items.first { $0.id == id }?.title }
            let ticked = (try? await Task.detached { try completeTask(todoPath: path, id: id, today: today) }.value) ?? false
            for (key, record) in state.tags where record.taskId == id && record.resolved == nil {
                state.tags[key]?.resolved = "done"
            }
            state.reminders[id] = nil
            save()
            try? await telegram.answer(callback: cb.id, text: ticked ? "Ticked in The List" : "Already done")
            try? await telegram.edit(chat: t.chatId, message: message.message_id, html: "✓ <s>\(telegramEscape(title ?? "Done"))</s>")
        case "ok", "no":
            guard let pending = state.pending.removeValue(forKey: parts[1]) else {
                try? await telegram.answer(callback: cb.id, text: "That one has expired")
                return
            }
            save()
            let confirmed = parts[0] == "ok"
            try? await telegram.answer(callback: cb.id, text: confirmed ? "On it" : "Cancelled")
            try? await telegram.edit(chat: t.chatId, message: message.message_id,
                                     html: (confirmed ? "✅ Confirmed: " : "✗ Cancelled: ") + telegramEscape(pending.action))
            if confirmed {
                enqueue(ChatJob(prompt: "Confirmed: \(pending.action)", resume: pending.sessionId, taskId: nil,
                                replyTo: message.message_id, allowWrites: true, late: false))
            }
        default:
            break
        }
    }

    private func handleText(_ text: String, message: TGMessage) async {
        guard let telegram, let t = config.telegram else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "/start" || trimmed == "/help" {
            _ = try? await telegram.send(chat: t.chatId, html: nil, text: """
            I send your Plane tags at \(t.times.joined(separator: " and ")) on weekdays.
            Tap Done on a task when it's handled. Reply to a task, or just write, to ask about it (answered by \(t.model) on your Mac).
            /list sends the digest now. /new starts a fresh conversation.
            """, buttons: [], silent: false, replyTo: nil)
            return
        }
        if trimmed == "/list" {
            await sendDigest(manual: true)
            return
        }
        let late = now().timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(message.date))) > 3600
        let route = routeMessage(text: trimmed, replyTo: message.reply_to_message?.message_id, threads: state.threads,
                                 lastChat: state.lastChat, now: now())
        switch route {
        case let .resume(session), let .continueRecent(session):
            enqueue(ChatJob(prompt: trimmed, resume: session, taskId: nil, replyTo: message.message_id, allowWrites: false, late: late))
        case let .aboutTask(id):
            let item = (try? readTodoFile(at: todoPath)).flatMap { deriveViews($0).items.first { $0.id == id } }
            enqueue(ChatJob(prompt: item.map { taskPrompt($0, question: trimmed) } ?? trimmed, resume: nil, taskId: id,
                            replyTo: message.message_id, allowWrites: false, late: late))
        case .new:
            let rest = trimmed.hasPrefix("/new") ? String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces) : trimmed
            state.lastChat = nil
            save()
            if rest.isEmpty {
                _ = try? await telegram.send(chat: t.chatId, html: nil, text: "Fresh start. Ask away.", buttons: [], silent: true, replyTo: message.message_id)
            } else {
                enqueue(ChatJob(prompt: rest, resume: nil, taskId: nil, replyTo: message.message_id, allowWrites: false, late: late))
            }
        }
    }

    // MARK: - Chat

    private func enqueue(_ job: ChatJob) {
        queue.append(job)
        answering = queue.count + (chatBusy ? 1 : 0)
        guard !chatBusy else { return }
        Task { await self.drain() }
    }

    private func drain() async {
        guard !chatBusy else { return }
        chatBusy = true
        defer {
            chatBusy = false
            answering = queue.count
        }
        while !queue.isEmpty {
            let job = queue.removeFirst()
            answering = queue.count + 1
            await run(job)
        }
    }

    private func run(_ job: ChatJob) async {
        guard let chat, let telegram, let t = config.telegram else { return }
        let typing = Task {
            while !Task.isCancelled {
                await telegram.typing(chat: t.chatId)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        defer { typing.cancel() }
        do {
            let reply = try await chat.ask(job.prompt, resume: job.resume, allowWrites: job.allowWrites)
            typing.cancel()
            let (answer, proposal) = extractProposal(reply.text)
            let text = (job.late ? "(answered late, the Mac was off)\n\n" : "") + (answer.isEmpty ? "(no answer)" : answer)
            var first = true
            for chunk in Self.chunks(text) {
                let id = try await telegram.send(chat: t.chatId, html: nil, text: chunk, buttons: [], silent: false,
                                                 replyTo: first ? job.replyTo : nil)
                state.threads[String(id)] = ThreadRecord(sessionId: reply.sessionId, taskId: job.taskId, at: now())
                first = false
            }
            state.lastChat = ThreadRecord(sessionId: reply.sessionId, taskId: job.taskId, at: now())
            if let proposal, !job.allowWrites {
                let pid = String(UUID().uuidString.prefix(8))
                state.pending[pid] = PendingAction(sessionId: reply.sessionId, action: proposal, at: now())
                let id = try await telegram.send(chat: t.chatId, html: "<b>Do this?</b> \(telegramEscape(proposal))", text: nil,
                                                 buttons: [[TGButton(text: "Confirm", data: "ok:\(pid)"), TGButton(text: "Cancel", data: "no:\(pid)")]],
                                                 silent: false, replyTo: nil)
                state.threads[String(id)] = ThreadRecord(sessionId: reply.sessionId, taskId: job.taskId, at: now())
            }
            save()
        } catch {
            log.error("chat failed: \(String(describing: error), privacy: .public)")
            _ = try? await telegram.send(chat: t.chatId, html: nil, text: "Couldn't answer: \(error)", buttons: [], silent: false, replyTo: job.replyTo)
        }
    }

    /// Telegram caps a message at 4096 characters.
    static func chunks(_ text: String, size: Int = 3900) -> [String] {
        guard text.count > size else { return [text] }
        var out: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            var piece = rest.prefix(size)
            if piece.count == size, let cut = piece.lastIndex(of: "\n"), cut > piece.startIndex {
                piece = rest[rest.startIndex..<cut]
            }
            out.append(String(piece))
            rest = rest[piece.endIndex...].drop { $0 == "\n" }
        }
        return out
    }
}
