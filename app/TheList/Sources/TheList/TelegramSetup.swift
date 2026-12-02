import Foundation
import TheListCore

/// E13.4: the command-line side of Telegram.
///   TheList --telegram-setup          save the bot token, find your chat, write settings, set the baseline
///       [--plane-url URL] [--plane-workspace SLUG] [--plane-mcp NAME]   asked for when not given or saved
///   TheList --plane-scan --dry-run    list the tags a scan would file or resolve, without writing
///   TheList --plane-scan              scan now and file them
///   TheList --digest --dry-run        print the digest as it would go out
///   TheList --digest                  send it now
enum TelegramCLI {
    static let tokenDir = NSHomeDirectory() + "/.config/the-companion"
    static let tokenPath = tokenDir + "/telegram-token"
    static let defaultPlaneTokenPath = "~/.config/the-companion/plane-token"

    @MainActor
    static func run(_ args: [String]) async -> Int32 {
        let todoPath = ListStore.defaultTodoPath()
        if args.contains("--telegram-setup") { return await setup(todoPath: todoPath, args: args) }
        let companion = TelegramCompanion(todoPath: todoPath)
        companion.loadConfig()
        guard companion.configured else {
            print(companion.status ?? "Telegram isn't set up. Run TheList --telegram-setup first.")
            return 1
        }
        let dry = args.contains("--dry-run")
        if args.contains("--plane-scan") {
            do {
                let r = try await companion.scan(dryRun: dry)
                print(dry ? "Dry run, nothing written." : "Scanned and filed.")
                print("New tags (\(r.added.count)):")
                for t in r.added { print("  \(t.key)  \(t.ref) \(t.issueName) — \(t.kind.rawValue), at \(t.at)\(t.snippet.isEmpty ? "" : ": \(t.snippet)")") }
                print("Resolved (\(r.resolved.count)):")
                for (key, why) in r.resolved { print("  \(key)  \(why)") }
                print("Skipped (mine, or before setup): \(r.skipped.count)")
                return 0
            } catch {
                print("Scan failed: \(error)")
                return 1
            }
        }
        if args.contains("--digest") {
            if dry {
                guard let d = companion.previewDigest() else {
                    print("Nothing to send: no open Plane tags and nothing due today.")
                    return 0
                }
                print(d.header + "\n")
                for row in d.rows { print("[\(row.taskId)] \(row.text)\n") }
                if let o = d.overflow { print(o) }
            } else {
                await companion.sendDigest(manual: true)
                print("Sent.")
            }
            return 0
        }
        print("Unknown Telegram command.")
        return 2
    }

