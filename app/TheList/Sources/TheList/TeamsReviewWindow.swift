import AppKit
import SwiftUI
import TheListCore

/// E16.3: the Teams review window. The popover is too narrow and closes when it loses focus, so
/// the review gets a window of its own. A plain NSWindow, so it never opens at launch.
@MainActor
final class TeamsReviewWindow {
    static let shared = TeamsReviewWindow()
    private var window: NSWindow?

    func show(reviewer: TeamsReviewer, store: ListStore) {
        if window == nil {
            let host = NSHostingController(rootView: TeamsReviewView(reviewer: reviewer, store: store))
            let w = NSWindow(contentViewController: host)
            w.title = "Teams review"
            w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            w.setContentSize(NSSize(width: 700, height: 640))
            w.contentMinSize = NSSize(width: 560, height: 420)
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("TeamsReviewWindow")
            if w.frame.origin == .zero { w.center() }
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() { window?.performClose(nil) }
}

/// What I've changed on one item before adding it.
private struct Draft: Equatable {
    var checked = true
    var title: String
    var priority: String
    var group: String?
    var expanded = false
}

struct TeamsReviewView: View {
    let reviewer: TeamsReviewer
    let store: ListStore
    /// For `--render`: draw without a live store.
    var groupsOverride: [TaskGroup]?
    /// Off for `--render`: ImageRenderer doesn't draw ScrollView content.
    var scrollable = true

    @State private var drafts: [String: Draft] = [:]

    init(reviewer: TeamsReviewer, store: ListStore, groupsOverride: [TaskGroup]? = nil, scrollable: Bool = true) {
        self.reviewer = reviewer
        self.store = store
        self.groupsOverride = groupsOverride
        self.scrollable = scrollable
        // Drafts from the start, so a render (which never runs onAppear) shows the suggestions.
        let groups = groupsOverride ?? store.snapshot.taskGroups
        _drafts = State(initialValue: Dictionary(uniqueKeysWithValues: reviewer.pending.map { item in
            (item.key, Draft(title: item.title, priority: item.priority,
                             group: item.group.flatMap { g in groups.first { $0.id.lowercased() == g.lowercased() }?.id }))
        }))
    }

    private var groups: [TaskGroup] { groupsOverride ?? store.snapshot.taskGroups }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if reviewer.running { runningBanner; Divider() }
            if reviewer.pending.isEmpty {
                emptyState
            } else {
                if scrollable { ScrollView { itemsList.padding(16) } } else { itemsList.padding(16) }
            }
            Divider()
            footer
        }
        .frame(minWidth: 560, minHeight: scrollable ? 420 : 0)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: syncDrafts)
        .onChange(of: reviewer.pending.map(\.key)) { syncDrafts() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(.indigo).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("Teams review").font(.title3.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Picker("Days", selection: Binding(get: { reviewer.days }, set: { reviewer.days = $0 })) {
                ForEach(TeamsReviewer.dayChoices, id: \.self) { Text("Last \(TeamsReviewer.daysLabel($0))").tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(reviewer.running)
            Button(reviewer.lastRun == nil ? "Review" : "Review again") { Task { await reviewer.run() } }
                .disabled(reviewer.running)
                .help("Read Teams for what needs you. Items already shown or picked won't come back.")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var subtitle: String {
        guard let last = reviewer.lastRun else { return "Chats and channels, through the Microsoft 365 connector" }
        if last.error != nil { return "Last run \(TeamsReviewer.when(last.at)) failed" }
        return "Last run \(TeamsReviewer.when(last.at)) · \(TeamsReviewer.daysLabel(last.days)) · \(TeamsReviewer.modelName(last.model)) · \(last.new) new of \(last.found) found"
    }

    // MARK: - Running

    private var runningBanner: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(runningText)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text("\(elapsed(ctx.date)) · reads every chat and channel, so this takes a few minutes")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Cancel") { reviewer.cancel() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.08))
    }

    private var runningText: String {
        let model = TeamsReviewer.modelName(reviewer.runningModel ?? "")
        let span = TeamsReviewer.daysLabel(reviewer.days)
        return reviewer.hasContext && model != "Opus"
            ? "\(model) is reviewing the last \(span)…"
            : "\(model) is learning your context and reviewing the last \(span)…"
    }

    private func elapsed(_ now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(reviewer.startedAt ?? now)))
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }

    // MARK: - Empty

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            if reviewer.running {
                Text("Results show up here when the review is done.").foregroundStyle(.secondary)
            } else if let error = reviewer.error, error != "Cancelled" {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                Text("The review didn't finish").font(.headline)
                Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
            } else if let last = reviewer.lastRun {
                Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(.green)
                Text("Nothing new for you in the last \(TeamsReviewer.daysLabel(last.days))").font(.headline)
                Text("Checked \(TeamsReviewer.when(last.at)). Anything already shown, added or skipped stays out.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Image(systemName: "bubble.left.and.bubble.right").font(.largeTitle).foregroundStyle(.secondary)
                Text("Review your Teams").font(.headline)
                Text("Reads your chats and channels for what needs you: mentions, questions, approvals, and things you said you'd do. The first run uses Opus to learn who you work with; later runs use Sonnet.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    // MARK: - Items

    /// Items grouped by where they came from, in the order the run returned them.
    private var sections: [(name: String, kind: TeamsSourceKind, items: [TeamsItem])] {
        var order: [String] = []
        var by: [String: [TeamsItem]] = [:]
        for item in reviewer.pending {
            if by[item.source.name] == nil { order.append(item.source.name) }
            by[item.source.name, default: []].append(item)
        }
        return order.map { ($0, by[$0]![0].source.kind, by[$0]!) }
    }

    private var itemsList: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            ForEach(sections, id: \.name) { section in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: section.kind == .channel ? "number" : "bubble.left.and.bubble.right")
                            .foregroundStyle(.secondary)
                        Text(section.name).font(.headline)
                        Text("\(section.items.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ForEach(section.items) { item in row(item) }
                }
            }
        }
    }

    private func binding(_ key: String) -> Binding<Draft> {
        Binding(get: { drafts[key] ?? Draft(title: "", priority: "P2") }, set: { drafts[key] = $0 })
    }

    private func row(_ item: TeamsItem) -> some View {
        let d = binding(item.key)
        return HStack(alignment: .top, spacing: 10) {
            Toggle("Add", isOn: d.checked).labelsHidden().toggleStyle(.checkbox).padding(.top, 3)
            VStack(alignment: .leading, spacing: 6) {
                TextField("Task", text: d.title, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body.weight(.medium))
                Text(item.why).font(.caption).foregroundStyle(.secondary)
                if !item.source.quote.isEmpty {
                    Text("\u{201C}\(item.source.quote)\u{201D}")
                        .font(.callout)
                        .lineLimit(d.wrappedValue.expanded ? nil : 2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
                        .contentShape(Rectangle())
                        .onTapGesture { d.wrappedValue.expanded.toggle() }
                        .help(d.wrappedValue.expanded ? "Click to collapse" : "Click to read it all")
                }
                HStack(spacing: 8) {
                    Text("\(item.source.from) · \(Self.sentAt(item.source.at))").font(.caption).foregroundStyle(.secondary)
                    if let link = item.source.link, let url = URL(string: link) {
                        Button("Open in Teams") { store.openURL(url) }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                    Spacer()
                    Picker("Priority", selection: d.priority) {
                        Text("P0 Now").tag("P0")
                        Text("P1 This week").tag("P1")
                        Text("P2 Soon").tag("P2")
                        Text("P3 Someday").tag("P3")
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                    Picker("Group", selection: d.group) {
                        Text("No group").tag(String?.none)
                        ForEach(groups) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.15)))
        .opacity(d.wrappedValue.checked ? 1 : 0.6)
    }

    /// "Tue 10:14" this week, else "3 Nov, 10:14".
    static func sentAt(_ iso: String) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let g = ISO8601DateFormatter()
        guard let date = f.date(from: iso) ?? g.date(from: iso) else { return iso }
        let out = DateFormatter()
        out.dateFormat = Date().timeIntervalSince(date) < 6 * 86400 ? "EEE HH:mm" : "d MMM, HH:mm"
        return out.string(from: date)
    }

    // MARK: - Footer

    private var checkedItems: [TeamsItem] {
        reviewer.pending.compactMap { item in
            guard let d = drafts[item.key], d.checked else { return nil }
            var edited = item
            let title = d.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { edited.title = title }
            edited.priority = d.priority
            edited.group = d.group
            return edited
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Edit context…") {
                NSWorkspace.shared.open(URL(fileURLWithPath: reviewer.contextPath))
            }
            .buttonStyle(.link)
            .disabled(!reviewer.hasContext)
            .help(reviewer.hasContext
                  ? "What the review knows about you (teams-context.md). Fix anything it got wrong; the next run reads it."
                  : "Written by the first review")
            if !reviewer.pending.isEmpty {
                Text("Unticked items are skipped and won't come back.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !reviewer.pending.isEmpty {
                Button("Decide later") { TeamsReviewWindow.shared.close() }
                    .help("Keep these for later. The Agents screen shows how many are waiting.")
                let add = checkedItems
                let skip = reviewer.pending.map(\.key).filter { k in !add.contains { $0.key == k } }
                Button(add.isEmpty ? "Skip all" : "Add \(add.count) to The List") {
                    Task {
                        if await reviewer.decide(add: add, skip: skip) { TeamsReviewWindow.shared.close() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(reviewer.deciding)
            } else {
                Button("Close") { TeamsReviewWindow.shared.close() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// New items get a draft from what Claude suggested; ones that left `pending` lose theirs.
    private func syncDrafts() {
        let keys = Set(reviewer.pending.map(\.key))
        drafts = drafts.filter { keys.contains($0.key) }
        for item in reviewer.pending where drafts[item.key] == nil {
            let group = item.group.flatMap { g in groups.first { $0.id.lowercased() == g.lowercased() }?.id }
            drafts[item.key] = Draft(title: item.title, priority: item.priority, group: group)
        }
    }
}
