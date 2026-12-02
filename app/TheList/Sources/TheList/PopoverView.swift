import SwiftUI
import TheListCore

/// What the popover's controls do. The defaults do nothing, for `--render`.
struct PopoverActions {
    var toggle: @MainActor (ItemView) -> Void = { _ in }
    var open: @MainActor (ItemView) -> Void = { _ in }
    var move: @MainActor (ItemView, Priority) -> Void = { _, _ in }
    /// E5.4: hands back the new task's id, or nil if nothing was added.
    var add: @MainActor (String, @escaping @MainActor (String?) -> Void) -> Void = { _, done in done(nil) }
    /// E5.6: the details form's save. `done(true)` once it's in the file.
    var update: @MainActor (ItemView, UpdateFields, @escaping @MainActor (Bool) -> Void) -> Void = { _, _, done in done(false) }
    /// E8.2–E8.3: show a group, put a task in one (nil takes its `group` key off), make a new one.
    var selectFilter: @MainActor (GroupFilter) -> Void = { _ in }
    var setGroup: @MainActor (ItemView, String?) -> Void = { _, _ in }
    var addGroup: @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Void = { _, done in done(false) }
    /// E8.4
    var exportReminders: @MainActor () -> Void = {}
    var exporting = false
    /// E9, E11: Saiyan mode keeps the Mac awake for Claude Code and Codex. `agentLid` is the
    /// lid-closed part.
    var agentOn = false
    var agentLid = false
    var agentBusy = false
    var setAgent: @MainActor (Bool) -> Void = { _ in }
    /// E12.2: what to do once every agent is done (nil keeps the Mac awake), the working sessions
    /// it waits on, and the seconds left once they've all stopped.
    var afterAction: AfterAgents.Action?
    var afterBusy: [AgentWait] = []
    var afterRemaining: Int?
    var setAfter: @MainActor (AfterAgents.Action?) -> Void = { _ in }
    /// E10.1: Claude Code and Codex sessions waiting on me.
    var waits: [AgentWait] = []
    var dismissWait: @MainActor (AgentWait) -> Void = { _ in }
    /// E11: the stickmen. `sceneLive` is off for `--render`, which draws one frame.
    var claude: AgentPose = .sitting
    var codex: AgentPose = .sitting
    var sceneLive = true
    /// E7.4: open the app when I log in.
    var loginOn = false
    var setLogin: @MainActor (Bool) -> Void = { _ in }
    /// E13: Plane tags and chat on Telegram. Hidden until `--telegram-setup` has run.
    var telegramConfigured = false
    var telegramOn = false
    var telegramStatus: String?
    var telegramAnswering = 0
    /// A digest is being checked and sent: show a spinner, not the button.
    var telegramBusy = false
    var setTelegram: @MainActor (Bool) -> Void = { _ in }
    var sendDigest: @MainActor () -> Void = {}
    /// E14.3: OpenRig teams. Hidden while `rigsShown` is false (no `rig` installed).
    var rigsShown = false
    var rigs = RigSnapshot()
    /// The OpenRig web UI over Tailscale, nil until `openrig.dashboardURL` is set.
    var rigDashboard: URL?
    var openRigTUI: @MainActor () -> Void = {}
    var refreshRigs: @MainActor () -> Void = {}
    /// E14.6: teams that keep "When agents finish" waiting.
    var afterTeams: [String] = []
    /// E16: Teams review. `teamsStartedAt` is set while a run is under way.
    var teamsStartedAt: Date?
    var teamsModel: String?
    var teamsLine = "First run uses Opus to learn your context"
    var teamsPending = 0
    var teamsDays = 7
    var setTeamsDays: @MainActor (Int) -> Void = { _ in }
    /// Starts a run (true: rebuild the context with Opus) and opens the window.
    var reviewTeams: @MainActor (Bool) -> Void = { _ in }
    var openTeamsReview: @MainActor () -> Void = {}
    var quit: @MainActor () -> Void = {}
    var openURL: @MainActor (URL) -> Void = { _ in }
    var reveal: @MainActor (String) -> Void = { _ in }
    var todoPath = ""
    var message: String?
    var messageIsError = true
}