    @MainActor
    static func setup(todoPath: String, args: [String]) async -> Int32 {
        print("The Companion · Telegram setup\n")
        let settingsPath = TheListCore.settingsPath(forTodoPath: todoPath)
        let existing = (FileManager.default.contents(atPath: settingsPath))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        var plane = existing?["plane"] as? [String: Any] ?? [:]

        // Plane: from the flags, else what's saved, else ask.
        func flag(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        func ask(_ question: String) -> String {
            print(question, terminator: " ")
            return (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var baseUrl = flag("--plane-url") ?? plane["baseUrl"] as? String ?? ""
        if baseUrl.isEmpty { baseUrl = ask("Plane URL (https://app.plane.so, or your own server):") }
        while baseUrl.hasSuffix("/") { baseUrl.removeLast() }
        var workspace = flag("--plane-workspace") ?? plane["workspace"] as? String ?? ""
        if workspace.isEmpty { workspace = ask("Plane workspace slug (the part after the URL):") }
        guard !baseUrl.isEmpty, !workspace.isEmpty else {
            print("Plane needs a URL and a workspace.")
            return 1
        }
        let planeTokenSetting = plane["tokenPath"] as? String ?? defaultPlaneTokenPath
        let planeTokenPath = planeTokenSetting.hasPrefix("~/") ? NSHomeDirectory() + planeTokenSetting.dropFirst(1) : planeTokenSetting
        var planeToken = (try? String(contentsOfFile: planeTokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if planeToken.isEmpty {
            guard let raw = getpass("Paste your Plane API token (Profile settings › API tokens; hidden): ") else { return 1 }
            planeToken = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !planeToken.isEmpty else {
                print("No Plane token given.")
                return 1
            }
            do {
                try FileManager.default.createDirectory(atPath: (planeTokenPath as NSString).deletingLastPathComponent,
                                                        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                FileManager.default.createFile(atPath: planeTokenPath, contents: Data((planeToken + "\n").utf8), attributes: [.posixPermissions: 0o600])
            } catch {
                print("Couldn't save the Plane token: \(error)")
                return 1
            }
        } else {
            print("Using the Plane token in \(planeTokenSetting).")
        }
        // A token already saved at tokenPath is reused; otherwise ask for it.
        var token = (try? String(contentsOfFile: tokenPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if token.isEmpty {
            guard let raw = getpass("Paste the bot token from @BotFather (hidden): ") else { return 1 }
            token = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            print("Using the token in \(tokenPath).")
        }
        guard !token.isEmpty else {
            print("No token given.")
            return 1
        }
        let bot = TelegramHTTP(token: token)
        let username: String
        do { username = try await bot.me().username } catch {
            print("Telegram didn't accept that token: \(error)")
            return 1
        }
        print("Bot: @\(username)")

        // Find your chat from the latest message sent to the bot.
        var found: TGMessage?
        var lastUpdate: Int64 = -1
        for attempt in 1...3 {
            if let updates = try? await bot.getUpdates(offset: 0, timeout: 0) {
                lastUpdate = updates.map(\.update_id).max() ?? lastUpdate
                found = updates.compactMap(\.message).last { $0.from != nil }
            }
            if found != nil { break }
            guard attempt < 3 else { break }
            print("Send /start to @\(username) in Telegram, then press Enter.")
            _ = readLine()
        }
        guard let msg = found, let from = msg.from else {
            print("No message reached the bot. Send it /start and run setup again.")
            return 1
        }

        let userId: String
        do { userId = try await PlaneHTTP(baseURL: baseUrl, workspace: workspace, token: planeToken).me() } catch {
            print("Plane didn't answer: \(error)")
            return 1
        }

        do {
            try FileManager.default.createDirectory(atPath: tokenDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            FileManager.default.createFile(atPath: tokenPath, contents: Data((token + "\n").utf8), attributes: [.posixPermissions: 0o600])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenPath)

            var telegram = existing?["telegram"] as? [String: Any] ?? [:]
            telegram["enabled"] = true
            telegram["chatId"] = msg.chat.id
            telegram["userId"] = from.id
            telegram["tokenPath"] = "~/.config/the-companion/telegram-token"
            if telegram["times"] == nil { telegram["times"] = ["09:00", "16:30"] }
            if telegram["weekdays"] == nil { telegram["weekdays"] = [1, 2, 3, 4, 5] }
            if telegram["model"] == nil { telegram["model"] = "claude-sonnet-5-5" }
            if telegram["claudePath"] == nil { telegram["claudePath"] = "~/.local/bin/claude" }
            // The folder chat runs in: its CLAUDE.md and files are what Claude can read. Change it in settings.json.
            if telegram["chatCwd"] == nil { telegram["chatCwd"] = "~" }
            plane["userId"] = userId
            plane["baseUrl"] = baseUrl
            plane["workspace"] = workspace
            plane["tokenPath"] = planeTokenSetting
            if let server = flag("--plane-mcp") { plane["mcpServer"] = server } else if plane["mcpServer"] == nil { plane["mcpServer"] = "plane" }
            try mergeSettings(["telegram": telegram, "plane": plane], path: settingsPath)

            let statePath = companionStatePath(forTodoPath: todoPath)
            var state = readCompanionState(path: statePath)
            if state.setupAt == nil { state.setupAt = planeTimestamp(Date()) }
            state.telegramOffset = max(state.telegramOffset, lastUpdate + 1)
            try writeCompanionState(state, path: statePath)
        } catch {
            print("Couldn't save: \(error)")
            return 1
        }

        _ = try? await bot.send(chat: msg.chat.id, html: nil, text: """
        Connected to The Companion. Plane tags arrive here at 09:00 and 16:30 on weekdays. \
        Reply to a task or write anything to ask about it. /list sends the digest now.
        """, buttons: [], silent: false, replyTo: nil)
        print("""

        Saved. Chat \(msg.chat.id), Plane user \(userId).
        Next: restart The Companion (./build-app.sh --install), or run
          TheList --plane-scan --dry-run   to see what the first scan will file.
        """)
        return 0
    }
}
