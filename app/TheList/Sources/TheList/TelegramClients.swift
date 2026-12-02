import Foundation
import TheListCore

// E13: the network side of Telegram. Protocols, so SelfTest can stand in fakes for Plane, the Bot
// API and Claude Code.

struct HTTPError: Error, CustomStringConvertible {
    let status: Int
    let what: String
    var description: String { "\(what) returned HTTP \(status)" }
}

// MARK: - Plane

protocol PlaneSource: Sendable {
    func me() async throws -> String
    func projects() async throws -> [PlaneProject]
    func members() async throws -> [PlaneMember]
    /// Issues updated at or after `since`, newest first.
    func issues(project: String, since: String) async throws -> [PlaneIssue]
    func comments(project: String, issue: String) async throws -> [PlaneComment]
    func activities(project: String, issue: String) async throws -> [PlaneActivity]
    func states(project: String) async throws -> [PlaneState]
}

struct PlaneHTTP: PlaneSource {
    let baseURL: String
    let workspace: String
    let token: String

    private var root: String {
        (baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL) + "/api/v1/workspaces/\(workspace)"
    }

    /// Plane allows about 60 requests a minute per API key, and the Plane MCP shares this key.
    static let gate = RateGate(interval: 1.2)

    private func get<T: Decodable>(_ path: String, as: T.Type, absolute: Bool = false) async throws -> T {
        let url = URL(string: absolute ? path : root + path)!
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue(token, forHTTPHeaderField: "X-API-Key")
        for attempt in 1...4 {
            await Self.gate.wait()
            let (data, response) = try await URLSession.shared.data(for: req)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status == 429, attempt < 4 {
                let wait = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60
                try await Task.sleep(for: .seconds(min(max(wait, 5), 120)))
                continue
            }
            guard status == 200 else { throw HTTPError(status: status, what: "Plane \(url.path)") }
            return try JSONDecoder().decode(T.self, from: data)
        }
        throw HTTPError(status: 429, what: "Plane \(url.path)")
    }

    /// Follows Plane's cursor pages until `keepGoing` says stop or there are no more.
    private func paged<T: Decodable>(_ path: String, perPage: Int = 100, keepGoing: ([T]) -> Bool = { _ in true }) async throws -> [T] {
        var all: [T] = []
        var cursor: String?
        let sep = path.contains("?") ? "&" : "?"
        repeat {
            let page = try await get("\(path)\(sep)per_page=\(perPage)" + (cursor.map { "&cursor=\($0)" } ?? ""), as: PlanePage<T>.self)
            all += page.results
            guard page.next_page_results == true, let next = page.next_cursor, keepGoing(page.results) else { break }
            cursor = next
        } while all.count < 5000
        return all
    }

    func me() async throws -> String {
        struct Me: Decodable { let id: String }
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        return try await get(base + "/api/v1/users/me/", as: Me.self, absolute: true).id
    }

    func projects() async throws -> [PlaneProject] { try await paged("/projects/") }

    func members() async throws -> [PlaneMember] { try await get("/members/", as: [PlaneMember].self) }

    func issues(project: String, since: String) async throws -> [PlaneIssue] {
        let all: [PlaneIssue] = try await paged("/projects/\(project)/issues/?order_by=-updated_at", perPage: 50) { page in
            // Newest first: once a page reaches back past `since`, there's nothing older to read.
            page.last.map { $0.updated_at >= since } ?? false
        }
        return all.filter { $0.updated_at >= since }
    }

    func comments(project: String, issue: String) async throws -> [PlaneComment] {
        try await paged("/projects/\(project)/issues/\(issue)/comments/")
    }

    func activities(project: String, issue: String) async throws -> [PlaneActivity] {
        try await paged("/projects/\(project)/issues/\(issue)/activities/")
    }

    func states(project: String) async throws -> [PlaneState] { try await paged("/projects/\(project)/states/") }
}

/// Spaces requests out: each `wait()` returns at least `interval` seconds after the previous one.
actor RateGate {
    private let interval: TimeInterval
    private var next = Date.distantPast

    init(interval: TimeInterval) { self.interval = interval }

    func wait() async {
        let now = Date()
        let at = max(now, next)
        next = at.addingTimeInterval(interval)
        if at > now { try? await Task.sleep(for: .seconds(at.timeIntervalSince(now))) }
    }
}

// MARK: - Telegram Bot API

struct TGButton: Equatable, Sendable {
    let text: String
    let data: String
}

protocol TelegramClient: Sendable {
    func getUpdates(offset: Int64, timeout: Int) async throws -> [TGUpdate]
    /// Sends `html` (Telegram HTML) or plain `text`. Returns the new message's id.
    func send(chat: Int64, html: String?, text: String?, buttons: [[TGButton]], silent: Bool, replyTo: Int64?) async throws -> Int64
    func edit(chat: Int64, message: Int64, html: String) async throws
    func answer(callback: String, text: String?) async throws
    func typing(chat: Int64) async
}

struct TelegramHTTP: TelegramClient {
    let token: String

    private func call<T: Decodable>(_ method: String, _ body: [String: Any], as: T.Type, timeout: TimeInterval = 30) async throws -> T {
        var req = URLRequest(url: URL(string: "https://api.telegram.org/bot\(token)/\(method)")!, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoded = try? JSONDecoder().decode(TGResponse<T>.self, from: data)
        guard status == 200, let decoded, decoded.ok, let result = decoded.result else {
            // Never put the token (it's in the URL) into an error message.
            throw HTTPError(status: status, what: "Telegram \(method)" + (decoded?.description.map { " (\($0))" } ?? ""))
        }
        return result
    }

    private struct Sent: Decodable { let message_id: Int64 }
    private struct Anything: Decodable {
        init(from decoder: Decoder) throws {}
    }

    func getUpdates(offset: Int64, timeout: Int) async throws -> [TGUpdate] {
        try await call("getUpdates", ["offset": offset, "timeout": timeout, "allowed_updates": ["message", "callback_query"]],
                       as: [TGUpdate].self, timeout: TimeInterval(timeout + 20))
    }

    func send(chat: Int64, html: String?, text: String?, buttons: [[TGButton]], silent: Bool, replyTo: Int64?) async throws -> Int64 {
        var body: [String: Any] = ["chat_id": chat, "text": html ?? text ?? "", "disable_notification": silent,
                                   "link_preview_options": ["is_disabled": true]]
        if html != nil { body["parse_mode"] = "HTML" }
        if let replyTo { body["reply_parameters"] = ["message_id": replyTo, "allow_sending_without_reply": true] }
        if !buttons.isEmpty {
            body["reply_markup"] = ["inline_keyboard": buttons.map { row in row.map { ["text": $0.text, "callback_data": $0.data] } }]
        }
        return try await call("sendMessage", body, as: Sent.self).message_id
    }

    func edit(chat: Int64, message: Int64, html: String) async throws {
        _ = try await call("editMessageText", ["chat_id": chat, "message_id": message, "text": html, "parse_mode": "HTML",
                                               "link_preview_options": ["is_disabled": true]], as: Anything.self)
    }

    func answer(callback: String, text: String?) async throws {
        var body: [String: Any] = ["callback_query_id": callback]
        if let text { body["text"] = text }
        _ = try await call("answerCallbackQuery", body, as: Bool.self)
    }

    func typing(chat: Int64) async {
        _ = try? await call("sendChatAction", ["chat_id": chat, "action": "typing"], as: Bool.self)
    }

    struct BotInfo: Decodable { let username: String }
    func me() async throws -> BotInfo { try await call("getMe", [:], as: BotInfo.self) }
}
