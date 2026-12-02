import Foundation
import TheListCore

/// `TheList --selftest` drives the real ListStore the way the popover's controls do, against a
/// scratch TODO.md, and checks both the file and what the popover would show. Exit code 1 on failure.
enum SelfTest {
    @MainActor
    static func run() async -> Int32 {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("the-list-selftest-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("TODO.md").path
        try! Data("""
        # Todo

        ## P1 — This week
        - [ ] Review the PR {id:t_pr}

        ## P2 — Soon
        - [ ] Ask Priya for logos {id:t_logo}

        ## Done

        """.utf8).write(to: URL(fileURLWithPath: path))

        try! Data(#"{"proactive":true,"groups":[{"id":"work","name":"Work","projects":["atlas"]}]}"#.utf8)
            .write(to: dir.appendingPathComponent("settings.json"))
        let suite = "the-list-selftest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ListStore(todoPath: path, defaults: defaults)
        store.start()
        var failures = 0

        func item(_ title: String) -> ItemView? {
            (store.snapshot.groups.flatMap(\.items) + store.snapshot.done).first { $0.title == title }
        }
        func group(of title: String) -> Priority? {
            store.snapshot.groups.first { $0.items.contains { $0.title == title } }?.priority
        }
        func file() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
        func expect(_ name: String, within seconds: Double = 2, _ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition() {
                if Date() > deadline {
                    failures += 1
                    print("  FAIL \(name)\n       file now:\n\(file())")
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            print("  PASS \(name)")
        }

        print("App self-test:")
        await expect("loads the list") { store.snapshot.groups[1].count == 1 && store.snapshot.groups[2].count == 1 }

        store.toggle(item("Review the PR")!)
        await expect("tick: shows under Done, file has done:<today>") {
            item("Review the PR")?.done == true && file().contains("- [x] Review the PR {id:t_pr done:\(store.today)}")
        }

        store.toggle(item("Review the PR")!)
        await expect("untick: back under This week, where it was ticked from") {
            group(of: "Review the PR") == .p1 && file().contains("## P1 — This week\n- [ ] Review the PR {id:t_pr}")
        }

        store.move(item("Ask Priya for logos")!, to: .p3)
        await expect("move: shows under Someday, file has a P3 heading") {
            group(of: "Ask Priya for logos") == .p3 && file().contains("## P3 — Someday\n- [ ] Ask Priya for logos")
        }

        var added: String??
        store.add("Quick one") { added = $0 }
        await expect("quick-add: shows under Soon with src:manual, and hands back its id") {
            guard case let .some(.some(id)) = added else { return false }
            return item("Quick one")?.id == id && group(of: "Quick one") == .p2
                && file().contains("Quick one {id:\(id) ") && file().contains("src:manual}")
        }

        var blank: String??
        store.add("   ") { blank = $0 }
        await expect("quick-add: a blank title reports nothing added") { blank == .some(nil) }

        // E5.6: the details form after a quick-add.
        var saved: Bool?
        store.add("Detail me") { _ in }
        await expect("quick-add for the details form") { item("Detail me") != nil }
        let later = shiftDay(store.today, by: 30)!
        store.update(item("Detail me")!, UpdateFields(priority: .p1, due: .set(later), project: .set("atlas"),
                                                      link: .set("https://example.com"), note: .set("bring the deck"))) { saved = $0 }
        await expect("details form: fields saved, moved to This week, Work via its project") {
            let line = file().split(separator: "\n").first { $0.contains("Detail me") } ?? ""
            return saved == true && group(of: "Detail me") == .p1
                && store.snapshot.group(of: item("Detail me")!)?.id == "work"
                && line.contains("due:\(later)") && line.contains("project:atlas")
                && line.contains("link:https://example.com") && line.contains("note:\"bring the deck\"")
        }

        saved = nil
        store.update(item("Detail me")!, UpdateFields(title: "Detailed", due: .remove)) { saved = $0 }
        await expect("details form: renamed, due date cleared, the rest kept") {
            let line = file().split(separator: "\n").first { $0.contains("Detailed") } ?? ""
            return saved == true && item("Detail me") == nil && !line.contains("due:") && line.contains("project:atlas")
        }

        saved = nil
        let stale = item("Detailed")!
        // Let the watcher settle after the app's own write first: an outside edit within ~100 ms
        // of one can be missed until the next change (a known watcher gap, not what's tested here).
        try? await Task.sleep(for: .milliseconds(300))
        let kept = file().split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.contains("Detailed") }
        try! Data(kept.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: path))
        await expect("an outside delete shows up") { item("Detailed") == nil }
        let before = file()
        store.update(stale, UpdateFields(due: .set("2026-10-09"))) { saved = $0 }
        await expect("details form: a task that changed underneath reports not saved and is left alone") {
            saved == false && file() == before
        }

        // An outside edit (a hand-typed line with no id), then tick it from the app.
        try! Data((file() + "- [ ] Typed in VS Code\n").utf8).write(to: URL(fileURLWithPath: path))
        await expect("an outside edit shows up") { item("Typed in VS Code") != nil }
        store.toggle(item("Typed in VS Code")!)
        await expect("tick a hand-typed item: it gets an id and is done") {
            item("Typed in VS Code")?.done == true && file().range(of: #"- \[x\] Typed in VS Code \{id:t_[0-9a-f]{4} done:"#, options: .regularExpression) != nil
        }

        // E8.2–E8.3: groups.
        store.setGroup(item("Quick one")!, "work")
        await expect("move to group: the line gets group:work") {
            store.snapshot.group(of: item("Quick one")!)?.id == "work" && file().contains("Quick one {id:") && file().contains("group:work src:manual}")
        }

        store.filter = .group("work")
        await expect("filter: only Work shows; the badge still counts everything") {
            store.snapshot.groups.flatMap(\.items).map(\.title) == ["Quick one"] && store.snapshot.badge.count == 1
        }

        var groupAdded: Bool?
        store.addGroup("Health") { groupAdded = $0 }
        await expect("new group: saved to settings.json and showing") {
            groupAdded == true && store.snapshot.filter == .group("health") && store.snapshot.isEmpty
                && ((try? String(contentsOf: dir.appendingPathComponent("settings.json"), encoding: .utf8)) ?? "").contains("\"Health\"")
        }

        store.add("Gym") { _ in }
        await expect("quick-add while a group shows: filed in that group") {
            item("Gym") != nil && file().contains("group:health src:manual}")
        }

        try! Data(#"{"proactive":true,"groups":[]}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        await expect("groups removed by hand: back to All") {
            store.snapshot.filter == .all && store.snapshot.taskGroups.isEmpty && item("Review the PR") != nil
        }

        // E9, E11: Saiyan mode, against a fake so nothing touches power settings or asks for a password.
        let power = FakePower()
        let agent = AgentMode(power: power)
        agent.setOn(true)
        await expect("Saiyan mode on: screen assertion held, lid awake, one password prompt that installs the rule") {
            !agent.busy && agent.isOn && agent.lidAwake && power.holding && power.lid && power.prompts == 1 && power.rule
        }
        agent.setOn(false)
        await expect("Saiyan mode off: assertion released, lid sleeps again, no password prompt") {
            !agent.busy && !agent.isOn && !power.holding && !power.lid && power.prompts == 1
        }
        agent.setOn(true)
        await expect("on again: asks for the password") { !agent.busy && agent.lidAwake && power.prompts == 2 }
        power.rule = false
        agent.setOn(false)
        await expect("off without the rule: falls back to the password prompt") {
            !agent.busy && !agent.isOn && !power.lid && power.prompts == 3
        }
        power.refuseLid = true
        agent.setOn(true)
        await expect("password cancelled: still on for the screen, says the lid will sleep") {
            !agent.busy && agent.isOn && !agent.lidAwake && agent.message != nil
        }
        agent.shutdown()
        await expect("quit: assertion released") { !agent.isOn && !power.holding }

        // E12.2: When agents finish, with a short grace so it runs in under a second.
        power.refuseLid = false
        power.rule = true
        func session(_ state: AgentWait.State) -> AgentWait {
            AgentWait(agent: "claude", session: "s", state: state, reason: "", cwd: "/x/proj", since: Date(), path: "")
        }
        let after = AfterAgents(agent: agent, power: power, grace: 0.3)
        agent.setOn(true)
        await expect("Saiyan on again for E12.2") { !agent.busy && agent.lidAwake }
        after.arm(.sleep)
        after.update([session(.finished)])
        try? await Task.sleep(for: .seconds(0.6))
        await expect("armed with nothing working: doesn't fire") {
            after.action == .sleep && after.remaining == nil && agent.isOn && power.sleeps == 0
        }
        after.update([session(.working)])
        await expect("working: lists it, no countdown") { after.busy.count == 1 && after.remaining == nil }
        after.update([session(.finished)])
        await expect("all done: counts down") { after.remaining != nil }
        after.update([session(.working)])
        await expect("work again: the countdown stops") { after.remaining == nil && after.action == .sleep }
        var prompts = power.prompts
        after.update([session(.waiting)])
        await expect("done for the grace: Saiyan off without a password, then sleep, then disarmed") {
            power.sleeps == 1 && !agent.isOn && !agent.lidAwake && after.action == nil && power.prompts == prompts
        }
        agent.setOn(true)
        await expect("Saiyan on for shut down") { !agent.busy && agent.lidAwake }
        after.arm(.shutDown)
        after.update([session(.working)])
        after.update([])
        await expect("a session that ended counts as done: shuts down") { power.shutdowns == 1 && !agent.isOn }
        agent.setOn(true)
        await expect("Saiyan on for turn-off-only") { !agent.busy && agent.lidAwake }
        power.rule = false
        prompts = power.prompts
        after.arm(.saiyanOff)
        after.update([session(.working)])
        after.update([session(.finished)])
        await expect("Turn off Saiyan without the sudoers rule: no prompt, screen part off, no sleep") {
            !agent.busy && !power.holding && power.prompts == prompts && power.sleeps == 1 && power.shutdowns == 1
                && after.action == nil
        }
        agent.shutdown()
        let off = MenuBarIcon.image(for: Badge(count: 2, alert: false))
        let on = MenuBarIcon.image(for: Badge(count: 2, alert: false), agentMode: true)
        let due = MenuBarIcon.image(for: Badge(count: 2, alert: true))
        await expect("menu bar icon: Super Saiyan hair is narrower, says Saiyan mode") {
            on.size.width < off.size.width && (on.accessibilityDescription ?? "").contains("Saiyan mode on")
        }
        await expect("menu bar icon: due today adds the dot and drops the template") {
            due.size.width > off.size.width && off.isTemplate && !due.isTemplate
                && (due.accessibilityDescription ?? "").contains("due today")
        }
        let waiting = MenuBarIcon.image(for: Badge(count: 2, alert: false), waiting: true)
        let both = MenuBarIcon.image(for: Badge(count: 2, alert: true), waiting: true)
        await expect("menu bar icon: waiting adds the yellow dot; both dots fit side by side") {
            !waiting.isTemplate && waiting.size.width == due.size.width && both.size.width > due.size.width
                && (waiting.accessibilityDescription ?? "").contains("waiting on you")
        }

        try? FileManager.default.removeItem(at: dir)
        failures += await telegram()
        failures += await teamsReview()
        print(failures == 0 ? "all passed" : "\(failures) failed")
        return failures == 0 ? 0 : 1
    }
}

/// Stands in for `SystemPower` in the self-test.
private final class FakePower: PowerControl, @unchecked Sendable {
    private let lock = NSLock()
    private var _lid = false
    private var _prompts = 0
    private var _rule = false
    var holding = false
    var refuseLid = false
    var lid: Bool { lock.withLock { _lid } }
    /// Password prompts shown.
    var prompts: Int { lock.withLock { _prompts } }
    /// The sudoers rule for a quiet off is installed.
    var rule: Bool {
        get { lock.withLock { _rule } }
        set { lock.withLock { _rule = newValue } }
    }

    @MainActor func holdAwake() -> Bool { holding = true; return true }
    @MainActor func releaseAwake() { holding = false }
    func lidAwake() -> Bool { lid }
    func setLidAwake(_ on: Bool) throws {
        lock.withLock { _prompts += 1 }
        if lock.withLock({ refuseLid }) { throw PowerError(description: "User canceled. (-128)") }
        lock.withLock { _lid = on; _rule = true }
    }
    func releaseLidQuietly() -> Bool {
        lock.withLock {
            guard _rule else { return false }
            _lid = false
            return true
        }
    }
    private var _sleeps = 0
    private var _shutdowns = 0
    var sleeps: Int { lock.withLock { _sleeps } }
    var shutdowns: Int { lock.withLock { _shutdowns } }
    func sleepNow() throws {
        try lock.withLock {
            if _lid { throw PowerError(description: "sleep is disabled") }
            _sleeps += 1
        }
    }
    func shutDown() throws { lock.withLock { _shutdowns += 1 } }
}

// MARK: - E13: Telegram, against fakes for Plane, the Bot API and Claude Code

extension SelfTest {
    static let me = "00000000-0000-4000-8000-000000000001"
    static let kai = "00000000-0000-4000-8000-000000000002"

    @MainActor
    static func telegram() async -> Int {
        var failures = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("the-list-tg-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("TODO.md").path
        try! Data("# Todo\n\n## P0 — Now\n\n## P1 — This week\n\n## Done\n".utf8).write(to: URL(fileURLWithPath: path))
        try! Data("""
        {"groups":[{"id":"work","name":"Work","projects":["harbor"]}],
         "plane":{"userId":"\(me)","baseUrl":"https://plane.example.com","workspace":"work","projects":{"WEB":"harbor"},"group":"work"},
         "telegram":{"chatId":42,"userId":42,"tokenPath":"/dev/null"}}
        """.utf8).write(to: dir.appendingPathComponent("settings.json"))
        var state = CompanionState()
        state.setupAt = planeTimestamp(Date().addingTimeInterval(-3600))
        try! writeCompanionState(state, path: companionStatePath(forTodoPath: path))

        let plane = FakePlane(), tg = FakeTelegram(), chat = FakeChat()
        let companion = TelegramCompanion(todoPath: path, injected: (plane, tg, chat))
        companion.loadConfig()
        func file() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
        func expect(_ name: String, within seconds: Double = 3, _ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition() {
                if Date() > deadline {
                    failures += 1
                    print("  FAIL \(name)\n       file now:\n\(file())\n       sent: \(tg.sent.map(\.text))")
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            print("  PASS \(name)")
        }
        func mention(_ id: String) -> String { "<mention-component entity_identifier=\"\(id)\" entity_name=\"user_mention\"></mention-component>" }
        func stamp(_ ago: TimeInterval = 0) -> String { planeTimestamp(Date().addingTimeInterval(-ago)) }
        func update(_ json: String) -> TGUpdate { try! JSONDecoder().decode(TGUpdate.self, from: Data(json.utf8)) }

        print("Telegram self-test:")
        await expect("set up from settings") { companion.configured && companion.enabled }

        plane.comments["i1"] = [PlaneComment(id: "c1", comment_html: "<p>\(mention(me)) can you review?</p>", actor: kai, created_at: stamp(600))]
        _ = try? await companion.scan()
        await expect("a mention by Kai becomes a P1 task with src:plane and its plane key") {
            file().contains("## P1 — This week\n- [ ] Reply to Kai Lim on WEB-260: DOC-QA phase 1 {id:")
                && file().contains("src:plane link:https://plane.example.com/work/browse/WEB-260/ note:\"Kai Lim: can you review?\" plane:c-c1}")
        }
        _ = try? await companion.scan()
        await expect("a second scan files nothing twice") { file().components(separatedBy: "plane:c-c1").count == 2 }

        await companion.sendDigest(manual: true)
        await expect("the digest: a header, then the task with a Done button") {
            tg.sent.count == 2 && tg.sent[0].text.contains("1 Plane tag open") && tg.sent[1].buttons.first?.first?.data.hasPrefix("done:") == true
        }
        let rowId = tg.sent.last?.id ?? 0
        let taskId = String(tg.sent.last?.buttons.first?.first?.data.dropFirst(5) ?? "")

        await companion.handle(update(#"{"update_id":1,"message":{"message_id":900,"date":\#(Int(Date().timeIntervalSince1970)),"chat":{"id":43},"from":{"id":43},"text":"hi"}}"#))
        await expect("a message from another chat is ignored") { chat.calls.isEmpty && tg.sent.count == 2 }

        chat.replies = ["It's Kai asking you to review DOC-QA.\n\nDraft: \"On it, reviewing tomorrow.\"\nPROPOSE: Post that comment on WEB-260."]
        await companion.handle(update(#"{"update_id":2,"message":{"message_id":901,"date":\#(Int(Date().timeIntervalSince1970)),"chat":{"id":42},"from":{"id":42},"text":"what is this?","reply_to_message":{"message_id":\#(rowId),"date":0,"chat":{"id":42}}}}"#))
        await expect("a reply to a digest row asks Claude about that task, read-only, and offers Confirm") {
            guard let call = chat.calls.first else { return false }
            return call.prompt.contains("Reply to Kai Lim on WEB-260") && call.prompt.hasSuffix("what is this?") && call.resume == nil && !call.allowWrites
                && tg.sent.contains { $0.text.hasPrefix("It's Kai asking") && !$0.text.contains("PROPOSE") && $0.replyTo == 901 }
                && tg.sent.last?.buttons.first?.map(\.text) == ["Confirm", "Cancel"]
        }

        let confirm = tg.sent.last?.buttons.first?.first?.data ?? ""
        let confirmMsg = tg.sent.last?.id ?? 0
        chat.replies = ["Posted on WEB-260."]
        await companion.handle(update(#"{"update_id":3,"callback_query":{"id":"cb1","from":{"id":42},"data":"\#(confirm)","message":{"message_id":\#(confirmMsg),"date":0,"chat":{"id":42}}}}"#))
        await expect("Confirm reruns the same session with writes allowed") {
            chat.calls.count == 2 && chat.calls[1].allowWrites && chat.calls[1].resume == "session-1"
                && chat.calls[1].prompt == "Confirmed: Post that comment on WEB-260." && tg.edits.contains { $0.contains("Confirmed") }
        }

        chat.replies = ["It's due Friday."]
        await companion.handle(update(#"{"update_id":4,"message":{"message_id":902,"date":\#(Int(Date().timeIntervalSince1970)),"chat":{"id":42},"from":{"id":42},"text":"when is it due?"}}"#))
        await expect("a follow-up that isn't a reply continues the recent session") {
            chat.calls.count == 3 && chat.calls[2].resume == "session-2" && !chat.calls[2].allowWrites
        }

        await companion.handle(update(#"{"update_id":5,"callback_query":{"id":"cb2","from":{"id":42},"data":"done:\#(taskId)","message":{"message_id":\#(rowId),"date":0,"chat":{"id":42}}}}"#))
        await expect("Done ticks the task in The List and strikes the row") {
            file().contains("- [x] Reply to Kai Lim on WEB-260") && tg.edits.contains { $0.hasPrefix("✓ <s>Reply to Kai Lim") }
                && companion.state.tags["c-c1"]?.resolved == "done"
        }

        plane.comments["i1"]?.append(PlaneComment(id: "c2", comment_html: "<p>\(mention(me)) and this?</p>", actor: kai, created_at: stamp(300)))
        _ = try? await companion.scan()
        await expect("a new mention is filed") { companion.state.tags["c-c2"]?.resolved == nil && file().contains("plane:c-c2") }
        plane.comments["i1"]?.append(PlaneComment(id: "c3", comment_html: "<p>Done, see the doc.</p>", actor: me, created_at: stamp(60)))
        _ = try? await companion.scan()
        await expect("my reply on the issue resolves it and ticks the task") {
            companion.state.tags["c-c2"]?.resolved == "replied" && !file().contains("- [ ] Reply to Kai Lim")
        }

        // Send digest pressed twice: one digest, busy while it runs, a status when it's done.
        plane.comments["i1"]?.append(PlaneComment(id: "c4", comment_html: "<p>\(mention(me)) one more</p>", actor: kai, created_at: stamp(30)))
        let headersBefore = tg.sent.filter { $0.text.contains("digest</b>") }.count
        plane.slow = true
        let first = Task { await companion.sendDigestNow() }
        let second = Task { await companion.sendDigestNow() }
        await expect("Send digest shows busy while it runs") { companion.digestBusy }
        _ = await (first.value, second.value)
        await expect("pressing Send digest twice sends one digest, then says so") {
            !companion.digestBusy && tg.sent.filter { $0.text.contains("digest</b>") }.count == headersBefore + 1
                && (companion.status ?? "").hasPrefix("Digest sent")
        }
        return failures
    }
}

private final class FakePlane: PlaneSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _comments: [String: [PlaneComment]] = [:]
    var comments: [String: [PlaneComment]] {
        get { lock.withLock { _comments } }
        set { lock.withLock { _comments = newValue } }
    }

    func me() async throws -> String { SelfTest.me }
    private var _delay = false
    /// Makes a check take a moment, so the busy state can be seen.
    var slow: Bool {
        get { lock.withLock { _delay } }
        set { lock.withLock { _delay = newValue } }
    }

    func projects() async throws -> [PlaneProject] {
        if slow { try await Task.sleep(for: .milliseconds(400)) }
        return [PlaneProject(id: "p1", identifier: "WEB", name: "Product Harbor"), PlaneProject(id: "p2", identifier: "OLD", name: "[ARCHIVED] Old")]
    }
    func members() async throws -> [PlaneMember] {
        [try! JSONDecoder().decode(PlaneMember.self, from: Data(#"{"id":"\#(SelfTest.kai)","first_name":"Kai","last_name":"Lim"}"#.utf8))]
    }
    func issues(project: String, since: String) async throws -> [PlaneIssue] {
        if project == "p2" { throw HTTPError(status: 500, what: "an archived project should be skipped") }
        return [PlaneIssue(id: "i1", name: "DOC-QA phase 1", sequence_id: 260, project: "p1", state: "s-started",
                           created_at: "2026-11-01T00:00:00.000000Z", created_by: SelfTest.kai,
                           updated_at: planeTimestamp(Date()), updated_by: SelfTest.kai)]
    }
    func comments(project: String, issue: String) async throws -> [PlaneComment] { comments[issue] ?? [] }
    func activities(project: String, issue: String) async throws -> [PlaneActivity] { [] }
    func states(project: String) async throws -> [PlaneState] {
        [try! JSONDecoder().decode(PlaneState.self, from: Data(#"{"id":"s-started","group":"started"}"#.utf8))]
    }
}

private final class FakeTelegram: TelegramClient, @unchecked Sendable {
    struct Sent { let id: Int64; let text: String; let buttons: [[TGButton]]; let replyTo: Int64? }
    private let lock = NSLock()
    private var _sent: [Sent] = []
    private var _edits: [String] = []
    var sent: [Sent] { lock.withLock { _sent } }
    var edits: [String] { lock.withLock { _edits } }

    func getUpdates(offset: Int64, timeout: Int) async throws -> [TGUpdate] { [] }
    func send(chat: Int64, html: String?, text: String?, buttons: [[TGButton]], silent: Bool, replyTo: Int64?) async throws -> Int64 {
        lock.withLock {
            let id = Int64(1000 + _sent.count)
            _sent.append(Sent(id: id, text: html ?? text ?? "", buttons: buttons, replyTo: replyTo))
            return id
        }
    }
    func edit(chat: Int64, message: Int64, html: String) async throws { lock.withLock { _edits.append(html) } }
    func answer(callback: String, text: String?) async throws {}
    func typing(chat: Int64) async {}
}

private final class FakeChat: ChatEngine, @unchecked Sendable {
    struct Call { let prompt: String; let resume: String?; let allowWrites: Bool }
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _replies: [String] = []
    var calls: [Call] { lock.withLock { _calls } }
    var replies: [String] {
        get { lock.withLock { _replies } }
        set { lock.withLock { _replies = newValue } }
    }

    func ask(_ prompt: String, resume: String?, allowWrites: Bool) async throws -> ChatReply {
        lock.withLock {
            _calls.append(Call(prompt: prompt, resume: resume, allowWrites: allowWrites))
            let text = _replies.isEmpty ? "ok" : _replies.removeFirst()
            return ChatReply(text: text, sessionId: "session-\(_calls.count)")
        }
    }
}

// MARK: - E16: Teams review, against a fake Claude

extension SelfTest {
    @MainActor
    static func teamsReview() async -> Int {
        var failures = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("the-list-teams-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("TODO.md").path
        try! Data("# Todo\n\n## P1 — This week\n- [ ] Review Kai's repo {id:t_kai}\n\n## Done\n".utf8).write(to: URL(fileURLWithPath: path))
        let suite = "the-list-teams-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func file() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
        func expect(_ name: String, _ condition: Bool) {
            if condition { print("  PASS \(name)") } else { failures += 1; print("  FAIL \(name)\n       file now:\n\(file())") }
        }
        func item(_ n: Int, _ title: String) -> TeamsItem {
            TeamsItem(key: "chat:19:harbor@thread.v2/\(n)", title: title, why: "asked you", priority: "P1", group: "work",
                      source: TeamsSource(kind: .chat, name: "Harbor Devs", from: "Mia Lopez", at: "2026-12-01T10:14:00+08:00", quote: "q"))
        }

        print("Teams review:")
        let engine = FakeTeamsEngine()
        let reviewer = TeamsReviewer(todoPath: path, defaults: defaults, engine: engine)
        expect("defaults to 1 week, and the first run will use Opus", reviewer.days == 7 && reviewer.nextModel() == teamsFirstModel)

        engine.outputs = [TeamsReviewOutput(items: [item(1, "Reply to Mia on the date"), item(2, "Review Kai's repo"), item(3, "Sign off the template")],
                                            context: "# Me in Teams\n## People\nMia: Harbor dev")]
        await reviewer.run()
        expect("first run: Opus, the context file written, open-task duplicate dropped, 2 pending",
               engine.calls.last?.model == teamsFirstModel && reviewer.hasContext && reviewer.pending.map(\.title) == ["Reply to Mia on the date", "Sign off the template"]
               && (readTeamsContext(path: reviewer.contextPath) ?? "").contains("Mia: Harbor dev") && reviewer.lastRun?.new == 2)
        expect("the popover line counts what's waiting", reviewer.idleLine.hasSuffix("2 to pick"))

        engine.outputs = [TeamsReviewOutput(items: [item(1, "Reply to Mia on the date"), item(4, "Answer Alex's question")], context: nil)]
        reviewer.days = 3
        await reviewer.run()
        let prompt = engine.calls.last?.prompt ?? ""
        expect("second run: Sonnet, told the context and what's surfaced, and a repeat is dropped",
               engine.calls.last?.model == teamsModel && prompt.contains("Mia: Harbor dev") && prompt.contains("chat:19:harbor@thread.v2/1")
               && reviewer.pending.map(\.title) == ["Reply to Mia on the date", "Sign off the template", "Answer Alex's question"]
               && defaults.integer(forKey: "teamsReviewDays") == 3)

        var picked = reviewer.pending[0]
        picked.title = "Reply to Mia: go-live is the 9th"
        picked.priority = "P0"
        let ok = await reviewer.decide(add: [picked], skip: reviewer.pending.dropFirst().map(\.key))
        expect("decide: the picked one is filed as edited, the rest skipped, nothing pending",
               ok && file().contains("## P0 — Now\n- [ ] Reply to Mia: go-live is the 9th {id:") && file().contains("src:teams")
               && file().contains("teams:chat:19:harbor@thread.v2/1}") && reviewer.pending.isEmpty)

        engine.outputs = [TeamsReviewOutput(items: [item(1, "Reply to Mia on the date"), item(3, "Sign off the template"), item(5, "New thing")], context: nil)]
        await reviewer.run()
        expect("added and skipped items never come back", reviewer.pending.map(\.title) == ["New thing"]
               && (engine.calls.last?.prompt ?? "").contains("- skipped: Sign off the template"))

        engine.fail = "Microsoft 365 connector needs to sign in again"
        await reviewer.run()
        expect("a failed run says why and keeps what's pending", (reviewer.error ?? "").contains("sign in again") && reviewer.pending.count == 1
               && reviewer.idleLine.contains("sign in again"))
        engine.fail = nil

        engine.outputs = [TeamsReviewOutput(items: [], context: "# Fresh")]
        await reviewer.run(rebuild: true)
        expect("Rebuild context uses Opus and rewrites the file, keeping a .bak",
               engine.calls.last?.model == teamsFirstModel && readTeamsContext(path: reviewer.contextPath) == "# Fresh\n"
               && FileManager.default.fileExists(atPath: reviewer.contextPath + ".bak"))

        // The real CLI arguments: read-only tools, the guard, and the schema.
        let cli = TeamsReviewCLI(claudePath: "/x/claude", cwd: "/tmp", guardScript: "/repo/hooks/teams-guard.sh")
        let args = cli.arguments(model: teamsModel)
        expect("CLI runs headless with the schema, the guard, and only the Microsoft 365 and The List reads",
               args.starts(with: ["-p", "--model", teamsModel]) && args.contains("--json-schema") && args.contains(where: { $0.contains("teams-guard.sh") })
               && args.suffix(3) == ["mcp__claude_ai_Microsoft_365", "mcp__the-list__list_todos", "mcp__the-list__get_settings"]
               && args.contains("Bash") && !args.contains("mcp__the-list__add_todo"))
        let parsed = try? TeamsReviewCLI.parse(Data(#"{"is_error":false,"result":"","structured_output":{"items":[],"context":null}}"#.utf8), stderr: "", status: 0)
        expect("CLI output: structured_output is read", parsed?.items.isEmpty == true)
        return failures
    }
}

private final class FakeTeamsEngine: TeamsReviewEngine, @unchecked Sendable {
    struct Call { let prompt: String; let model: String }
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _outputs: [TeamsReviewOutput] = []
    private var _fail: String?
    var calls: [Call] { lock.withLock { _calls } }
    var outputs: [TeamsReviewOutput] {
        get { lock.withLock { _outputs } }
        set { lock.withLock { _outputs = newValue } }
    }
    var fail: String? {
        get { lock.withLock { _fail } }
        set { lock.withLock { _fail = newValue } }
    }

    func review(prompt: String, model: String, timeout: TimeInterval, handle: ClaudeRunHandle) async throws -> TeamsReviewOutput {
        try lock.withLock {
            _calls.append(Call(prompt: prompt, model: model))
            if let _fail { throw ChatError(description: _fail) }
            return _outputs.isEmpty ? TeamsReviewOutput(items: []) : _outputs.removeFirst()
        }
    }
}
