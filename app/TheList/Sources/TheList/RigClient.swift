import Foundation
import TheListCore

// E14.1: reads OpenRig through its `rig` CLI. A login item starts with a bare PATH, and `rig` is a
// Node script (`#!/usr/bin/env node`), so every run gets `childEnvironment()`.

/// The app's environment with Claude Code, Homebrew and the newest asdf Node ahead of PATH.
/// Shared by the Telegram chat runs (ClaudeCLI) and `rig`.
func childEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    let home = NSHomeDirectory()
    var extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    let asdf = "\(home)/.asdf/installs/nodejs"
    if let versions = try? FileManager.default.contentsOfDirectory(atPath: asdf),
       let newest = versions.filter({ !$0.hasPrefix(".") }).sorted(by: { $0.compare($1, options: .numeric) == .orderedAscending }).last {
        extra.insert("\(asdf)/\(newest)/bin", at: 0)
    }
    env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
    // Never let a seat's identity leak into the app's own rig calls.
    for key in env.keys where key.hasPrefix("OPENRIG_ACTIVITY") || key == "OPENRIG_NODE_ID" || key == "OPENRIG_SESSION_NAME" {
        env.removeValue(forKey: key)
    }
    return env
}

struct RigOutput: Sendable {
    let out: Data
    let err: String
    let status: Int32
    let timedOut: Bool
    var text: String { String(decoding: out, as: UTF8.self) }
}

protocol RigReading: Sendable {
    func snapshot() async -> RigSnapshot
    /// The last `lines` lines of a seat's screen, "" if it can't be read.
    func capture(_ session: String, lines: Int) async -> String
    /// Everything in the queue, closed items included (newest first, up to `limit`).
    func queueHistory(limit: Int) async -> [RigQueueItem]?
}

struct RigClient: RigReading {
    let rigPath: String
    var timeout: TimeInterval = 20

    func run(_ args: [String]) async -> RigOutput {
        let (path, timeout) = (rigPath, timeout)
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                p.environment = childEnvironment()
                p.standardInput = FileHandle.nullDevice
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                do { try p.run() } catch {
                    cont.resume(returning: RigOutput(out: Data(), err: "couldn't start rig at \(path): \(error.localizedDescription)", status: -1, timedOut: false))
                    return
                }
                let timedOut = RigFlag()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if p.isRunning { timedOut.set(); p.terminate() }
                }
                let errData = RigBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    errData.data = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                cont.resume(returning: RigOutput(out: outData, err: String(decoding: errData.data, as: UTF8.self), status: p.terminationStatus, timedOut: timedOut.isSet))
            }
        }
    }

    func snapshot() async -> RigSnapshot {
        guard FileManager.default.isExecutableFile(atPath: rigPath) else {
            return RigSnapshot(daemonUp: false, error: "rig not found at \(rigPath)")
        }
        async let ps = run(["ps", "--json"])
        async let nodes = run(["ps", "--nodes", "-A", "--json", "--full"])
        async let queue = run(["queue", "list", "-A", "--json"])
        let (p, n, q) = await (ps, nodes, queue)
        guard p.status == 0, let rows = parseRigRows(p.out) else {
            return Self.failure(p)
        }
        // A daemon with no rigs prints an error for --nodes; that's an empty team list, not a failure.
        let seats = parseRigSeats(n.out) ?? []
        let items = parseRigQueue(q.out) ?? []
        return buildRigSnapshot(rows: rows, seats: seats, queue: items)
    }

    func capture(_ session: String, lines: Int) async -> String {
        guard !session.isEmpty else { return "" }
        let r = await run(["capture", session, "--lines", String(lines)])
        return r.status == 0 ? r.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    func queueHistory(limit: Int) async -> [RigQueueItem]? {
        let r = await run(["queue", "list", "-A", "-a", "--json", "--limit", String(limit)])
        return r.status == 0 ? parseRigQueue(r.out) : nil
    }

    /// "Daemon not running" and friends, said plainly.
    static func failure(_ r: RigOutput) -> RigSnapshot {
        if r.timedOut { return RigSnapshot(daemonUp: false, error: "rig ps took too long") }
        let msg = (r.err.isEmpty ? r.text : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
        if msg.localizedCaseInsensitiveContains("not running") || msg.localizedCaseInsensitiveContains("ECONNREFUSED") {
            return .down
        }
        let first = msg.split(separator: "\n").first.map(String.init) ?? "rig exited \(r.status)"
        return RigSnapshot(daemonUp: false, error: String(first.prefix(160)))
    }
}

private final class RigFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private final class RigBox: @unchecked Sendable {
    var data = Data()
}

// MARK: - `--rig-status`

enum RigCLI {
    /// Prints what the app sees: each team, its agents and open tasks. Exit 1 when OpenRig can't be read.
    @MainActor
    static func run(todoPath: String) async -> Int32 {
        let cfg = readOpenRigConfig(path: settingsPath(forTodoPath: todoPath))
        let snap = await RigClient(rigPath: cfg.rigPath).snapshot()
        print("rig: \(cfg.rigPath)")
        print("dashboard: \(cfg.dashboardURL ?? "(not set: openrig.dashboardURL in settings.json)")")
        guard snap.daemonUp else {
            print("OpenRig: \(snap.error ?? "not running")")
            return 1
        }
        if let k = snap.kernel { print("kernel: \(k.status), \(k.line)") }
        if snap.teams.isEmpty { print("No project teams yet.") }
        for t in snap.teams {
            print("\n\(t.name) (\(t.status)): \(t.line)")
            for s in t.seats {
                let state = s.isWaiting ? "WAITING" : s.activity.rawValue
                print("  \(s.session.isEmpty ? s.logicalId : s.session): \(state)\(s.reason.isEmpty ? "" : " (\(s.reason))")")
            }
            for q in t.openItems { print("  task \(q.id) [\(q.state)] → \(q.destination): \(q.summary)") }
        }
        return 0
    }
}
