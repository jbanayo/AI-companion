import Foundation
import TheListCore

// E13.3: answers Telegram messages with Claude Code running headless (`claude -p`), on the Mac's
// own Claude login. Writes are blocked by hooks/telegram-guard.sh unless the run is a confirmed one.

struct ChatReply: Equatable, Sendable {
    let text: String
    let sessionId: String
}

protocol ChatEngine: Sendable {
    func ask(_ prompt: String, resume: String?, allowWrites: Bool) async throws -> ChatReply
}

struct ChatError: Error, CustomStringConvertible {
    let description: String
}

struct ClaudeCLI: ChatEngine {
    let claudePath: String
    let model: String
    let cwd: String
    /// hooks/telegram-guard.sh
    let guardScript: String
    /// settings.json `owner.name`, for the prompt.
    var owner: String = defaultOwnerName
    /// The Plane MCP server's name in Claude Code (settings.json `plane.mcpServer`).
    var planeServer: String = "plane"
    var timeout: TimeInterval = 300

    /// The command line, without the prompt (that goes in on stdin, since `--allowedTools` takes a
    /// list and would swallow a trailing argument).
    func arguments(resume: String?) -> [String] {
        let hook: [String: Any] = ["type": "command", "command": "'\(guardScript.replacingOccurrences(of: "'", with: "'\\''"))'"]
        // E14.5: Bash goes through the guard too, which lets only single read-only `rig` commands
        // run, and `rig queue create` on a confirmed run.
        let settings: [String: Any] = ["hooks": ["PreToolUse": [
            ["matcher": "mcp__.*", "hooks": [hook]],
            ["matcher": "Bash", "hooks": [hook]],
        ]]]
        let settingsJSON = String(decoding: try! JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        var args = ["-p", "--model", model, "--output-format", "json",
                    "--append-system-prompt", telegramSystemPrompt(owner: owner, planeServer: planeServer) + "\n\n" + rigSystemPrompt(owner: owner),
                    "--settings", settingsJSON]
        if let resume { args += ["--resume", resume] }
        args += ["--disallowedTools", "Edit", "Write", "NotebookEdit",
                 "--allowedTools", "Read", "Grep", "Glob", "mcp__\(planeServer)", "mcp__the-list"] + Self.rigTools
        return args
    }

    /// E14.5: the only Bash a Telegram run may use. Anything else isn't allowed, so `-p` refuses it
    /// without asking; the guard checks these again (no chaining, `queue create` only when confirmed).
    static let rigTools = [
        "Bash(rig ps:*)", "Bash(rig capture:*)", "Bash(rig status:*)", "Bash(rig whoami:*)", "Bash(rig parked:*)",
        "Bash(rig queue list:*)", "Bash(rig queue show:*)", "Bash(rig queue create:*)",
    ]

    /// PATH for the run: Claude Code, Homebrew and Node, ahead of whatever the app inherited
    /// (a login item gets a bare PATH).
    static func environment(allowWrites: Bool, planeServer: String = "plane") -> [String: String] {
        var env = childEnvironment()
        // hooks/telegram-guard.sh reads this to know which MCP server is Plane.
        env["COMPANION_PLANE_MCP"] = planeServer
        // hooks/agent-status.sh skips these runs, so they don't show as "waiting on you".
        env["THE_COMPANION_HEADLESS"] = "1"
        if allowWrites { env["COMPANION_WRITE_OK"] = "1" } else { env.removeValue(forKey: "COMPANION_WRITE_OK") }
        return env
    }

    func ask(_ prompt: String, resume: String?, allowWrites: Bool) async throws -> ChatReply {
        let output = try await runClaude(path: claudePath, args: arguments(resume: resume), cwd: cwd,
                                         env: ClaudeCLI.environment(allowWrites: allowWrites, planeServer: planeServer), stdin: prompt, timeout: timeout)
        if output.timedOut { throw ChatError(description: "took longer than \(Int(timeout / 60)) minutes. Try a narrower question.") }
        return try Self.parse(output.out, stderr: output.err, status: output.status)
    }

    /// `--output-format json` gives one object: `result`, `session_id`, `is_error`.
    static func parse(_ data: Data, stderr: String, status: Int32) throws -> ChatReply {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ChatError(description: "Claude Code exited \(status)" + (detail.isEmpty ? "" : ": \(detail.prefix(300))"))
        }
        let text = json["result"] as? String ?? ""
        let session = json["session_id"] as? String ?? ""
        if json["is_error"] as? Bool == true {
            throw ChatError(description: text.isEmpty ? "Claude Code reported an error (\(json["subtype"] ?? "unknown"))" : text)
        }
        return ChatReply(text: text.isEmpty ? "(no answer)" : text, sessionId: session)
    }
}

struct ClaudeOutput: Sendable {
    let out: Data
    let err: String
    let status: Int32
    let timedOut: Bool
    let cancelled: Bool
}

/// Lets a caller stop a run that's under way (the Teams review's Cancel).
final class ClaudeRunHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var _cancelled = false

    var cancelled: Bool { lock.withLock { _cancelled } }

    func cancel() {
        lock.withLock {
            _cancelled = true
            if let p = process, p.isRunning { p.terminate() }
        }
    }

    fileprivate func attach(_ p: Process) -> Bool {
        lock.withLock {
            process = p
            return !_cancelled
        }
    }
}

/// Runs Claude Code once: `stdin` in, stdout and stderr out, killed after `timeout` or on cancel.
func runClaude(path: String, args: [String], cwd: String, env: [String: String], stdin: String,
               timeout: TimeInterval, handle: ClaudeRunHandle? = nil) async throws -> ClaudeOutput {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: cwd)
            p.environment = env
            let out = Pipe(), err = Pipe(), input = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = input
            do { try p.run() } catch {
                cont.resume(throwing: ChatError(description: "couldn't start Claude Code at \(path): \(error.localizedDescription)"))
                return
            }
            if let handle, !handle.attach(p) { p.terminate() }
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try? input.fileHandleForWriting.close()

            let timedOut = Flag()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if p.isRunning { timedOut.set(); p.terminate() }
            }
            // Read stderr alongside stdout so neither pipe fills up and stalls the process.
            let errData = Box()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                errData.data = err.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            group.wait()
            p.waitUntilExit()
            cont.resume(returning: ClaudeOutput(out: outData, err: String(decoding: errData.data, as: UTF8.self),
                                                status: p.terminationStatus, timedOut: timedOut.isSet,
                                                cancelled: handle?.cancelled ?? false))
        }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private final class Box: @unchecked Sendable {
    var data = Data()
}
