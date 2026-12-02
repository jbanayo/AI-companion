import AppKit
import SwiftUI
import TheListCore

/// `TheList --render out.png [--todo path] [--today YYYY-MM-DD] [--dark] [--show-done] [--detail "task title"] [--edit "task title"] [--added "task title"] [--group id] [--agent-on] [--waiting] [--claude running|sitting|lying] [--codex running|sitting|lying] [--armed off|sleep|shutdown] [--countdown] [--telegram [--telegram-busy]] [--rigs] [--teams] [--tab list|agents]`
///   `TheList --render out.png --teams-window [--dark]` draws the Teams review window with sample items (E16).
/// Draws the popover and the menu bar icon for a TODO.md into PNGs without launching the app,
/// so layout can be checked from the command line.
enum Render {
    @MainActor
    static func run(_ args: [String]) -> Int32 {
        guard let out = args.first else {
            FileHandle.standardError.write(Data("usage: TheList --render out.png [--todo path] [--today YYYY-MM-DD] [--dark]\n".utf8))
            return 2
        }
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        let todoPath = value("--todo") ?? ListStore.defaultTodoPath()
        let today = value("--today") ?? TheListCore.today()
        let dark = args.contains("--dark")
        let agentOn = args.contains("--agent-on")
        // A sample session waiting on me, for the dot and the popover's list (E10.1).
        var waits = args.contains("--waiting") ? [AgentWait(
            agent: "claude", session: "sample", state: .waiting, reason: "needs permission",
            cwd: "/Users/me/AI Companion", since: Date().addingTimeInterval(-240), path: "/dev/null"
        )] : []
        // E14.3: `--rigs` adds sample OpenRig teams, and two of the qa team's seats waiting on me.
        let showRigs = args.contains("--rigs")
        if showRigs {
            waits += [
                AgentWait(agent: "claude", session: "r1", state: .waiting, reason: "permission prompt", cwd: "/Users/me/qa",
                          since: Date().addingTimeInterval(-300), path: "/dev/r1", rig: "qa", seat: "dev-build"),
                AgentWait(agent: "claude", session: "r2", state: .finished, reason: "", cwd: "/Users/me/qa",
                          since: Date().addingTimeInterval(-60), path: "/dev/r2", rig: "qa", seat: "dev-review"),
            ]
        }
        let rigs = showRigs ? buildRigSnapshot(
            rows: [RigRow(name: "kernel", status: "running", attentionCount: 0), RigRow(name: "qa", status: "running", attentionCount: 1),
                   RigRow(name: "docs-site", status: "running", attentionCount: 0), RigRow(name: "harbor", status: "stopped", attentionCount: 0)],
            seats: [RigSeat(rig: "qa", logicalId: "dev.build", session: "dev-build@qa", activity: .needsInput, needsAttention: true),
                    RigSeat(rig: "qa", logicalId: "dev.review", session: "dev-review@qa", activity: .running, needsAttention: false),
                    RigSeat(rig: "docs-site", logicalId: "dev.build", session: "dev-build@docs-site", activity: .running, needsAttention: false),
                    RigSeat(rig: "docs-site", logicalId: "dev.review", session: "dev-review@docs-site", activity: .idle, needsAttention: false)],
            queue: [RigQueueItem(id: "q1", source: "sam@external", destination: "dev-build@qa", state: "in-progress", summary: "Run B10")]
        ) : RigSnapshot()

        // E12.2: a pick under Saiyan mode, with a sample working session or the countdown.
        let armed: AfterAgents.Action? = switch value("--armed") {
        case "off": .saiyanOff
        case "sleep": .sleep
        case "shutdown": .shutDown
        default: nil
        }
        let busy = armed == nil || args.contains("--countdown") ? [] : [AgentWait(
            agent: "codex", session: "sample", state: .working, reason: "", cwd: "/Users/me/atlas",
            since: Date().addingTimeInterval(-720), path: "/dev/null"
        )]

        // E11: the stickmen's poses, for checking the scene by eye.
        func pose(_ flag: String) -> AgentPose {
            switch value(flag) {
            case "running": .running(project: "AI Companion")
            case "lying": .lying(resets: "3:45pm")
            default: .sitting
            }
        }

        if args.contains("--teams-window") { return teamsWindow(out: out, dark: dark) }

        let bytes = (try? Data(contentsOf: URL(fileURLWithPath: todoPath))).map { [UInt8]($0) } ?? []
        let groups = readSettings(path: settingsPath(forTodoPath: todoPath)).groups
        let filter = value("--group").map(GroupFilter.init(storageKey:)) ?? .all
        let snapshot = makeSnapshot(parseDocument(bytes), today: today, groups: groups, filter: filter)

        func find(_ flag: String) -> ItemView? {
            value(flag).flatMap { title in (snapshot.groups.flatMap(\.items) + snapshot.done).first { $0.title == title } }
        }
        let detail = find("--detail").map(PopoverView.key)
        // E5.6: the details form, and the "Add details" note after a quick-add.
        let editing = find("--edit").map(PopoverView.key)
        let added = find("--added").map { AddedNote(id: PopoverView.key($0), title: $0.title) }
        let popover = PopoverView(
            snapshot: snapshot, today: today, actions: PopoverActions(
                agentOn: agentOn, agentLid: agentOn, afterAction: armed, afterBusy: busy,
                afterRemaining: args.contains("--countdown") ? 112 : nil, waits: waits, claude: pose("--claude"), codex: pose("--codex"),
                sceneLive: false, telegramConfigured: args.contains("--telegram"), telegramOn: args.contains("--telegram"),
                telegramStatus: args.contains("--telegram-busy") ? "Checking Plane · 12/38 projects" : "Checked 14:30 · 3 tags open",
                telegramAnswering: 0, telegramBusy: args.contains("--telegram-busy"),
                rigsShown: showRigs, rigs: rigs, rigDashboard: showRigs ? URL(string: "http://my-mac.tail1234.ts.net:7433") : nil,
                afterTeams: armed != nil && showRigs ? rigs.teams.filter(\.isBusy).map(\.name) : [],
                teamsLine: args.contains("--teams") ? "Last 14:30 · 3 to pick" : "First run uses Opus to learn your context",
                teamsPending: args.contains("--teams") ? 3 : 0,
                todoPath: todoPath
            ), scrollable: false, forcedTab: value("--tab").flatMap(PopoverTab.init(rawValue:)) ?? .list,
            showDone: args.contains("--show-done"), selected: detail, editing: editing, added: added
        )
            .background(dark ? Color(white: 0.16) : Color(white: 0.97))
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: popover)
        renderer.scale = 2
        guard let image = renderer.nsImage, write(image, to: out) else { return 1 }

