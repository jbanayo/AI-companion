import SwiftUI
import TheListCore

@main
enum Entry {
    @MainActor
    static func main() {
        if let i = CommandLine.arguments.firstIndex(of: "--render") {
            exit(Render.run(Array(CommandLine.arguments[(i + 1)...])))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--make-iconset"), CommandLine.arguments.indices.contains(i + 1) {
            exit(Logo.writeIconset(to: CommandLine.arguments[i + 1]))
        }
        if ["--telegram-setup", "--plane-scan", "--digest"].contains(where: CommandLine.arguments.contains) {
            let args = CommandLine.arguments
            Task { @MainActor in exit(await TelegramCLI.run(args)) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--teams-review") {
            let args = CommandLine.arguments
            Task { @MainActor in exit(await TeamsReviewCLIEntry.run(args)) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--rig-status") {
            Task { @MainActor in exit(await RigCLI.run(todoPath: ListStore.defaultTodoPath())) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--selftest") {
            Task { @MainActor in exit(await SelfTest.run()) }
            RunLoop.main.run()
        }
        TheListApp.main()
    }
}

struct TheListApp: App {
    @State private var store: ListStore = {
        let store = ListStore(todoPath: ListStore.defaultTodoPath())
        store.start()
        return store
    }()
    @State private var activity: AgentActivity
    @State private var agent: AgentMode
    @State private var after: AfterAgents
    @State private var login: LoginItem
    @State private var telegram: TelegramCompanion
    @State private var rigs: RigWatcher
    @State private var teams: TeamsReviewer

    init() {
        let agent = AgentMode()
        agent.refresh()
        let after = AfterAgents(agent: agent)
        // E14: OpenRig teams, read through `rig`.
        let rigs = RigWatcher(todoPath: ListStore.defaultTodoPath())
        let activity = AgentActivity(dir: agentsDir())
        activity.onReload = { sessions in
            after.update(sessions)
            rigs.sessionsChanged(sessions)
        }
        activity.start()
        _activity = State(initialValue: activity)
        _agent = State(initialValue: agent)
        _after = State(initialValue: after)
        let login = LoginItem()
        login.refresh()
        _login = State(initialValue: login)
        let telegram = TelegramCompanion(todoPath: ListStore.defaultTodoPath())
        telegram.start()
        _telegram = State(initialValue: telegram)
        rigs.onUpdate = [after.updateRigs, { snap in telegram.rigsUpdated(snap, sessions: activity.sessionsForRigs, reader: rigs.reader, config: rigs.config) }]
        rigs.start()
        _rigs = State(initialValue: rigs)
        // E16: Teams review.
        _teams = State(initialValue: TeamsReviewer(todoPath: ListStore.defaultTodoPath()))
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView(snapshot: store.snapshot, today: store.today, actions: PopoverActions(
                toggle: store.toggle,
                open: store.open,
                move: store.move,
                add: store.add,
                update: store.update,
                selectFilter: { store.filter = $0 },
                setGroup: store.setGroup,
                addGroup: store.addGroup,
                exportReminders: store.exportReminders,
                exporting: store.exporting,
                agentOn: agent.isOn,
                agentLid: agent.lidAwake,
                agentBusy: agent.busy,
                setAgent: { on in
                    agent.setOn(on)
                    if !on { after.arm(nil) }
                },
                afterAction: after.action,
                afterBusy: after.busy,
                afterRemaining: after.remaining,
                setAfter: after.arm,
                waits: activity.waits,
                dismissWait: activity.dismiss,
                claude: activity.claude,
                codex: activity.codex,
                loginOn: login.isOn,
                setLogin: login.setOn,
                telegramConfigured: telegram.configured,
                telegramOn: telegram.enabled,
                telegramStatus: telegram.status,
                telegramAnswering: telegram.answering,
                telegramBusy: telegram.digestBusy,
                setTelegram: telegram.setEnabled,
                sendDigest: { Task { await telegram.sendDigestNow() } },
                rigsShown: rigs.installed,
                rigs: rigs.snapshot,
                rigDashboard: rigs.dashboardURL,
                openRigTUI: rigs.openTUI,
                refreshRigs: rigs.refresh,
                afterTeams: after.busyTeams,
                teamsStartedAt: teams.startedAt,
                teamsModel: teams.runningModel,
                teamsLine: teams.idleLine,
                teamsPending: teams.pending.count,
                teamsDays: teams.days,
                setTeamsDays: { teams.days = $0 },
                reviewTeams: { rebuild in
                    TeamsReviewWindow.shared.show(reviewer: teams, store: store)
                    Task { await teams.run(rebuild: rebuild) }
                },
                openTeamsReview: { TeamsReviewWindow.shared.show(reviewer: teams, store: store) },
                quit: {
                    agent.shutdown()
                    NSApplication.shared.terminate(nil)
                },
                openURL: store.openURL,
                reveal: store.reveal,
                todoPath: store.todoPath,
                message: agent.message ?? login.message ?? store.message,
                messageIsError: agent.message != nil || login.message != nil || store.messageIsError
            ))
        } label: {
            Image(nsImage: MenuBarIcon.image(
                for: store.snapshot.badge, agentMode: agent.isOn, waiting: !activity.waits.isEmpty
            ))
        }
        .menuBarExtraStyle(.window)
    }
}
