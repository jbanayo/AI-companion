// E13.2: the Telegram digest. What it lists, how it reads, and when it's due. Pure, for fixture-check.
import Foundation

/// Open Plane tasks plus anything due today or overdue, oldest first (then by title).
public func digestItems(_ items: [ItemView], today: String) -> [ItemView] {
    items.filter { !$0.done && ($0.meta["src"] == "plane" || isDueByToday($0, today: today)) }
        .sorted { a, b in
            let da = a.meta["added"] ?? "9999-99-99", db = b.meta["added"] ?? "9999-99-99"
            if da != db { return da < db }
            return a.title.localizedCompare(b.title) == .orderedAscending
        }
}

/// Telegram HTML needs only these three escaped.
public func telegramEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
}

public struct DigestRow: Equatable, Sendable {
    public let taskId: String
    /// Telegram HTML.
    public let text: String
}

public struct Digest: Equatable, Sendable {
    /// The one message that notifies: a count. Telegram HTML.
    public let header: String
    /// One silent message per task, each with its own Done button, so a reply to one is about that task.
    public let rows: [DigestRow]
    /// Tasks past `maxRows`, listed in one extra message with no buttons. Nil when they all fit.
    public let overflow: String?
}

/// "today", "1 day", "3 days" since `added`.
public func ageLabel(added: String?, today: String) -> String? {
    guard let added, let a = dayDate(added), let t = dayDate(today) else { return nil }
    let days = Calendar(identifier: .gregorian).dateComponents([.day], from: a, to: t).day ?? 0
    if days <= 0 { return "today" }
    return days == 1 ? "1 day" : "\(days) days"
}

/// One task as a digest line.
public func digestRowText(_ item: ItemView, today: String, reminder: Int) -> String {
    let title = telegramEscape(item.title)
    var line: String
    if let link = item.meta["link"], link.hasPrefix("http") {
        line = "<a href=\"\(telegramEscape(link))\">\(title)</a>"
    } else {
        line = "<b>\(title)</b>"
    }
    var bits: [String] = []
    if item.meta["src"] != "plane", let due = item.meta["due"], isValidDate(due) {
        bits.append(due < today ? "overdue (\(due))" : "due today")
    }
    if let age = ageLabel(added: item.meta["added"], today: today) { bits.append(age) }
    if reminder > 1 { bits.append("reminder #\(reminder)") }
    if !bits.isEmpty { line += "\n<i>\(bits.joined(separator: " · "))</i>" }
    if let note = item.meta["note"], !note.isEmpty {
        let short = note.count > 200 ? String(note.prefix(199)) + "…" : note
        line += "\n\(telegramEscape(short))"
    }
    return line
}

/// The digest for `items` (already from `digestItems`). `reminders` is task id → how many digests
/// have shown it before this one.
public func renderDigest(_ items: [ItemView], today: String, reminders: [String: Int], slot: String, maxRows: Int = 20) -> Digest? {
    let withIds = items.filter { $0.id != nil }
    guard !withIds.isEmpty else { return nil }
    let plane = withIds.filter { $0.meta["src"] == "plane" }.count
    let due = withIds.count - plane
    var parts: [String] = []
    if plane > 0 { parts.append(plane == 1 ? "1 Plane tag open" : "\(plane) Plane tags open") }
    if due > 0 { parts.append(due == 1 ? "1 task due" : "\(due) tasks due") }
    let greeting = slot < "12:00" ? "Morning" : "Afternoon"
    let header = "<b>\(greeting) digest</b> · \(parts.joined(separator: ", "))\nTap Done when it's handled, or reply to a task to ask about it."

    let shown = withIds.prefix(maxRows)
    let rows = shown.map { item in
        DigestRow(taskId: item.id!, text: digestRowText(item, today: today, reminder: (reminders[item.id!] ?? 0) + 1))
    }
    var overflow: String?
    if withIds.count > maxRows {
        let rest = withIds.dropFirst(maxRows).map { "• \(telegramEscape($0.title))" }
        overflow = "<b>\(rest.count) more</b>\n" + rest.joined(separator: "\n")
    }
    return Digest(header: header, rows: rows, overflow: overflow)
}

/// The digest slot to send now, or nil. It's the latest of `times` ("HH:mm", local) that has passed
/// today, on an allowed weekday (1 = Monday … 7 = Sunday), if it hasn't been sent today. So a Mac
/// that wakes at 11:00 sends the missed 9:00 once, and one that wakes at 17:00 sends only 16:30.
public func dueSlot(now: Date, times: [String], weekdays: [Int], lastSent: [String: String], calendar: Calendar = .current) -> String? {
    let c = calendar.dateComponents([.weekday, .hour, .minute], from: now)
    let isoWeekday = ((c.weekday! + 5) % 7) + 1 // Calendar: 1 = Sunday
    guard weekdays.contains(isoWeekday) else { return nil }
    let nowHM = String(format: "%02d:%02d", c.hour!, c.minute!)
    guard let slot = times.filter({ $0 <= nowHM }).max() else { return nil }
    let day = today(now, calendar: calendar)
    return lastSent[slot] == day ? nil : slot
}