        let icon = MenuBarIcon.image(for: snapshot.badge, agentMode: agentOn, waiting: !waits.isEmpty)
        let iconOut = (out as NSString).deletingPathExtension + "-icon.png"
        // The icon's non-template states resolve the label color when drawn, so draw it in the
        // appearance asked for rather than this Mac's.
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            _ = write(icon, to: iconOut, background: dark ? .black : .white)
        }
        print("wrote \(out) and \(iconOut) (badge: \(snapshot.badge.count), alert: \(snapshot.badge.alert))")
        return 0
    }

    /// E16.3: the review window, with sample items from a scratch state file.
    @MainActor
    static func teamsWindow(out: String, dark: Bool) -> Int32 {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("the-list-render-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let todo = dir.appendingPathComponent("TODO.md").path
        try? Data("# Todo\n".utf8).write(to: URL(fileURLWithPath: todo))
        var state = TeamsReviewState()
        state.pending = sampleTeamsItems
        state.lastRun = TeamsRun(at: Date().addingTimeInterval(-300), days: 7, model: teamsModel, found: 5, new: 3, seconds: 212)
        try? writeTeamsReviewState(state, path: teamsReviewStatePath(forTodoPath: todo))
        try? Data("# Me in Teams\n".utf8).write(to: URL(fileURLWithPath: teamsContextPath(forTodoPath: todo)))
        let reviewer = TeamsReviewer(todoPath: todo, defaults: UserDefaults(suiteName: "render-\(UUID().uuidString)")!)
        let groups = [TaskGroup(id: "work", name: "Work", projects: ["harbor", "orbit"]), TaskGroup(id: "phd", name: "PhD")]
        let view = TeamsReviewView(reviewer: reviewer, store: ListStore(todoPath: todo), groupsOverride: groups, scrollable: false)
            .frame(width: 700)
            .background(dark ? Color(white: 0.16) : Color(white: 0.97))
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, write(image, to: out) else { return 1 }
        print("wrote \(out)")
        return 0
    }

    static let sampleTeamsItems = [
        TeamsItem(key: "chat:19:harbor@thread.v2/1795800000001", title: "Reply to Mia on the Harbor payments go-live date",
                  why: "Mia asked you directly to confirm the date", priority: "P1", project: "harbor", group: "work",
                  source: TeamsSource(kind: .chat, name: "Harbor Devs", from: "Mia Lopez", at: "2026-12-01T10:14:00+08:00",
                                      link: "https://teams.microsoft.com/l/message/x/1795800000001", quote: "@Sam can you confirm we go live with card payments on the 9th? Need it for the release note.")),
        TeamsItem(key: "chat:19:harbor@thread.v2/1795800000002", title: "Review Kai's extensions PR before Thursday's demo",
                  why: "You said you'd review it by Wednesday", priority: "P1", due: "2026-12-03", project: "harbor", group: "work",
                  source: TeamsSource(kind: .chat, name: "Harbor Devs", from: "Kai Lim", at: "2026-11-30T16:40:00+08:00",
                                      link: nil, quote: "PR is up for the extensions loader, Sam said they'd take a look before the demo.")),
        TeamsItem(key: "channel:t1/c1/1795800000003", title: "Sign off the Orbit Q3 metrics template",
                  why: "Alex tagged you for sign-off", priority: "P2", project: "orbit", group: "work",
                  source: TeamsSource(kind: .channel, name: "Work › Product", from: "Alex Reyes", at: "2026-11-28T09:02:00+08:00",
                                      link: "https://teams.microsoft.com/l/message/y/1795800000003", quote: "Template for Q3 metrics report attached. @Sam please sign off so the teams can start filling it.")),
    ]

    private static func write(_ image: NSImage, to path: String, background: NSColor? = nil) -> Bool {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * 2), pixelsHigh: Int(image.size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        if let background {
            background.setFill()
            NSRect(origin: .zero, size: image.size).fill()
        }
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}