/// E15: the popover's two screens. The list and its details on one, the agent features on the other.
enum PopoverTab: String, CaseIterable {
    case list, agents
}

/// The popover: a group picker (E8.2), quick-add (E5.4), the four priority groups (E4.3), a
/// collapsible Done section (E5.1), a task's details when one is clicked, and the details form (E5.6).
struct PopoverView: View {
    let snapshot: ListSnapshot
    let today: String
    var actions = PopoverActions()
    /// Off for `--render`: ImageRenderer doesn't draw ScrollView content.
    var scrollable = true
    /// E15: for `--render`, the screen to draw; nil uses the one I last picked.
    var forcedTab: PopoverTab?

    @State var showDone = false
    /// The task whose details are showing, by `key(_:)`; nil shows the list.
    @State var selected: String?
    /// The task in the details form (E5.6), by `key(_:)`. Closing it goes back to whatever showed before.
    @State var editing: String?
    /// The last quick-add, offering "Add details" for a few seconds.
    @State var added: AddedNote?
    @State private var draft = ""
    @State private var adding = false
    /// Naming a new group in the header (E8.3).
    @State private var naming = false
    @State private var groupDraft = ""
    @FocusState private var groupFieldFocused: Bool
    /// E15: each screen's scrolling content height, kept apart so switching doesn't size one
    /// screen to the other's content.
    @State private var listHeight: CGFloat = 0
    @State private var agentsHeight: CGFloat = 0
    /// The whole popover's height, for `WindowFitter`.
    @State private var popoverHeight: CGFloat = 0
    /// E15: the screen I last picked, kept across launches.
    @AppStorage("popoverTab") private var storedTab = PopoverTab.list.rawValue

    private var tab: PopoverTab { forcedTab ?? PopoverTab(rawValue: storedTab) ?? .list }

