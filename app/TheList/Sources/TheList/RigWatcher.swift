import Foundation
import Observation
import os
import TheListCore

private let log = Logger(subsystem: "com.jbanayo.thelist", category: "openrig")

/// E14.3: keeps a fresh read of the OpenRig teams for the popover, "When agents finish" (E14.6)
/// and the Telegram alerts (E14.4). Reads `rig` every `pollSeconds`, and soon after a team's agent
/// changes state (the hook files tell `AgentActivity` first).
@MainActor
@Observable
final class RigWatcher {
    private(set) var snapshot = RigSnapshot()
    /// `rig` is installed, so the popover shows the Teams section.
    private(set) var installed = false
    private(set) var config: OpenRigConfig

    @ObservationIgnored private let settingsFile: String
    @ObservationIgnored private var client: RigReading
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var lastRigSessions: [String: AgentWait.State] = [:]
    /// Everyone who wants each new read.
    @ObservationIgnored var onUpdate: [@MainActor (RigSnapshot) -> Void] = []

    init(todoPath: String, client: RigReading? = nil) {
        settingsFile = settingsPath(forTodoPath: todoPath)
        let cfg = readOpenRigConfig(path: settingsFile)
        config = cfg
        self.client = client ?? RigClient(rigPath: cfg.rigPath)
        installed = client != nil || FileManager.default.isExecutableFile(atPath: cfg.rigPath)
    }

    var dashboardURL: URL? { config.dashboardURL.flatMap(URL.init(string:)) }
    var reader: RigReading { client }

    func start() {
        guard timer == nil, installed else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(config.pollSeconds), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Reads now, or once more right after the read in flight.
    func refresh() {
        guard installed else { return }
        if reading { again = true; return }
        reading = true
        // Settings edits (a dashboard URL, alerts off) take effect on the next read.
        let cfg = readOpenRigConfig(path: settingsFile)
        if cfg != config {
            config = cfg
            if client is RigClient { client = RigClient(rigPath: cfg.rigPath) }
        }
        let client = client
        Task { @MainActor in
            let snap = await client.snapshot()
            if snap.daemonUp != snapshot.daemonUp { log.info("openrig daemon \(snap.daemonUp ? "up" : "down", privacy: .public)") }
            if snap != snapshot { snapshot = snap }
            for f in onUpdate { f(snap) }
            reading = false
            if again { again = false; refresh() }
        }
    }

    /// Wired to `AgentActivity.onReload`: a team seat's hook state changed, so read `rig` again.
    func sessionsChanged(_ sessions: [AgentWait]) {
        let now = Dictionary(sessions.filter(\.isRigSeat).map { ($0.path, $0.state) }, uniquingKeysWith: { a, _ in a })
        guard now != lastRigSessions else { return }
        lastRigSessions = now
        refresh()
    }

    /// The OpenRig TUI and operator in a new terminal window.
    func openTUI() {
        guard let client = client as? RigClient else { return }
        Task {
            let r = await client.run(["terminal", "open", "saved:kernel", "--window"])
            if r.status != 0 { log.error("rig terminal open: \(r.err, privacy: .public)") }
        }
    }
}