    /// E15: the tallest a scrolling area gets: 460, or less on a short screen, leaving room for the
    /// menu bar, the screen switcher, the header and quick-add, and the footer.
    private var maxScrollHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(200, min(460, screen - 240))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            tabBar
            Divider()
            switch tab {
            case .list: listScreen
            case .agents: agentsScreen
            }
            Divider()
            footer
        }
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { popoverHeight = $0 }
        .background { if scrollable { WindowFitter(height: popoverHeight) } }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// E15: List | Agents. The Agents label counts what's waiting on me.
    private var tabBar: some View {
        Picker("Screen", selection: Binding(get: { tab }, set: { storedTab = $0.rawValue })) {
            Text("List").tag(PopoverTab.list)
            Text(waitingCount > 0 ? "Agents \u{2022} \(waitingCount)" : "Agents").tag(PopoverTab.agents)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// Sessions waiting on me, with an OpenRig team's seats counted one by one.
    private var waitingCount: Int { actions.waits.count }

    @ViewBuilder
    private var listScreen: some View {
        if let item = item(editing) {
            fitting($listHeight) {
                EditView(item: item, today: today, snapshot: snapshot, heading: selected == nil ? "Add details" : "Edit task",
                         actions: actions) { editing = nil }
            }
        } else if let item = selectedItem {
            fitting($listHeight) {
                DetailView(item: item, today: today, group: snapshot.group(of: item), actions: actions,
                           edit: { editing = Self.key(item) }) { selected = nil }
            }
        } else {
            header
            quickAdd
            Divider()
            fitting($listHeight) { list }
        }
        if waitingCount > 0 {
            Divider()
            waitingNudge
        }
    }

    /// E15: one line on the List screen while something waits on me; it opens the Agents screen.
    private var waitingNudge: some View {
        HStack(spacing: 8) {
            Circle().fill(MenuBarIcon.waitingColor).frame(width: 7, height: 7).frame(width: 14)
            Text(waitingCount == 1 ? "1 waiting on you" : "\(waitingCount) waiting on you")
            Spacer()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture { storedTab = PopoverTab.agents.rawValue }
        .accessibilityAddTraits(.isButton)
        .help("Show who's waiting, on the Agents screen")
    }

    /// E15: everything for the agents, scrolling once it's taller than the screen allows.
    private var agentsScreen: some View {
        fitting($agentsHeight) {
            VStack(alignment: .leading, spacing: 0) {
                if !actions.waits.isEmpty {
                    waitingSection
                    Divider()
                }
                // E11: the stickmen (`AgentScene`) are hidden since 2026-10-20. To bring them back, put
                // `AgentScene(claude: actions.claude, codex: actions.codex, saiyan: actions.agentOn,
                // live: actions.sceneLive)` and a `Divider()` here.
                agentRow
                if actions.rigsShown {
                    Divider()
                    rigsSection
                }
                Divider()
                teamsRow
                if actions.telegramConfigured {
                    Divider()
                    telegramRow
                }
            }
        }
    }

    static func key(_ item: ItemView) -> String { item.id ?? "title:\(item.title)" }

    /// Looked up fresh each time, so the details follow the task through edits and moves.
    private var selectedItem: ItemView? { item(selected) }

    private func item(_ key: String?) -> ItemView? {
        guard let key else { return nil }
        return (snapshot.groups.flatMap(\.items) + snapshot.done).first { Self.key($0) == key }
    }

    private func select(_ item: ItemView) { selected = Self.key(item) }

    /// Scrolls once the content is taller than `maxScrollHeight`; otherwise sizes to fit.
    @ViewBuilder
    private func fitting<Content: View>(_ height: Binding<CGFloat>, @ViewBuilder _ content: () -> Content) -> some View {
        if scrollable {
            ScrollView {
                content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.wrappedValue = $0 }
            }
            .frame(height: min(max(height.wrappedValue, 1), maxScrollHeight))
        } else {
            content()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            if naming {
                TextField("New group name", text: $groupDraft)
                    .textFieldStyle(.roundedBorder)
                    .focused($groupFieldFocused)
                    .onSubmit(saveGroup)
                    .onExitCommand { naming = false }
                Text("Cancel")
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { naming = false }
                    .accessibilityAddTraits(.isButton)
            } else {
                groupPicker
                Spacer()
                let open = snapshot.openCount
                Text(open == 1 ? "1 open" : "\(open) open")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    /// "The List ⌄" when showing everything, else the group's name.
    private var groupPicker: some View {
        Menu {
            filterButton(.all, "All")
            if !snapshot.taskGroups.isEmpty { Divider() }
            ForEach(snapshot.taskGroups) { group in filterButton(.group(group.id), group.name) }
            if (snapshot.openCounts[.ungrouped] ?? 0) > 0 || snapshot.filter == .ungrouped {
                filterButton(.ungrouped, "Ungrouped")
            }
            Divider()
            Button("New Group…") {
                groupDraft = ""
                naming = true
                groupFieldFocused = true
            }
        } label: {
            HStack(spacing: 4) {
                Text(snapshot.filter == .all ? "The List" : snapshot.filterName).font(.headline)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Group: \(snapshot.filterName)")
    }

    private func filterButton(_ filter: GroupFilter, _ name: String) -> some View {
        let title = "\(name) (\(snapshot.openCounts[filter] ?? 0))"
        return Button {
            actions.selectFilter(filter)
        } label: {
            if snapshot.filter == filter { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func saveGroup() {
        guard !groupDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        actions.addGroup(groupDraft) { added in if added { naming = false } }
    }

    private var quickAdd: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Add a task", text: $draft)
                .textFieldStyle(.roundedBorder)
                .disabled(adding)
                .onSubmit {
                    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    adding = true
                    let title = draft
                    actions.add(title) { id in
                        if let id {
                            draft = ""
                            offerDetails(AddedNote(id: id, title: title))
                        }
                        adding = false
                    }
                }
            if let added { addedRow(added) }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    /// E5.6: shows "Add details" for a few seconds. A newer add replaces it.
    private func offerDetails(_ note: AddedNote) {
        added = note
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            if added == note { added = nil }
        }
    }

    private func addedRow(_ note: AddedNote) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Added \u{201C}\(note.title.trimmingCharacters(in: .whitespacesAndNewlines))\u{201D}")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text("Add details \u{2192}")
                .foregroundStyle(Color.accentColor)
                .fixedSize()
                .contentShape(Rectangle())
                .onTapGesture {
                    editing = note.id
                    added = nil
                }
                .accessibilityAddTraits(.isButton)
                .help("Set a due date, priority, group, project, link or note")
        }
        .font(.caption)
        .padding(.horizontal, 2)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            if snapshot.isEmpty && snapshot.done.isEmpty {
                Text("Nothing on the list.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                ForEach(snapshot.groups) { group in
                    GroupSection(group: group, snapshot: snapshot, today: today, actions: actions, select: select)
                }
                if !snapshot.done.isEmpty { doneSection }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    private var doneSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: showDone ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .frame(width: 10)
                Text("Done").font(.subheadline.weight(.semibold))
                Text("\(snapshot.done.count)").font(.subheadline.monospacedDigit())
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
            .onTapGesture { showDone.toggle() }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(showDone ? "Hide done items" : "Show \(snapshot.done.count) done items")

            if showDone {
                ForEach(snapshot.done, id: \.line) { item in
                    ItemRow(item: item, snapshot: snapshot, today: today, actions: actions, select: select)
                }
            }
        }
    }

    /// E9, E11: Saiyan mode, one switch for keeping agents running. Shown under the list and the
    /// details alike. E12.2: while it's on, what to do when the agents finish.
    private var agentRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            saiyanSwitch
            if actions.agentOn && !actions.agentBusy {
                afterAgentsRow
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var saiyanSwitch: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill")
                .foregroundStyle(actions.agentOn ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text("Saiyan mode")
                Text(agentSubtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if actions.agentBusy {
                ProgressView().controlSize(.small)
            } else {
                Toggle("Saiyan mode", isOn: Binding(get: { actions.agentOn }, set: { actions.setAgent($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
        }
        .help("Keeps the Mac awake so Claude Code, Codex and Antigravity keep working. Turning it on asks for your password to stay awake with the lid closed; turning it off doesn't. With the lid closed the Mac can get hot, so don't put it in a bag.")
    }

    /// E12.2: the pick, then either the countdown or the sessions still working, each with × for
    /// one that died without saying so.
    private var afterAgentsRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Color.clear.frame(width: 14, height: 1)
                Text("When agents finish").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("When agents finish", selection: Binding(get: { actions.afterAction }, set: { actions.setAfter($0) })) {
                    Text("Keep awake").tag(AfterAgents.Action?.none)
                    ForEach(AfterAgents.Action.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
            }
            if let action = actions.afterAction {
                if let left = actions.afterRemaining {
                    HStack(spacing: 8) {
                        Color.clear.frame(width: 14, height: 1)
                        Text("\(action.doing) in \(left / 60):\(String(format: "%02d", left % 60))")
                            .font(.caption.monospacedDigit())
                        Spacer()
                        Button("Cancel") { actions.setAfter(nil) }.buttonStyle(.borderless).font(.caption)
                    }
                } else if actions.afterBusy.isEmpty && actions.afterTeams.isEmpty {
                    afterNote("Waits for an agent to start, then finish")
                } else {
                    if !actions.afterTeams.isEmpty {
                        afterNote("Teams still busy: \(actions.afterTeams.joined(separator: ", "))")
                    }
                    ForEach(actions.afterBusy, id: \.path) { session in
                        HStack(spacing: 8) {
                            Color.clear.frame(width: 14, height: 1)
                            Text(session.project.isEmpty ? session.agentName : "\(session.agentName) · \(session.project)")
                                .font(.caption).lineLimit(1)
                            Text("working \(waitedFor(session.since))").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                                .onTapGesture { actions.dismissWait(session) }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityLabel("Stop waiting on this one")
                                .help("Stop waiting on this one, if it closed without saying so. It comes back the next time it works.")
                        }
                        .help(session.cwd)
                    }
                }
            }
        }
    }

    private func afterNote(_ text: String) -> some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 14, height: 1)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// E10.1: what's waiting on me, blocked sessions first. Shown under the list and the details.
    private var waitingSection: some View {
        let split = splitRigWaits(actions.waits)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Waiting on you").font(.caption).foregroundStyle(.secondary)
                Spacer()
                // Clears the session rows; OpenRig teams are answered in their own dashboard.
                if !split.plain.isEmpty {
                    Button("Clear all") { split.plain.forEach { actions.dismissWait($0) } }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("Dismiss everything below. Each comes back the next time its session needs you.")
                }
            }
            // E14.3: one row per OpenRig team; answer its prompts in the dashboard or the TUI.
            ForEach(split.rigs, id: \.rig) { group in
                HStack(spacing: 8) {
                    Circle().fill(group.blocked > 0 ? MenuBarIcon.waitingColor : Color.secondary.opacity(0.5))
                        .frame(width: 7, height: 7).frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Team · \(group.rig)").lineLimit(1)
                        Text("\(group.line) · \(waitedFor(group.since))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.forward.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                        .onTapGesture { openRigs() }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("Open")
                        .help(actions.rigDashboard == nil ? "Open the OpenRig TUI" : "Open the OpenRig dashboard")
                }
                .help(group.waits.map { "\($0.seat): \(waitReason($0))" }.joined(separator: "\n"))
            }
            ForEach(split.plain, id: \.path) { wait in
                HStack(spacing: 8) {
                    Circle().fill(MenuBarIcon.waitingColor).frame(width: 7, height: 7).frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(wait.project.isEmpty ? wait.agentName : "\(wait.agentName) · \(wait.project)")
                            .lineLimit(1)
                        Text("\(waitReason(wait)) · \(waitedFor(wait.since))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                        .onTapGesture { actions.dismissWait(wait) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("Dismiss")
                        .help("Dismiss. It comes back the next time this session needs you.")
                }
                .help(wait.cwd)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func waitReason(_ wait: AgentWait) -> String {
        if wait.state == .finished { return "finished, your turn" }
        return wait.reason.isEmpty ? "needs your input" : wait.reason
    }

    private var agentSubtitle: String {
        if actions.agentBusy { return "Waiting for your password…" }
        if !actions.agentOn { return "Mac sleeps as usual" }
        return actions.agentLid ? "Awake, even with the lid closed" : "Awake while the screen is off"
    }

    /// E14.3: the dashboard when it's set (it's where prompts get answered), else the TUI.
    private func openRigs() {
        if let url = actions.rigDashboard { actions.openURL(url) } else { actions.openRigTUI() }
    }

    /// E14.3: OpenRig teams, one line each, with the dashboard and the TUI a click away.
    private var rigsSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .foregroundStyle(actions.rigs.daemonUp ? AnyShapeStyle(.teal) : AnyShapeStyle(.secondary))
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Teams")
                    Text(rigsSubtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let url = actions.rigDashboard {
                    Text("Dashboard")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                        .onTapGesture { actions.openURL(url) }
                        .accessibilityAddTraits(.isButton)
                        .help("Open the OpenRig dashboard (\(url.absoluteString)). It works from your phone too, over Tailscale.")
                }
                Text("TUI")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { actions.openRigTUI() }
                    .accessibilityAddTraits(.isButton)
                    .help("Open the OpenRig TUI and its operator in a terminal window.")
            }
            ForEach(actions.rigs.teams, id: \.name) { team in
                HStack(spacing: 8) {
                    Circle().fill(teamColor(team)).frame(width: 6, height: 6).frame(width: 14)
                    Text(team.name).font(.caption).lineLimit(1)
                    Spacer()
                    Text(team.line).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .help(team.openItems.map { "\($0.id) [\($0.state)] \($0.summary)" }.joined(separator: "\n"))
            }
        }
        .contentShape(Rectangle())
        .onAppear { actions.refreshRigs() }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var rigsSubtitle: String {
        let r = actions.rigs
        guard r.daemonUp else { return r.error ?? "OpenRig isn't running" }
        if r.teams.isEmpty { return "No teams yet · the operator starts them" }
        let waiting = r.teams.reduce(0) { $0 + $1.waiting }
        let working = r.teams.reduce(0) { $0 + $1.working }
        var parts = ["\(r.teams.count) team\(r.teams.count == 1 ? "" : "s")"]
        if working > 0 { parts.append("\(working) working") }
        if waiting > 0 { parts.append("\(waiting) waiting on you") }
        return parts.joined(separator: " · ")
    }

    private func teamColor(_ team: RigTeam) -> Color {
        if team.status == "stopped" { return .secondary.opacity(0.4) }
        if team.waiting > 0 { return MenuBarIcon.waitingColor }
        return team.working > 0 ? .green : .secondary
    }

    /// E16: Teams review. How far back to read, then Review (or Open while there are items to pick).
    private var teamsRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .foregroundStyle(actions.teamsStartedAt != nil || actions.teamsPending > 0 ? AnyShapeStyle(.indigo) : AnyShapeStyle(.secondary))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text("Teams review")
                if let started = actions.teamsStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let s = max(0, Int(ctx.date.timeIntervalSince(started)))
                        Text("\(TeamsReviewer.modelName(actions.teamsModel ?? "")) reviewing… \(s / 60):\(String(format: "%02d", s % 60))")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    }
                } else {
                    Text(actions.teamsLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Menu {
                ForEach(TeamsReviewer.dayChoices, id: \.self) { d in
                    Button {
                        actions.setTeamsDays(d)
                    } label: {
                        if d == actions.teamsDays { Label(TeamsReviewer.daysLabel(d), systemImage: "checkmark") } else { Text(TeamsReviewer.daysLabel(d)) }
                    }
                }
                Divider()
                Button("Rebuild context with Opus") { actions.reviewTeams(true) }
                    .disabled(actions.teamsStartedAt != nil)
            } label: {
                HStack(spacing: 2) {
                    Text(TeamsReviewer.daysLabel(actions.teamsDays))
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("How far back to read. Already-reviewed messages are skipped either way.")
            if actions.teamsStartedAt != nil || actions.teamsPending > 0 {
                Text(actions.teamsPending > 0 ? "Open (\(actions.teamsPending))" : "Open")
                    .font(.caption)
                    .foregroundStyle(actions.teamsPending > 0 ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .contentShape(Rectangle())
                    .onTapGesture { actions.openTeamsReview() }
                    .accessibilityAddTraits(.isButton)
                    .help("Open the Teams review window")
            } else {
                Text("Review")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .contentShape(Rectangle())
                    .onTapGesture { actions.reviewTeams(false) }
                    .accessibilityAddTraits(.isButton)
                    .help("Read your Teams chats and channels for what needs you, then pick what goes on the list.")
            }
        }
        .help("Claude reads your Microsoft Teams for anything that needs you. You pick what goes to The List.")
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    /// E13: the Telegram switch, what the last Plane check found, and a digest on demand.
    private var telegramRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "paperplane.fill")
                .foregroundStyle(actions.telegramOn ? AnyShapeStyle(.blue) : AnyShapeStyle(.secondary))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text("Telegram")
                Text(telegramSubtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if actions.telegramOn && actions.telegramBusy {
                ProgressView().controlSize(.small)
                    .help("Checking Plane and sending the digest…")
            } else if actions.telegramOn {
                Text("Send digest")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { actions.sendDigest() }
                    .accessibilityAddTraits(.isButton)
                    .help("Check Plane and send the digest to Telegram now.")
            }
            Toggle("Telegram", isOn: Binding(get: { actions.telegramOn }, set: { actions.setTelegram($0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .help("Plane tags into The List, a digest at 9:00 and 16:30 on weekdays, and chat with Claude from Telegram.")
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var telegramSubtitle: String {
        guard actions.telegramOn else { return "Off" }
        var parts = [actions.telegramStatus ?? "Starting…"]
        if actions.telegramAnswering > 0 { parts.append("answering \(actions.telegramAnswering)") }
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        HStack {
            if let message = actions.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(actions.messageIsError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
            }
            Spacer()
            if actions.exporting {
                ProgressView().controlSize(.small)
            } else if actions.message == nil {
                Text("Export to Reminders")
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { actions.exportReminders() }
                    .accessibilityAddTraits(.isButton)
                    .help("Copy open tasks into Apple Reminders, one list per group. Running it again updates them.")
            }
            Text(actions.loginOn ? "✓ Open at login" : "Open at login")
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onTapGesture { actions.setLogin(!actions.loginOn) }
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(actions.loginOn ? "On" : "Off")
                .help("Start The Companion when you log in to this Mac.")
            Text("Quit")
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onTapGesture { actions.quit() }
                .accessibilityAddTraits(.isButton)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct GroupSection: View {
    let group: ListGroup
    let snapshot: ListSnapshot
    let today: String
    let actions: PopoverActions
    let select: (ItemView) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(group.priority == .p0 && group.count > 0 ? Color.red : Color.primary)
                Text("\(group.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
            .opacity(group.count == 0 ? 0.45 : 1)
            ForEach(group.items, id: \.line) { item in
                ItemRow(item: item, snapshot: snapshot, today: today, actions: actions, select: select)
            }
        }
    }
}

private struct ItemRow: View {
    let item: ItemView
    let snapshot: ListSnapshot
    let today: String
    let actions: PopoverActions
    let select: (ItemView) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(item.done ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                .contentShape(Rectangle())
                .onTapGesture { actions.toggle(item) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(item.done ? "Mark \(item.title) not done" : "Mark \(item.title) done")

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .strikethrough(item.done)
                    .foregroundStyle(item.done ? .secondary : .primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if !item.done, item.meta["project"] != nil || item.meta["due"] != nil {
                    HStack(spacing: 6) {
                        if let project = item.meta["project"] {
                            Text(project)
                                .font(.caption)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                                .foregroundStyle(.secondary)
                        }
                        if let label = relativeDueLabel(item.meta["due"], today: today) {
                            Text(label)
                                .font(.caption)
                                .foregroundStyle(dueColor)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { select(item) }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Shows details")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.secondary.opacity(0.12) : .clear))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Show Details") { select(item) }
            Button("Open") { actions.open(item) }
            if !item.done {
                Divider()
                ForEach(Priority.allCases, id: \.self) { priority in
                    let current = item.priority.rawValue == priority.rawValue
                    Button {
                        actions.move(item, priority)
                    } label: {
                        if current { Label(menuTitle(priority), systemImage: "checkmark") } else { Text(menuTitle(priority)) }
                    }
                    .disabled(current)
                }
            }
            if !snapshot.taskGroups.isEmpty {
                Divider()
                Menu("Move to Group") {
                    let current = snapshot.group(of: item)?.id
                    ForEach(snapshot.taskGroups) { group in
                        Button {
                            actions.setGroup(item, group.id)
                        } label: {
                            if group.id == current { Label(group.name, systemImage: "checkmark") } else { Text(group.name) }
                        }
                        .disabled(group.id == current && item.meta["group"] != nil)
                    }
                    if item.meta["group"] != nil {
                        Divider()
                        Button("Remove from Group") { actions.setGroup(item, nil) }
                    }
                }
            }
        }
    }

    private func menuTitle(_ p: Priority) -> String {
        switch p {
        case .p0: "Move to Now (P0)"
        case .p1: "Move to This week (P1)"
        case .p2: "Move to Soon (P2)"
        case .p3: "Move to Someday (P3)"
        }
    }

    private var dueColor: Color {
        if isOverdue(item, today: today) { return .red }
        if item.meta["due"] == today { return .orange }
        return .secondary
    }
}

/// E5.6: the task a quick-add just made. `id` is also its `PopoverView.key(_:)`.
struct AddedNote: Equatable {
    let id: String
    let title: String
}
