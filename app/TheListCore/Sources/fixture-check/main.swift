// Runs spec/fixtures/ (parse + write) and the file-safety checks against TheListCore.
// Usage: swift run fixture-check [path/to/spec]    Exit code 1 if anything fails.
import Foundation
import TheListCore

let specDir: URL = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : URL(fileURLWithPath: #filePath) // app/TheListCore/Sources/fixture-check/main.swift
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("spec")
let projectDir = specDir.deletingLastPathComponent()

var passed = 0
var failed = 0

func check(_ name: String, _ body: () throws -> String?) {
    do {
        if let problem = try body() {
            failed += 1
            print("  FAIL \(name)\n\(problem.split(separator: "\n", omittingEmptySubsequences: false).map { "       \($0)" }.joined(separator: "\n"))")
        } else {
            passed += 1
            print("  PASS \(name)")
        }
    } catch {
        failed += 1
        print("  FAIL \(name): threw \(error)")
    }
}

func cases(_ kind: String) -> [URL] {
    let dir = specDir.appendingPathComponent("fixtures").appendingPathComponent(kind)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { !$0.hasPrefix(".") }.sorted().map { dir.appendingPathComponent($0) }
}

func bytes(_ url: URL) throws -> [UInt8] { [UInt8](try Data(contentsOf: url)) }

func orNull(_ s: String?) -> Any {
    if let s { return s }
    return NSNull()
}

func normalizedJSON(_ object: Any) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: object))
}

func pretty(_ object: Any) -> String {
    let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\(object)"
}

func visible(_ b: [UInt8]) -> String {
    String(decoding: b, as: UTF8.self).replacingOccurrences(of: "\r", with: "\\r")
}

// MARK: - Parse fixtures

print("Parse fixtures:")
for dir in cases("parse") {
    let raw = try bytes(dir.appendingPathComponent("input.md"))
    check("parse \(dir.lastPathComponent)") {
        let doc = parseDocument(raw)
        let (headings, items) = deriveViews(doc)
        let actual: [String: Any] = [
            "lineEnding": doc.lineEnding.rawValue,
            "finalNewline": doc.finalNewline,
            "bom": doc.bom,
            "headings": headings.map { ["line": $0.line, "raw": $0.raw, "section": orNull($0.section?.rawValue)] },
            "items": items.map {
                [
                    "line": $0.line, "section": orNull($0.section?.rawValue), "priority": $0.priority.rawValue,
                    "done": $0.done, "title": $0.title, "id": orNull($0.id), "meta": $0.meta, "body": $0.body,
                ] as [String: Any]
            },
        ]
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("expected.json")))
        let got = try normalizedJSON(actual)
        if (got as! NSDictionary).isEqual(expected) { return nil }
        return "expected:\n\(pretty(expected))\ngot:\n\(pretty(got))"
    }
    check("round-trip \(dir.lastPathComponent)") {
        let out = serialize(parseDocument(raw))
        return out == raw ? nil : "serialize(parse(x)) != x\nexpected: \(visible(raw))\ngot:      \(visible(out))"
    }
}

// MARK: - Write fixtures

func change(_ fields: [String: Any], _ key: String) -> FieldChange {
    guard let value = fields[key] else { return .keep }
    if value is NSNull { return .remove }
    return .set(value as! String)
}

print("Write fixtures:")
for dir in cases("write") {
    check("write \(dir.lastPathComponent)") {
        let input = try bytes(dir.appendingPathComponent("input.md"))
        let spec = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("ops.json"))) as! [String: Any]
        let ids = spec["idSequence"] as! [String]
        var next = 0
        var exhausted = false
        let nextId: () -> String = {
            guard next < ids.count else {
                exhausted = true
                return "t_exhausted_\(next)"
            }
            defer { next += 1 }
            return ids[next]
        }

        let doc = parseDocument(input)
        for op in spec["ops"] as! [[String: Any]] {
            assignMissingIds(doc, idGen: nextId) // spec §3.2: every operation runs this first
            let id = op["id"] as? String ?? ""
            switch op["op"] as! String {
            case "assignMissingIds":
                break
            case "add":
                let item = op["item"] as! [String: Any]
                addTodo(doc, AddInput(
                    title: item["title"] as! String,
                    priority: (item["priority"] as? String).flatMap(Priority.init(rawValue:)),
                    due: item["due"] as? String, project: item["project"] as? String, group: item["group"] as? String,
                    src: item["src"] as? String,
                    link: item["link"] as? String, note: item["note"] as? String, added: item["added"] as? String
                ), idGen: nextId)
            case "complete":
                guard completeTodo(doc, id: id, date: op["date"] as! String) != nil else { return "complete: no item \(id)" }
            case "reopen":
                let priority = (op["priority"] as? String).flatMap(Priority.init(rawValue:)) ?? .p2
                guard reopenTodo(doc, id: id, priority: priority) != nil else { return "reopen: no item \(id)" }
            case "update":
                let f = op["fields"] as! [String: Any]
                let fields = UpdateFields(
                    title: f["title"] as? String,
                    priority: (f["priority"] as? String).flatMap(Priority.init(rawValue:)),
                    due: change(f, "due"), project: change(f, "project"), group: change(f, "group"),
                    link: change(f, "link"), note: change(f, "note")
                )
                guard updateTodo(doc, id: id, fields) != nil else { return "update: no item \(id)" }
            case "remove":
                guard removeTodo(doc, id: id) else { return "remove: no item \(id)" }
            case let other:
                return "unknown op \(other)"
            }
        }
        if exhausted { return "idSequence exhausted — the fixture needs more ids" }

        let out = serialize(doc)
        let expected = try bytes(dir.appendingPathComponent("expected.md"))
        return out == expected ? nil : "expected:\n\(visible(expected))\ngot:\n\(visible(out))"
    }
}

// MARK: - File safety (spec §3.5)

func tempTodoPath() throws -> String {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("the-list-swift-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("TODO.md").path
}

func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }
func read(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
func entries(nextTo path: String) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path).sorted()
}
func mtime(_ path: String) throws -> Date {
    try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as! Date
}
func itemTitles(_ path: String) throws -> [String] {
    deriveViews(try readTodoFile(at: path)).items.map(\.title)
}

print("File safety:")

check("atomic write leaves only the target file, with the new content") {
    let path = try tempTodoPath()
    try write(path, "version 1\n")
    try writeFileAtomic(path, Array("version 2\n".utf8))
    if try read(path) != "version 2\n" { return "content not replaced" }
    let names = try entries(nextTo: path)
    return names == ["TODO.md"] ? nil : "leftover files: \(names)"
}

check("withTodoFile releases its lock") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n")
    try withTodoFile(at: path) { addTodo($0, AddInput(title: "One", added: "2026-09-27")) }
    let names = try entries(nextTo: path)
    return names.contains { $0.hasSuffix(".lock") } ? "lock left behind: \(names)" : nil
}

check("a no-op mutation doesn't rewrite the file") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Existing {id:t_a}\n")
    let before = try mtime(path)
    usleep(20_000)
    try withTodoFile(at: path) { _ in }
    return try mtime(path) == before ? nil : "file was rewritten"
}

check("a real change is written") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n")
    let before = try mtime(path)
    usleep(20_000)
    try withTodoFile(at: path) { addTodo($0, AddInput(title: "New", added: "2026-09-27")) }
    return try mtime(path) != before ? nil : "file was not written"
}

check("a stale lock (older than 5 s) is cleared") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n")
    let lock = path + ".lock"
    try write(lock, "")
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: lock)
    try withTodoFile(at: path) { addTodo($0, AddInput(title: "After stale lock", added: "2026-09-27")) }
    return try itemTitles(path) == ["After stale lock"] ? nil : "add did not land"
}

check("10 concurrent in-process writers all land") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n")
    let errors = NSMutableArray()
    DispatchQueue.concurrentPerform(iterations: 10) { i in
        do {
            try withTodoFile(at: path) { addTodo($0, AddInput(title: "Task \(i)", added: "2026-09-27")) }
        } catch {
            errors.add("\(error)")
        }
    }
    if errors.count > 0 { return "errors: \(errors)" }
    let titles = try itemTitles(path)
    let want = Set((0..<10).map { "Task \($0)" })
    return Set(titles) == want && titles.count == 10 ? nil : "got \(titles)"
}

check("Swift and the TypeScript server writing at once lose nothing") {
    let ioJS = projectDir.appendingPathComponent("mcp/dist/io.js").path
    guard FileManager.default.fileExists(atPath: ioJS) else { return "mcp/dist is missing — run `npm run build` in mcp/" }
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n")
    let n = 30

    let node = Process()
    node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    node.arguments = ["node", "--input-type=module", "-e", """
        const { withTodoFile } = await import(process.env.IO_JS);
        const { addTodo } = await import(process.env.OPS_JS);
        for (let i = 0; i < \(n); i++) {
          await withTodoFile(process.env.TODO_PATH, (doc) => addTodo(doc, { title: `node ${i}`, added: '2026-09-27' }));
          await new Promise((r) => setTimeout(r, 3));
        }
        """]
    var env = ProcessInfo.processInfo.environment
    env["IO_JS"] = ioJS
    env["OPS_JS"] = projectDir.appendingPathComponent("mcp/dist/ops.js").path
    env["TODO_PATH"] = path
    node.environment = env
    try node.run()

    // Start once node is actually writing, so the two really overlap.
    let deadline = Date().addingTimeInterval(10)
    while try itemTitles(path).isEmpty {
        if Date() > deadline { node.terminate(); return "node never wrote anything" }
        usleep(2_000)
    }
    for i in 0..<n {
        try withTodoFile(at: path) { addTodo($0, AddInput(title: "swift \(i)", added: "2026-09-27")) }
        usleep(3_000)
    }
    node.waitUntilExit()
    guard node.terminationStatus == 0 else { return "node exited with \(node.terminationStatus)" }

    let titles = try itemTitles(path)
    let want = Set((0..<n).map { "node \($0)" } + (0..<n).map { "swift \($0)" })
    guard Set(titles) == want, titles.count == 2 * n else {
        return "expected \(2 * n) distinct items, got \(titles.count): missing \(want.subtracting(titles).sorted())"
    }
    let origins = titles.map { $0.hasPrefix("node") }
    let switches = zip(origins, origins.dropFirst()).filter { $0 != $1 }.count
    return switches >= 2 ? nil : "writers didn't interleave (\(switches) switches) — the test proved nothing, retune timings"
}

// MARK: - List logic (E4.3, E4.4 badge)

func doc(_ text: String) -> Document { parseDocument(Array(text.utf8)) }
let monday = "2026-09-28" // a Monday

print("List logic:")

check("groups, effective priority, sort order, badge") {
    let d = doc("""
    # Todo

    ## P0 — Now
    - [ ] Urgent thing {id:t_1}

    ## P1 — This week
    - [ ] Overdue review {id:t_2 due:2026-09-26}
    - [ ] Due today {id:t_3 due:2026-09-28}
    - [ ] Friday send {id:t_4 due:2026-10-02}
    - [x] Done early {id:t_5 done:2026-09-27}

    ## P2 — Soon
    - [ ] Bad date {id:t_6 due:next-week}
    - [ ] Alpha {id:t_7}

    ## P3 — Someday

    ## Done
    - [ ] Unticked by hand {id:t_8}
    - [x] Old {id:t_9 done:2026-09-20}

    """)
    let s = makeSnapshot(d, today: monday)
    let got = s.groups.map { "\($0.title): \($0.items.compactMap(\.id))" }
    let want = ["Now: [\"t_2\", \"t_3\", \"t_1\"]", "This week: [\"t_4\"]", "Soon: [\"t_7\", \"t_6\", \"t_8\"]", "Someday: []"]
    if got != want { return "groups:\n  want \(want)\n  got  \(got)" }
    if s.done.compactMap(\.id) != ["t_5", "t_9"] { return "done: \(s.done.compactMap(\.id))" }
    return s.badge == Badge(count: 4, alert: true) ? nil : "badge: \(s.badge)"
}

check("due today counts toward the badge and sets the alert; due tomorrow doesn't; empty list is empty") {
    let s = makeSnapshot(doc("# Todo\n\n## P2 — Soon\n- [ ] x {id:t_1 due:2026-09-28}\n"), today: monday)
    if s.badge != Badge(count: 1, alert: true) { return "badge: \(s.badge)" }
    let t = makeSnapshot(doc("# Todo\n\n## P1 — This week\n- [ ] x {id:t_1 due:2026-09-29}\n"), today: monday)
    if t.badge != Badge(count: 1, alert: false) { return "tomorrow badge: \(t.badge)" }
    let e = makeSnapshot(doc(""), today: monday)
    return e.isEmpty && e.badge == Badge(count: 0, alert: false) && e.groups.count == 4 ? nil : "empty: \(e)"
}

check("relative due labels") {
    let posix = Locale(identifier: "en_US_POSIX")
    let cases: [(String?, String?)] = [
        ("2026-09-28", "Today"), ("2026-09-29", "Tomorrow"), ("2026-09-30", "Wed"), ("2026-10-04", "Sun"),
        ("2026-10-05", "Oct 5"), ("2026-09-27", "Overdue 1d"), ("2026-09-26", "Overdue 2d"),
        ("2027-01-03", "Jan 3, 2027"), ("next-week", "next-week"), ("2026-02-30", "2026-02-30"), (nil, nil),
    ]
    let wrong = cases.compactMap { due, want -> String? in
        let got = relativeDueLabel(due, today: monday, locale: posix)
        return got == want ? nil : "\(due ?? "nil"): want \(want ?? "nil"), got \(got ?? "nil")"
    }
    return wrong.isEmpty ? nil : wrong.joined(separator: "\n")
}

check("click targets (PRD §6.5)") {
    let todo = "/Users/me/AI Companion/data/TODO.md"
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let cases: [(String, String)] = [
        ("{id:t_1 link:https://github.com/x/pull/42}", "https://github.com/x/pull/42"),
        ("{id:t_1 link:vscode://file/Users/me/a.md:12}", "vscode://file/Users/me/a.md:12"),
        ("{id:t_1 link:thelist://session/abc}", "thelist://session/abc"),
        ("{id:t_1 link:/Users/me/Desktop/file.pdf}", "file:///Users/me/Desktop/file.pdf"),
        ("{id:t_1 link:\"~/Documents/x.md\"}", URL(fileURLWithPath: home + "/Documents/x.md").absoluteString),
        ("{id:t_1 link:\"vscode://file/Users/me/My Docs/a.md\"}", "vscode://file/Users/me/My%20Docs/a.md"),
        ("{id:t_1}", "vscode://file/Users/me/AI%20Companion/data/TODO.md:4"),
        ("{id:t_1 link:\"not a link\"}", "vscode://file/Users/me/AI%20Companion/data/TODO.md:4"),
    ]
    let wrong = cases.compactMap { block, want -> String? in
        let item = deriveViews(doc("# Todo\n\n## P2 — Soon\n- [ ] Task \(block)\n")).items[0]
        let got = clickTarget(for: item, todoPath: todo).absoluteString
        return got == want ? nil : "\(block): want \(want), got \(got)"
    }
    return wrong.isEmpty ? nil : wrong.joined(separator: "\n")
}

check("link kinds, and the file behind each for Show in Finder") {
    let todo = "/Users/me/AI Companion/data/TODO.md"
    let cases: [(String, String, String?)] = [ // metadata block, kind, file path
        ("{id:t_1 link:https://github.com/x/pull/42}", "web", nil),
        ("{id:t_1 link:HTTP://example.com}", "web", nil),
        ("{id:t_1 link:vscode://file/Users/me/a.md:12}", "vscodeFile", "/Users/me/a.md"),
        ("{id:t_1 link:vscode://file/Users/me/My%20Docs/a.md:12:3}", "vscodeFile", "/Users/me/My Docs/a.md"),
        ("{id:t_1 link:vscode://file/Users/me/plain.md}", "vscodeFile", "/Users/me/plain.md"),
        ("{id:t_1 link:\"/Users/me/Desk top/f.pdf\"}", "file", "/Users/me/Desk top/f.pdf"),
        ("{id:t_1 link:thelist://session/abc}", "other", nil),
        ("{id:t_1 link:vscode://extension/foo}", "other", nil),
        ("{id:t_1}", "todoLine", nil),
    ]
    let wrong = cases.compactMap { block, kind, path -> String? in
        let item = deriveViews(doc("# Todo\n\n## P2 — Soon\n- [ ] Task \(block)\n")).items[0]
        let t = linkTarget(for: item, todoPath: todo)
        let gotKind = switch t {
        case .web: "web"
        case .vscodeFile: "vscodeFile"
        case .file: "file"
        case .other: "other"
        case .todoLine: "todoLine"
        }
        return gotKind == kind && t.filePath == path ? nil : "\(block): want \(kind) \(path ?? "nil"), got \(gotKind) \(t.filePath ?? "nil")"
    }
    return wrong.isEmpty ? nil : wrong.joined(separator: "\n")
}

check("formatted days") {
    let posix = Locale(identifier: "en_US_POSIX")
    let got = [formattedDay("2026-09-26", today: monday, locale: posix), formattedDay("2027-01-03", today: monday, locale: posix),
               formattedDay("soon", today: monday, locale: posix)]
    return got == ["Sat, Sep 26", "Sun, Jan 3, 2027", "soon"] ? nil : "got \(got)"
}

// MARK: - File watcher (E4.4)

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [[UInt8]?] = []
    private let signal = DispatchSemaphore(value: 0)

    func record(_ bytes: [UInt8]?) {
        lock.lock(); events.append(bytes); lock.unlock()
        signal.signal()
    }

    /// The next event and how long it took, or nil on timeout.
    func next(within timeout: TimeInterval) -> (bytes: [UInt8]?, after: TimeInterval)? {
        let start = Date()
        guard signal.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return (events.removeFirst(), Date().timeIntervalSince(start))
    }
}

print("File watcher:")

check("notices every kind of outside change within 1 s, and ignores non-changes") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n")
    let recorder = Recorder()
    let watcher = TodoFileWatcher(path: path) { recorder.record($0) }
    watcher.start()
    defer { watcher.stop() }
    usleep(200_000) // let the stream settle

    var problems: [String] = []
    func expectChange(_ what: String, _ act: () throws -> Void) throws {
        let startedAt = Date()
        try act()
        let actedFor = Date().timeIntervalSince(startedAt)
        guard let event = recorder.next(within: 1.0) else { problems.append("\(what): no event within 1 s"); return }
        let onDisk = try? bytes(URL(fileURLWithPath: path))
        if event.bytes != onDisk { problems.append("\(what): event bytes don't match the file") }
        print("       \(what): noticed \(Int((event.after + actedFor) * 1000)) ms after the write started")
        usleep(300_000)
        while recorder.next(within: 0) != nil {} // drain duplicates from the same write
    }

    try expectChange("atomic rename (the MCP server's write)") {
        _ = try withTodoFile(at: path) { addTodo($0, AddInput(title: "Renamed in", added: "2026-09-27")) }
    }
    try expectChange("in-place rewrite (an editor's save)") {
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try fh.truncate(atOffset: 0)
        try fh.write(contentsOf: Data("# Todo\n\n## P2 — Soon\n- [ ] Typed by hand\n".utf8))
        try fh.close()
    }
    let ioJS = projectDir.appendingPathComponent("mcp/dist/io.js").path
    if FileManager.default.fileExists(atPath: ioJS) {
        try expectChange("the real TypeScript server") {
            let node = Process()
            node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            node.arguments = ["node", "--input-type=module", "-e", """
                const { withTodoFile } = await import(process.env.IO_JS);
                const { addTodo } = await import(process.env.OPS_JS);
                await withTodoFile(process.env.TODO_PATH, (doc) => addTodo(doc, { title: 'From node', added: '2026-09-27' }));
                """]
            var env = ProcessInfo.processInfo.environment
            env["IO_JS"] = ioJS
            env["OPS_JS"] = projectDir.appendingPathComponent("mcp/dist/ops.js").path
            env["TODO_PATH"] = path
            node.environment = env
            try node.run()
            node.waitUntilExit()
        }
    } else {
        problems.append("mcp/dist is missing — run `npm run build` in mcp/")
    }

    // Non-changes: a no-op write (takes and drops the lock), and a stray file in the folder.
    try withTodoFile(at: path) { _ in }
    try write(URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(".scratch.tmp").path, "x")
    if let spurious = recorder.next(within: 0.6) {
        problems.append("fired for a non-change (\(spurious.bytes?.count ?? -1) bytes)")
    }

    try expectChange("deleted") { try FileManager.default.removeItem(atPath: path) }
    return problems.isEmpty ? nil : problems.joined(separator: "\n")
}

// MARK: - Archive (E7.2, spec §3.6)

print("Archive:")

let archiveTodo = """
# Todo

## P1 — This week
- [ ] Still open, old due {id:t_open due:2026-08-01}
- [x] Ticked under P1, old {id:t_p1 done:2026-08-20}

## Done
- [x] Done 15 days ago {id:t_15 done:2026-09-13}
  with a body line
- [x] Done 14 days ago {id:t_14 done:2026-09-14}
- [x] Done yesterday {id:t_1 done:2026-09-27}
- [x] Bad date {id:t_bad done:sometime}
- [x] No done date {id:t_none}
* [X] Hand   formatted {done:2026-07-31   id:t_hand}

"""
let archiveTodoAfter = """
# Todo

## P1 — This week
- [ ] Still open, old due {id:t_open due:2026-08-01}

## Done
- [x] Done 14 days ago {id:t_14 done:2026-09-14}
- [x] Done yesterday {id:t_1 done:2026-09-27}
- [x] Bad date {id:t_bad done:sometime}
- [x] No done date {id:t_none}

"""
let sept15 = "- [x] Done 15 days ago {id:t_15 done:2026-09-13}\n  with a body line\n"

func archiveSetup(_ todo: String = archiveTodo) throws -> (todo: String, dir: String) {
    let todo_ = try tempTodoPath()
    try write(todo_, todo)
    return (todo_, URL(fileURLWithPath: todo_).deletingLastPathComponent().appendingPathComponent("archive").path)
}
func archived(_ dir: String, _ month: String) throws -> String? {
    let path = "\(dir)/\(month).md"
    return FileManager.default.fileExists(atPath: path) ? try read(path) : nil
}
func diff(_ what: String, _ want: String?, _ got: String?) -> String? {
    want == got ? nil : "\(what):\n  want \(String(reflecting: want))\n  got  \(String(reflecting: got))"
}

check("moves ticked items done more than 14 days ago, one file per month") {
    let (todo, dir) = try archiveSetup()
    let r = try archiveOldDone(todoPath: todo, archiveDir: dir, today: monday)
    let problems = [
        diff("moved ids", "[\"t_p1\", \"t_15\", \"t_hand\"]", "\(r.movedIds)"),
        diff("files", "[\"2026-07.md\", \"2026-08.md\", \"2026-09.md\"]", "\(r.filesWritten.map { URL(fileURLWithPath: $0).lastPathComponent })"),
        diff("TODO.md", archiveTodoAfter, try read(todo)),
        diff("2026-07", "# Archive — 2026-07\n\n* [X] Hand   formatted {done:2026-07-31   id:t_hand}\n", try archived(dir, "2026-07")),
        diff("2026-08", "# Archive — 2026-08\n\n- [x] Ticked under P1, old {id:t_p1 done:2026-08-20}\n", try archived(dir, "2026-08")),
        diff("2026-09", "# Archive — 2026-09\n\n" + sept15, try archived(dir, "2026-09")),
    ].compactMap { $0 }
    return problems.isEmpty ? nil : problems.joined(separator: "\n")
}

check("running again moves nothing and touches no file") {
    let (todo, dir) = try archiveSetup()
    try archiveOldDone(todoPath: todo, archiveDir: dir, today: monday)
    let before = try [todo, "\(dir)/2026-09.md"].map(mtime)
    usleep(20_000)
    let r = try archiveOldDone(todoPath: todo, archiveDir: dir, today: monday)
    if !r.movedIds.isEmpty || !r.filesWritten.isEmpty { return "second run: \(r)" }
    return try [todo, "\(dir)/2026-09.md"].map(mtime) == before ? nil : "a file was rewritten"
}

check("nothing old enough: no archive folder, TODO.md untouched") {
    let (todo, dir) = try archiveSetup("# Todo\n\n## Done\n- [x] Recent {id:t_r done:2026-09-27}\n")
    let before = try mtime(todo)
    usleep(20_000)
    try archiveOldDone(todoPath: todo, archiveDir: dir, today: monday)
    if FileManager.default.fileExists(atPath: dir) { return "archive folder was created" }
    return try mtime(todo) == before ? nil : "TODO.md was rewritten"
}

check("after a crash between the two writes, the item isn't archived twice") {
    let (todo, dir) = try archiveSetup()
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let alreadyArchived = "# Archive — 2026-09\n\n" + sept15
    try write("\(dir)/2026-09.md", alreadyArchived)
    try archiveOldDone(todoPath: todo, archiveDir: dir, today: monday)
    if let problem = diff("2026-09", alreadyArchived, try archived(dir, "2026-09")) { return problem }
    return try read(todo).contains("t_15") ? "t_15 is still in TODO.md" : nil
}

check("appends to an existing archive, adding a missing final newline") {
    let (todo, dir) = try archiveSetup()
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try write("\(dir)/2026-09.md", "# Archive — 2026-09\n\n- [x] Earlier {id:t_e done:2026-09-01}")
    try archiveOldDone(todoPath: todo, archiveDir: dir, today: monday)
    return diff("2026-09", "# Archive — 2026-09\n\n- [x] Earlier {id:t_e done:2026-09-01}\n" + sept15, try archived(dir, "2026-09"))
}

check("keeps a CRLF archive CRLF, with no stray blank line") {
    let (todo, dir) = try archiveSetup()
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try write("\(dir)/2026-09.md", "# Archive — 2026-09\r\n\r\n- [x] Earlier {id:t_e done:2026-09-01}\r\n")
    try archiveOldDone(todoPath: todo, archiveDir: dir, today: monday)
    return diff(
        "2026-09",
        "# Archive — 2026-09\r\n\r\n- [x] Earlier {id:t_e done:2026-09-01}\r\n- [x] Done 15 days ago {id:t_15 done:2026-09-13}\r\n  with a body line\r\n",
        try archived(dir, "2026-09")
    )
}

check("the window is configurable") {
    let (todo, dir) = try archiveSetup()
    let r = try archiveOldDone(todoPath: todo, archiveDir: dir, afterDays: 0, today: monday)
    return diff("moved ids", "[\"t_p1\", \"t_15\", \"t_14\", \"t_1\", \"t_hand\"]", "\(r.movedIds)")
}

// MARK: - Actions (E5)

print("Actions:")

func ref(_ path: String, title: String) throws -> ItemRef {
    ItemRef(deriveViews(try readTodoFile(at: path)).items.first { $0.title == title }!)
}

check("tick moves the item to the top of Done; untick puts it back") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P1 — This week\n- [ ] Task A {id:t_a}\n- [ ] Task B {id:t_b}\n\n## Done\n- [x] Old {id:t_o done:2026-09-01}\n")
    guard try completeItem(todoPath: path, ref(path, title: "Task A"), today: monday) == .done else { return "complete refused" }
    if let d = diff("after tick", "# Todo\n\n## P1 — This week\n- [ ] Task B {id:t_b}\n\n## Done\n- [x] Task A {id:t_a done:2026-09-28}\n- [x] Old {id:t_o done:2026-09-01}\n", try read(path)) { return d }
    guard try reopenItem(todoPath: path, ref(path, title: "Task A"), priority: .p1) == .done else { return "reopen refused" }
    return diff("after untick", "# Todo\n\n## P1 — This week\n- [ ] Task B {id:t_b}\n- [ ] Task A {id:t_a}\n\n## Done\n- [x] Old {id:t_o done:2026-09-01}\n", try read(path))
}

check("a hand-typed item (no id yet) is found by line and title") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Typed by hand\n")
    let r = try ref(path, title: "Typed by hand")
    if r.id != nil { return "expected no id before the write" }
    guard try completeItem(todoPath: path, r, today: monday) == .done else { return "complete refused" }
    let item = deriveViews(try readTodoFile(at: path)).items.first!
    return item.done && item.id != nil && item.meta["done"] == monday ? nil : "got \(item)"
}

check("a stale ref is refused and the item left alone") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Typed by hand\n")
    let stale = try ref(path, title: "Typed by hand")
    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Someone added this first\n- [ ] Typed by hand\n") // line moved
    if try completeItem(todoPath: path, stale, today: monday) != .listChanged { return "hand-typed: expected listChanged" }
    if deriveViews(try readTodoFile(at: path)).items.contains(where: \.done) { return "hand-typed: something got ticked" }

    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Gone soon {id:t_g}\n")
    let gone = try ref(path, title: "Gone soon")
    try write(path, "# Todo\n\n## P2 — Soon\n")
    return try setPriority(todoPath: path, gone, .p0) == .listChanged ? nil : "removed item: expected listChanged"
}

check("change priority moves the item to the end of the new heading") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P0 — Now\n- [ ] Urgent {id:t_u}\n\n## P2 — Soon\n- [ ] Task A {id:t_a}\n")
    try setPriority(todoPath: path, ref(path, title: "Task A"), .p0)
    return diff("file", "# Todo\n\n## P0 — Now\n- [ ] Urgent {id:t_u}\n- [ ] Task A {id:t_a}\n\n## P2 — Soon\n", try read(path))
}

check("quick-add adds at P2 with src:manual; a blank title does nothing") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n")
    guard let id = try quickAdd(todoPath: path, title: "  Buy\nmilk  ", today: monday) else { return "nothing added" }
    if let d = diff("file", "# Todo\n\n## P2 — Soon\n- [ ] Buy milk {id:\(id) added:2026-09-28 src:manual}\n", try read(path)) { return d }
    let before = try read(path)
    if try quickAdd(todoPath: path, title: " \n ", today: monday) != nil { return "blank title was added" }
    return diff("after blank", before, try read(path))
}

check("details form: a hand-typed item gets every field set and moves heading in one write") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P1 — This week\n\n## P2 — Soon\n- [ ] Typed by hand\n")
    let r = try ref(path, title: "Typed by hand")
    let fields = UpdateFields(title: "Typed, then detailed", priority: .p1, due: .set("2026-10-02"), project: .set("orbit"),
                              group: .set("work"), link: .set("https://example.com/x"), note: .set("ask about\nlogos"))
    guard try updateItem(todoPath: path, r, fields) == .done else { return "update refused" }
    let item = deriveViews(try readTodoFile(at: path)).items.first!
    guard let id = item.id else { return "no id assigned" }
    return diff("file", "# Todo\n\n## P1 — This week\n- [ ] Typed, then detailed {id:\(id) due:2026-10-02 project:orbit group:work link:https://example.com/x note:\"ask about logos\"}\n\n## P2 — Soon\n", try read(path))
}

check("details form: a cleared field is removed and untouched ones stay") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Task A {id:t_a due:2026-10-02 project:orbit src:manual}\n")
    try updateItem(todoPath: path, ref(path, title: "Task A"), UpdateFields(due: .remove))
    return diff("file", "# Todo\n\n## P2 — Soon\n- [ ] Task A {id:t_a project:orbit src:manual}\n", try read(path))
}

check("details form: a stale ref is refused") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Gone soon {id:t_g}\n")
    let gone = try ref(path, title: "Gone soon")
    try write(path, "# Todo\n\n## P2 — Soon\n")
    return try updateItem(todoPath: path, gone, UpdateFields(due: .set(monday))) == .listChanged ? nil : "expected listChanged"
}

check("day helpers: shift, next weekday, and a picker date round-trip") {
    if let d = diff("shift", "2026-10-01 2026-12-31 2027-01-01", [shiftDay("2026-09-30", by: 1), shiftDay("2026-12-30", by: 1), shiftDay("2026-12-31", by: 1)].map { $0 ?? "nil" }.joined(separator: " ")) { return d }
    if shiftDay("2026-02-30", by: 1) != nil { return "shifted a date that isn't real" }
    // monday is 2026-09-28: next Monday is a week on, next Friday is that week's.
    if let d = diff("weekday", "2026-10-05 2026-10-02", "\(nextWeekday(2, after: monday) ?? "nil") \(nextWeekday(6, after: monday) ?? "nil")") { return d }
    for zone in ["Asia/Manila", "America/Los_Angeles", "Pacific/Kiritimati"] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: zone)!
        guard let date = localDate("2026-10-02", calendar: cal) else { return "\(zone): no date" }
        if let d = diff("round-trip in \(zone)", "2026-10-02", today(date, calendar: cal)) { return d }
    }
    return nil
}

// MARK: - Groups (E8.1–E8.3)

print("Groups:")

let testGroups = [
    TaskGroup(id: "work", name: "Work", projects: ["Atlas", "orbit"]),
    TaskGroup(id: "personal", name: "Personal projects", projects: ["personal"]),
]

func groupedDoc() -> Document {
    parseDocument(Array("""
    # Todo

    ## P0 — Now
    - [ ] Overdue personal {id:t_1 due:2026-09-01 group:personal}

    ## P1 — This week
    - [ ] Atlas review {id:t_2 project:ATLAS}
    - [ ] Moved out of Work {id:t_3 project:orbit group:Personal}

    ## P2 — Soon
    - [ ] Loose end {id:t_4}
    - [ ] Unknown group falls back {id:t_5 project:orbit group:gone}

    ## Done
    - [x] Shipped orbit {id:t_6 project:orbit done:2026-09-27}

    """.utf8))
}

check("effectiveGroup: explicit key, then project, then none; case-insensitive") {
    let items = deriveViews(groupedDoc()).items
    let got = items.map { effectiveGroup($0, groups: testGroups)?.id ?? "-" }
    let want = ["personal", "work", "personal", "-", "work", "work"]
    return got == want ? nil : "expected \(want), got \(got)"
}

check("snapshot filters by group; the badge still counts every group") {
    let all = makeSnapshot(groupedDoc(), today: "2026-09-28", groups: testGroups)
    let work = makeSnapshot(groupedDoc(), today: "2026-09-28", groups: testGroups, filter: .group("work"))
    let loose = makeSnapshot(groupedDoc(), today: "2026-09-28", groups: testGroups, filter: .ungrouped)
    let titles = { (s: ListSnapshot) in s.groups.flatMap(\.items).map(\.title) }
    if titles(work) != ["Atlas review", "Unknown group falls back"] { return "work open: \(titles(work))" }
    if work.done.map(\.title) != ["Shipped orbit"] { return "work done: \(work.done.map(\.title))" }
    if titles(loose) != ["Loose end"] || !loose.done.isEmpty { return "ungrouped: \(titles(loose))" }
    if work.badge != all.badge || all.badge != Badge(count: 3, alert: true) { return "badge: \(all.badge) vs \(work.badge)" }
    let counts = all.openCounts
    if counts != [.all: 5, .group("work"): 2, .group("personal"): 2, .ungrouped: 1] { return "counts: \(counts)" }
    if work.filterName != "Work" || work.openCount != 2 { return "work name/count: \(work.filterName) \(work.openCount)" }
    return nil
}

check("a filter for a group that's gone shows All") {
    let s = makeSnapshot(groupedDoc(), today: "2026-09-28", groups: testGroups, filter: .group("deleted"))
    if s.filter != .all || s.openCount != 5 { return "filter \(s.filter), \(s.openCount) open" }
    for f in [GroupFilter.all, .ungrouped, .group("work")] where GroupFilter(storageKey: f.storageKey) != f {
        return "storage key round trip failed for \(f)"
    }
    return nil
}

check("readSettings: groups parsed, bad entries dropped, broken file gives defaults") {
    let path = settingsPath(forTodoPath: try tempTodoPath())
    if readSettings(path: path) != Settings() { return "missing file" }
    try write(path, #"{"proactive":false,"groups":[{"id":"work","name":"Work","projects":["atlas",3]},{"name":"no id"},{"id":"Work"},{"id":"home"}]}"#)
    let want = Settings(proactive: false, groups: [
        TaskGroup(id: "work", name: "Work", projects: ["atlas"]), TaskGroup(id: "home", name: "home"),
    ])
    if readSettings(path: path) != want { return "parsed: \(readSettings(path: path))" }
    try write(path, "{ not json")
    return readSettings(path: path) == Settings() ? nil : "broken file"
}

check("addGroup keeps other keys, picks a unique id, and won't touch a broken file") {
    let path = settingsPath(forTodoPath: try tempTodoPath())
    try write(path, #"{"proactive":false,"petVisible":true,"groups":[{"id":"health","name":"Old health","projects":["gym"]}]}"#)
    let g = try addGroup(name: "  Health ", settingsPath: path)
    if g.id != "health-2" || g.name != "Health" { return "added \(g)" }
    let again = try addGroup(name: "health", settingsPath: path)
    if again != g { return "re-adding returned \(again)" }
    let s = readSettings(path: path)
    if s.proactive != false || s.groups.map(\.id) != ["health", "health-2"] || s.groups[0].projects != ["gym"] { return "\(s)" }
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as! [String: Any]
    if json["petVisible"] as? Bool != true { return "lost petVisible" }
    if groupSlug("Health & Fitness!") != "health-fitness" || groupSlug("???") != "group" { return "slug" }

    let fresh = settingsPath(forTodoPath: try tempTodoPath())
    _ = try addGroup(name: "Work", settingsPath: fresh)
    if readSettings(path: fresh) != Settings(proactive: true, groups: [TaskGroup(id: "work", name: "Work")]) { return "fresh file" }

    try write(path, "{ half typed")
    do {
        _ = try addGroup(name: "X", settingsPath: path)
        return "wrote over a broken file"
    } catch {}
    return try read(path) == "{ half typed" ? nil : "broken file changed"
}

check("setGroup sets and clears the group key; quick-add files into a group") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P2 — Soon\n- [ ] Task A {id:t_a project:orbit}\n")
    try setGroup(todoPath: path, ref(path, title: "Task A"), "personal")
    if let d = diff("set", "# Todo\n\n## P2 — Soon\n- [ ] Task A {id:t_a project:orbit group:personal}\n", try read(path)) { return d }
    try setGroup(todoPath: path, ref(path, title: "Task A"), nil)
    if let d = diff("cleared", "# Todo\n\n## P2 — Soon\n- [ ] Task A {id:t_a project:orbit}\n", try read(path)) { return d }
    guard let id = try quickAdd(todoPath: path, title: "Gym", group: "health", today: monday) else { return "nothing added" }
    return diff("quick-add", "# Todo\n\n## P2 — Soon\n- [ ] Task A {id:t_a project:orbit}\n- [ ] Gym {id:\(id) added:2026-09-28 group:health src:manual}\n", try read(path))
}

// MARK: - Reminders mapping (E8.4)

print("Reminders mapping:")

check("reminderDraft maps priority, due, link, notes and list") {
    let doc = parseDocument(Array("""
    # Todo

    ## P1 — This week
    - [ ] Review PR {id:t_r due:2026-10-05 project:atlas link:https://example.com/pr/1 note:"OCR first"}
      Check the fallback path.
    - [ ] Due today {id:t_t due:2026-09-28 link:"vscode://file/Users/me/My Docs/a.md:3"}

    ## P3 — Someday
    - [ ] Someday {id:t_s link:~/notes.md}
    - [ ] No id yet

    ## Done
    - [x] Shipped {id:t_d done:2026-09-27 group:personal}

    """.utf8))
    let items = deriveViews(doc).items
    let drafts = items.map { reminderDraft(for: $0, groups: testGroups, today: "2026-09-28") }

    guard let r = drafts[0] else { return "no draft for t_r" }
    let want = ReminderDraft(
        taskId: "t_r", title: "Review PR", listName: "The List · Work", priority: 5,
        due: DateComponents(year: 2026, month: 10, day: 5), url: URL(string: "https://example.com/pr/1"),
        notes: "OCR first\n\nCheck the fallback path.\n\nThe List · t_r", completed: false
    )
    if r != want { return "t_r:\n\(r)\nwant:\n\(want)" }
    if drafts[1]?.priority != 1 || drafts[1]?.listName != "The List" { return "due today: \(String(describing: drafts[1]))" }
    if drafts[1]?.url?.absoluteString != "vscode://file/Users/me/My%20Docs/a.md:3" { return "vscode url: \(String(describing: drafts[1]?.url))" }
    if drafts[2]?.priority != 0 || drafts[2]?.url?.isFileURL != true || drafts[2]?.due != nil { return "someday: \(String(describing: drafts[2]))" }
    if drafts[3] != nil { return "an item without an id got a draft" }
    if drafts[4]?.completed != true || drafts[4]?.listName != "The List · Personal projects" { return "done: \(String(describing: drafts[4]))" }
    return nil
}

print("Agents waiting on me (E10.1):")

func scratchDir(_ name: String) -> String {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("thelist-\(name)-\(UUID().uuidString)").path
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

check("loadAgentWaits: blocked first then oldest; malformed, stale and temp files skipped") {
    let dir = scratchDir("waits")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let now = ISO8601DateFormatter().date(from: "2026-10-19T12:00:00Z")!
    func put(_ name: String, _ body: String) { FileManager.default.createFile(atPath: "\(dir)/\(name)", contents: Data(body.utf8)) }
    put("claude-a.json", #"{"agent":"claude","session":"a","state":"finished","reason":"","cwd":"/x/Old","at":"2026-10-19T11:00:00Z"}"#)
    put("codex-b.json", #"{"agent":"codex","session":"b","state":"waiting","reason":"needs permission","cwd":"/x/AI Companion","at":"2026-10-19T11:50:00Z"}"#)
    put("claude-c.json", #"{"agent":"claude","session":"c","state":"finished","cwd":"","at":"2026-10-19T11:30:00Z"}"#)
    put("claude-stale.json", #"{"agent":"claude","session":"s","state":"waiting","at":"2026-10-18T23:00:00Z"}"#)
    put("claude-bad.json", "{not json")
    put("claude-odd.json", #"{"agent":"claude","session":"o","state":"thinking","at":"2026-10-19T11:59:00Z"}"#)
    put(".tmp.abc", #"{"agent":"claude","session":"t","state":"waiting","at":"2026-10-19T11:59:00Z"}"#)
    let w = loadAgentWaits(dir: dir, now: now)
    if w.map(\.session) != ["b", "a", "c"] { return "order: \(w.map(\.session))" }
    if w[0].agentName != "Codex" || w[0].project != "AI Companion" || w[0].reason != "needs permission" { return "first: \(w[0])" }
    if w[2].project != "" || waitedFor(w[1].since, now: now) != "1h" || waitedFor(w[0].since, now: now) != "10m" { return "labels" }
    return loadAgentWaits(dir: dir + "/missing").isEmpty ? nil : "missing folder should be empty"
}

check("hooks/agent-status.sh keeps each session's latest state and deletes it when the session ends") {
    let data = scratchDir("hook")
    defer { try? FileManager.default.removeItem(atPath: data) }
    func run(_ args: [String], _ stdin: String) throws {
        let p = Process()
        p.executableURL = projectDir.appendingPathComponent("hooks/agent-status.sh")
        p.arguments = args
        p.environment = ["THE_LIST_DATA_DIR": data, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        p.standardInput = pipe
        try p.run()
        pipe.fileHandleForWriting.write(Data(stdin.utf8))
        try pipe.fileHandleForWriting.close()
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw NSError(domain: "hook exited \(p.terminationStatus)", code: 1) }
    }
    let event = #"{"session_id":"s-1","cwd":"/x/proj","hook_event_name":"PermissionRequest"}"#
    try run(["claude", "waiting", "needs permission"], event)
    var w = loadAgentWaits(dir: data + "/agents")
    if w.count != 1 || w[0].session != "s-1" || w[0].state != .waiting || w[0].project != "proj" { return "after waiting: \(w)" }
    try run(["claude", "finished"], event)
    w = loadAgentWaits(dir: data + "/agents")
    if w.count != 1 || w[0].state != .finished { return "after finished: \(w)" }
    try run(["claude", "working"], event)
    if !loadAgentWaits(dir: data + "/agents").isEmpty { return "working isn't waiting on me" }
    if loadAgentSessions(dir: data + "/agents").map(\.state) != [.working] { return "working should be kept" }
    let fail = #"{"session_id":"s-1","cwd":"/x/proj","error":"rate_limit","last_assistant_message":"You've hit your session limit · resets 3:45pm"}"#
    try run(["claude", "limited", "out of tokens"], fail)
    let l = loadAgentSessions(dir: data + "/agents")
    if l.map(\.state) != [.limited] || l.first?.resets != "3:45pm" { return "limited: \(l)" }
    try run(["claude", "pretool"], #"{"session_id":"s-1","tool_name":"AskUserQuestion"}"#)
    if loadAgentSessions(dir: data + "/agents").first?.reason != "has a question" { return "pretool on a question is waiting" }
    try run(["claude", "pretool"], #"{"session_id":"s-1","tool_name":"Bash"}"#)
    if loadAgentSessions(dir: data + "/agents").map(\.state) != [.working] { return "pretool on any other tool is working" }
    try run(["claude", "ended"], event)
    if !loadAgentSessions(dir: data + "/agents").isEmpty { return "ended should delete it" }
    try run(["codex", "waiting"], "not json")
    try run(["someone", "waiting"], event)
    if !loadAgentWaits(dir: data + "/agents").isEmpty { return "bad input or agent wrote a file" }
    let errors = (try? String(contentsOfFile: data + "/hook-errors.log", encoding: .utf8)) ?? ""
    if !errors.contains("codex waiting: no session id") || !errors.contains("someone waiting: unknown agent") {
        return "bail-outs should be logged: \(errors)"
    }

    // E12.1: Antigravity sends camelCase fields and needs a JSON object back.
    func stdout(_ args: [String], _ stdin: String) throws -> String {
        let p = Process()
        p.executableURL = projectDir.appendingPathComponent("hooks/agent-status.sh")
        p.arguments = args
        p.environment = ["THE_LIST_DATA_DIR": data, "PATH": "/usr/bin:/bin"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        try p.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        let out = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: out, as: UTF8.self)
    }
    let ag = #"{"conversationId":"c-1","workspacePaths":["/x/repo"],"fullyIdle":false,"terminationReason":"NO_TOOL_CALL"}"#
    if try stdout(["antigravity", "stop"], ag) != "{}\n" { return "antigravity must get {} back" }
    var a = loadAgentSessions(dir: data + "/agents")
    if a.map(\.state) != [.working] || a[0].agentName != "Antigravity" || a[0].project != "repo" {
        return "stop with background work is working: \(a)"
    }
    _ = try stdout(["antigravity", "stop"], ag.replacingOccurrences(of: "false", with: "true"))
    a = loadAgentSessions(dir: data + "/agents")
    if a.map(\.state) != [.finished] { return "stop when idle is finished: \(a)" }
    _ = try stdout(["antigravity", "stop"], #"{"conversationId":"c-1","terminationReason":"MAX_TOKEN_BUDGET_EXCEEDED"}"#)
    if loadAgentSessions(dir: data + "/agents").map(\.state) != [.limited] { return "out of budget is limited" }
    if try stdout(["claude", "working"], event) != "" { return "claude and codex hooks print nothing" }
    return nil
}

print("When agents finish (E12.2):")

check("AfterAgentsClock: counts down only after work, any work resets it, long silent work stays busy") {
    let t0 = ISO8601DateFormatter().date(from: "2026-10-19T12:00:00Z")!
    func s(_ state: AgentWait.State, minutesAgo: Double = 0) -> AgentWait {
        AgentWait(agent: "claude", session: UUID().uuidString, state: state, reason: "", cwd: "",
                  since: t0.addingTimeInterval(-minutesAgo * 60), path: "")
    }
    var clock = AfterAgentsClock()
    clock.update([], now: t0)
    clock.update([s(.finished)], now: t0)
    if clock.remaining(now: t0) != nil || clock.due(now: t0.addingTimeInterval(3600)) { return "nothing worked yet" }
    clock.update([s(.working, minutesAgo: 40), s(.finished)], now: t0)
    if !clock.sawWork || clock.remaining(now: t0) != nil { return "a 40-minute-old working session is still busy" }
    clock.update([s(.finished), s(.waiting), s(.limited)], now: t0)
    if clock.remaining(now: t0) != afterAgentsGrace || clock.due(now: t0.addingTimeInterval(60)) { return "countdown starts" }
    clock.update([], now: t0.addingTimeInterval(30))
    if clock.doneSince != t0 { return "later reloads keep the start" }
    if !clock.due(now: t0.addingTimeInterval(afterAgentsGrace)) { return "due after the grace" }
    clock.update([s(.working)], now: t0.addingTimeInterval(90))
    return clock.remaining(now: t0.addingTimeInterval(200)) == nil ? nil : "new work cancels the countdown"
}

print("Stickman poses (E11):")

check("agentPose: out of usage beats working beats idle; stale work and old failures don't count") {
    let now = ISO8601DateFormatter().date(from: "2026-10-19T12:00:00Z")!
    func s(_ agent: String, _ state: AgentWait.State, minutesAgo: Double, cwd: String = "/x/proj", resets: String = "") -> AgentWait {
        AgentWait(agent: agent, session: UUID().uuidString, state: state, reason: "", cwd: cwd,
                  since: now.addingTimeInterval(-minutesAgo * 60), path: "", resets: resets)
    }
    let pose = { (sessions: [AgentWait]) in agentPose(agent: "claude", sessions: sessions, now: now) }
    if pose([]) != .sitting { return "no sessions" }
    if pose([s("claude", .working, minutesAgo: 2, cwd: "/x/AI Companion"), s("codex", .working, minutesAgo: 1)])
        != .running(project: "AI Companion") { return "working" }
    if pose([s("claude", .working, minutesAgo: 16)]) != .sitting { return "16 minutes of silence is idle" }
    if pose([s("claude", .finished, minutesAgo: 1), s("claude", .waiting, minutesAgo: 3)]) != .sitting { return "waiting on me sits" }
    if pose([s("claude", .limited, minutesAgo: 10, resets: "3:45pm"), s("claude", .working, minutesAgo: 30)])
        != .lying(resets: "3:45pm") { return "limited after the last work" }
    if pose([s("claude", .limited, minutesAgo: 10), s("claude", .working, minutesAgo: 1)])
        != .running(project: "proj") { return "working again clears it" }
    if pose([s("claude", .limited, minutesAgo: 6 * 60)]) != .sitting { return "an old failure expires" }
    let codex = AgentLimit(until: now.addingTimeInterval(600), resets: "12:10pm")
    if agentPose(agent: "codex", sessions: [s("codex", .working, minutesAgo: 1)], limit: codex, now: now)
        != .lying(resets: "12:10pm") { return "codex log limit" }
    return nil
}

check("codexLimit reads the last token_count line; full windows and reached flags count until reset") {
    let now = Date(timeIntervalSince1970: 1_792_400_000)
    func line(_ primary: Double, _ secondary: Double, reached: String?, primaryReset: Int = 1_792_402_927) -> String {
        let r = reached.map { "\"\($0)\"" } ?? "null"
        return #"{"timestamp":"t","type":"event_msg","payload":{"type":"token_count","info":{},"rate_limits":{"primary":{"used_percent":"#
            + "\(primary)" + #","window_minutes":300,"resets_at":"# + "\(primaryReset)" + #"},"secondary":{"used_percent":"#
            + "\(secondary)" + #","window_minutes":10080,"resets_at":1792882525},"rate_limit_reached_type":"# + r + "}}}"
    }
    let other = #"{"type":"event_msg","payload":{"type":"agent_message","message":"hi"}}"#
    if codexLimit(fromLogTail: [line(100, 50, reached: nil), line(48, 70, reached: nil), other].joined(separator: "\n"), now: now) != nil {
        return "only the last usage line counts"
    }
    guard let full = codexLimit(fromLogTail: line(100, 70, reached: nil), now: now),
          full.until == Date(timeIntervalSince1970: 1_792_402_927) else { return "primary at 100%" }
    guard let weekly = codexLimit(fromLogTail: line(40, 100, reached: "secondary"), now: now),
          weekly.until == Date(timeIntervalSince1970: 1_792_882_525) else { return "weekly reached" }
    if codexLimit(fromLogTail: line(100, 10, reached: nil, primaryReset: 1_792_399_000), now: now) != nil { return "a passed reset" }
    if codexLimit(fromLogTail: "not json\n" + other, now: now) != nil { return "no usage line" }
    return nil
}

check("newestCodexLog picks the log written to last, even in an older day folder; readTail keeps whole lines") {
    let root = scratchDir("codex")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fm = FileManager.default
    for (day, name) in [("2026/10/16", "rollout-2026-10-16T09-00-00-a.jsonl"), ("2026/10/18", "rollout-2026-10-18T08-00-00-b.jsonl"),
                        ("2026/10/18", "rollout-2026-10-18T17-00-00-c.jsonl"), ("2026/09/30", "rollout-2026-09-30T23-00-00-d.jsonl")] {
        try fm.createDirectory(atPath: "\(root)/\(day)", withIntermediateDirectories: true)
        fm.createFile(atPath: "\(root)/\(day)/\(name)", contents: Data("x\n".utf8))
    }
    fm.createFile(atPath: "\(root)/2026/10/18/notes.txt", contents: Data())
    // The conversation that started on the 16th is the one still being written to.
    let base = Date(timeIntervalSince1970: 1_792_300_000)
    for (path, minutes) in [("2026/10/16/rollout-2026-10-16T09-00-00-a.jsonl", 90.0), ("2026/10/18/rollout-2026-10-18T08-00-00-b.jsonl", 10),
                            ("2026/10/18/rollout-2026-10-18T17-00-00-c.jsonl", 30), ("2026/09/30/rollout-2026-09-30T23-00-00-d.jsonl", 0)] {
        try fm.setAttributes([.modificationDate: base.addingTimeInterval(minutes * 60)], ofItemAtPath: "\(root)/\(path)")
    }
    guard let newest = newestCodexLog(sessionsDir: root), newest.hasSuffix("2026/10/16/rollout-2026-10-16T09-00-00-a.jsonl") else {
        return "newest: \(String(describing: newestCodexLog(sessionsDir: root)))"
    }
    if newestCodexLog(sessionsDir: root + "/missing") != nil { return "missing folder" }
    let log = "\(root)/tail.jsonl"
    fm.createFile(atPath: log, contents: Data((String(repeating: "a", count: 50) + "\nsecond\nthird\n").utf8))
    if readTail(path: log, bytes: 16) != "second\nthird\n" { return "tail: \(String(describing: readTail(path: log, bytes: 16)))" }
    return readTail(path: log)?.hasPrefix("aaaa") == true ? nil : "a short file is read whole"
}


// MARK: - E13: Telegram (Plane tags, digest, chat)

print("Telegram:")

let me = "00000000-0000-4000-8000-000000000001"
let kai = "00000000-0000-4000-8000-000000000002"
func mention(_ id: String) -> String {
    "<mention-component id=\"x\" entity_identifier=\"\(id)\" entity_name=\"user_mention\"></mention-component>"
}
func issue(_ id: String = "i1", seq: Int = 260, assignees: [String] = [], desc: String? = nil,
           created: String = "2026-11-19T01:00:00.000000Z", createdBy: String? = kai) -> PlaneIssue {
    PlaneIssue(id: id, name: "DOC-QA phase 1", sequence_id: seq, project: "p1", state: "s1", assignees: assignees,
               description_html: desc, created_at: created, created_by: createdBy,
               updated_at: "2026-11-20T01:00:00.000000Z", updated_by: kai)
}
func ctx(known: Set<String> = []) -> TagContext {
    TagContext(userId: me, projectIdentifier: "WEB", known: known,
               mentionCutoff: "2026-11-17T00:00:00.000000Z", assignCutoff: "2026-11-18T00:00:00.000000Z")
}

check("mentions: my mention in either attribute order, not someone else's, not a bare id") {
    if !mentions(html: "<p>\(mention(me)) hi</p>", userId: me) { return "plain" }
    if !mentions(html: "<mention-component entity_name=\"user_mention\" entity_identifier=\"\(me)\"/>", userId: me) { return "order" }
    if mentions(html: "<p>\(mention(kai)) hi</p>", userId: me) { return "someone else" }
    if mentions(html: "<p>\(me)</p>", userId: me) { return "bare id" }
    if mentions(html: nil, userId: me) { return "nil" }
    return nil
}

check("plainText strips tags and entities and shortens") {
    let t = plainText("<p>\(mention(me)) can you <strong>confirm</strong> &amp; check?</p>")
    if t != "can you confirm & check?" { return "got \(t)" }
    let long = plainText(String(repeating: "word ", count: 100), limit: 20)
    return long.count == 20 && long.hasSuffix("…") ? nil : "long: \(long)"
}

check("tagsFrom: files Kai's comment mention; skips mine, old ones and known ones") {
    let comments = [
        PlaneComment(id: "c1", comment_html: "<p>\(mention(me)) please review</p>", actor: kai, created_at: "2026-11-19T13:07:33.895670Z"),
        PlaneComment(id: "c2", comment_html: "<p>\(mention(me)) note to self</p>", actor: me, created_at: "2026-11-19T14:00:00.000000Z"),
        PlaneComment(id: "c3", comment_html: "<p>\(mention(me)) old</p>", actor: kai, created_at: "2026-11-01T00:00:00.000000Z"),
        PlaneComment(id: "c4", comment_html: "<p>\(mention(kai)) not me</p>", actor: me, created_at: "2026-11-19T14:00:00.000000Z"),
        PlaneComment(id: "c50", comment_html: "<p>\(mention(me)) seen</p>", actor: kai, created_at: "2026-11-19T15:00:00.000000Z"),
    ]
    let r = tagsFrom(issue: issue(), comments: comments, activities: [], ctx: ctx(known: ["c-c50"]))
    guard r.tags.count == 1, let t = r.tags.first else { return "tags: \(r.tags.map(\.key))" }
    if t.key != "c-c1" || t.kind != .comment || t.ref != "WEB-260" || t.by != kai || t.snippet != "please review" {
        return "tag: \(t)"
    }
    return Set(r.skipped) == ["c-c2", "c-c3"] ? nil : "skipped: \(r.skipped)"
}

check("tagsFrom: assignment at creation by someone else counts; by me or before setup doesn't") {
    let byLee = tagsFrom(issue: issue(assignees: [me], created: "2026-11-19T00:00:00.000000Z"), comments: [], activities: [], ctx: ctx())
    if byLee.tags.map(\.key) != ["a-i1"] { return "by Kai: \(byLee)" }
    let byMe = tagsFrom(issue: issue(assignees: [me], createdBy: me), comments: [], activities: [], ctx: ctx())
    if !byMe.tags.isEmpty || byMe.skipped != ["a-i1"] { return "by me: \(byMe)" }
    let old = tagsFrom(issue: issue(assignees: [me], created: "2026-11-10T00:00:00.000000Z"), comments: [], activities: [], ctx: ctx())
    if !old.tags.isEmpty { return "old assignment filed" }
    // An old issue assigned to me today is dated by its activity.
    let later = tagsFrom(issue: issue(assignees: [me], created: "2026-11-01T00:00:00.000000Z"), comments: [],
                         activities: [PlaneActivity(field: "assignees", new_identifier: me, actor: kai, created_at: "2026-11-20T00:00:00.000000Z")], ctx: ctx())
    return later.tags.first?.at == "2026-11-20T00:00:00.000000Z" ? nil : "later: \(later)"
}

check("tagsFrom: a description mention by someone else is filed once") {
    let i = issue(desc: "<p>\(mention(me)) owns this</p>", created: "2026-11-19T00:00:00.000000Z")
    let r = tagsFrom(issue: i, comments: [], activities: [], ctx: ctx())
    if r.tags.map(\.key) != ["d-i1"] || r.tags.first?.snippet != "owns this" { return "first: \(r)" }
    if needsActivities(i, ctx: ctx(known: ["d-i1"])) { return "known description still needs activities" }
    let again = tagsFrom(issue: i, comments: [], activities: [], ctx: ctx(known: ["d-i1"]))
    return again.tags.isEmpty ? nil : "filed twice"
}

check("resolution: closed by state group, replied by my later comment, else open") {
    let at = "2026-11-19T13:07:33.895670Z"
    if resolution(taggedAt: at, issue: issue(), comments: [], stateGroup: "completed", userId: me) != "closed" { return "completed" }
    if resolution(taggedAt: at, issue: issue(), comments: [], stateGroup: "cancelled", userId: me) != "closed" { return "cancelled" }
    let mine = PlaneComment(id: "r", comment_html: "<p>on it</p>", actor: me, created_at: "2026-11-19T15:00:00.000000Z")
    if resolution(taggedAt: at, issue: issue(), comments: [mine], stateGroup: "started", userId: me) != "replied" { return "replied" }
    let earlier = PlaneComment(id: "r", comment_html: "x", actor: me, created_at: "2026-11-19T10:00:00.000000Z")
    let leeLater = PlaneComment(id: "l", comment_html: "x", actor: kai, created_at: "2026-11-19T16:00:00.000000Z")
    return resolution(taggedAt: at, issue: issue(), comments: [earlier, leeLater], stateGroup: "started", userId: me) == nil ? nil : "should be open"
}

check("fileTags adds a P1 Work task with src:plane, a link and the plane key, once; completeTask ticks it") {
    let path = try tempTodoPath()
    let t = tagsFrom(issue: issue(), comments: [PlaneComment(id: "c1", comment_html: "<p>\(mention(me)) review</p>", actor: kai, created_at: "2026-11-19T13:00:00.000000Z")],
                     activities: [], ctx: ctx()).tags[0]
    let input = taskInput(for: t, byName: "Kai", baseURL: "https://plane.example.com/", workspace: "work", today: "2026-11-20",
                          projects: ["web": "harbor"], group: "work")
    if taskInput(for: t, byName: "Kai", baseURL: "https://plane.example.com", workspace: "work", today: "2026-11-20").group != nil {
        return "a group with none set"
    }
    let ids = try fileTags(todoPath: path, [(t, input)])
    let again = try fileTags(todoPath: path, [(t, input)])
    guard let id = ids["c-c1"], again["c-c1"] == id else { return "ids \(ids) \(again)" }
    let text = try read(path)
    let want = "- [ ] Reply to Kai on WEB-260: DOC-QA phase 1 {id:\(id) added:2026-11-20 project:harbor group:work src:plane link:https://plane.example.com/work/browse/WEB-260/ note:\"Kai: review\" plane:c-c1}"
    guard text.contains("## P1 — This week\n" + want) else { return "file:\n\(text)" }
    if text.components(separatedBy: "plane:c-c1").count != 2 { return "filed twice" }
    guard try completeTask(todoPath: path, id: id, today: "2026-11-21") else { return "not ticked" }
    if try completeTask(todoPath: path, id: id) { return "ticked twice" }
    return try read(path).contains("- [x] Reply to Kai") ? nil : "not done"
}

check("digest: Plane tags and due tasks, oldest first, escaped, with reminder counts and overflow") {
    let d = doc("""
    # Todo

    ## P1 — This week
    - [ ] Reply to <Kai> & co {id:t_0002 added:2026-11-19 src:plane link:https://x.test/a?b=1&c=2 note:"Kai: ok?"}
    - [ ] Not in digest {id:t_0003 added:2026-11-01}
    - [ ] Due today {id:t_0004 due:2026-11-20 added:2026-11-18}
    - [ ] Overdue {id:t_0005 due:2026-11-10 added:2026-11-20}

    ## Done
    - [x] Done plane {id:t_0006 added:2026-11-01 src:plane done:2026-11-19}

    """)
    let items = digestItems(deriveViews(d).items, today: "2026-11-20")
    if items.map(\.id) != ["t_0004", "t_0002", "t_0005"] { return "order: \(items.map(\.id))" }
    guard let dg = renderDigest(items, today: "2026-11-20", reminders: ["t_0002": 2], slot: "09:00", maxRows: 2) else { return "nil" }
    if !dg.header.hasPrefix("<b>Morning digest</b> · 1 Plane tag open, 2 tasks due") { return "header: \(dg.header)" }
    if dg.rows.map(\.taskId) != ["t_0004", "t_0002"] { return "rows" }
    let row = dg.rows[1].text
    if !row.contains("<a href=\"https://x.test/a?b=1&amp;c=2\">Reply to &lt;Kai&gt; &amp; co</a>") { return "link: \(row)" }
    if !row.contains("1 day · reminder #3") || !row.contains("Kai: ok?") { return "meta: \(row)" }
    if !dg.rows[0].text.contains("due today · 2 days") { return "due: \(dg.rows[0].text)" }
    if dg.overflow != "<b>1 more</b>\n• Overdue" { return "overflow: \(String(describing: dg.overflow))" }
    return renderDigest([], today: "2026-11-20", reminders: [:], slot: "16:30") == nil ? nil : "empty digest sent"
}

check("dueSlot: latest passed slot once a day, weekdays only, catch-up after wake") {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Manila")!
    func at(_ day: Int, _ h: Int, _ m: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 11, day: day, hour: h, minute: m))! }
    let times = ["09:00", "16:30"], wd = [1, 2, 3, 4, 5]
    // 20 Nov 2026 is a Friday.
    if dueSlot(now: at(20, 8, 59), times: times, weekdays: wd, lastSent: [:], calendar: cal) != nil { return "before 9" }
    if dueSlot(now: at(20, 9, 0), times: times, weekdays: wd, lastSent: [:], calendar: cal) != "09:00" { return "at 9" }
    if dueSlot(now: at(20, 11, 0), times: times, weekdays: wd, lastSent: ["09:00": "2026-11-20"], calendar: cal) != nil { return "sent twice" }
    if dueSlot(now: at(20, 11, 0), times: times, weekdays: wd, lastSent: ["09:00": "2026-11-19"], calendar: cal) != "09:00" { return "catch-up" }
    if dueSlot(now: at(20, 17, 0), times: times, weekdays: wd, lastSent: [:], calendar: cal) != "16:30" { return "only the latest" }
    return dueSlot(now: at(21, 9, 30), times: times, weekdays: wd, lastSent: [:], calendar: cal) == nil ? nil : "Saturday"
}

check("routeMessage: reply to an answer resumes, to a digest row asks about the task, recent follow-up continues") {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let threads = ["10": ThreadRecord(sessionId: "s1", at: now), "11": ThreadRecord(taskId: "t_0002", at: now)]
    let recent = ThreadRecord(sessionId: "s9", at: now.addingTimeInterval(-600))
    if routeMessage(text: "why?", replyTo: 10, threads: threads, lastChat: recent, now: now) != .resume("s1") { return "resume" }
    if routeMessage(text: "what is this", replyTo: 11, threads: threads, lastChat: recent, now: now) != .aboutTask("t_0002") { return "task" }
    if routeMessage(text: "and?", replyTo: nil, threads: threads, lastChat: recent, now: now) != .continueRecent("s9") { return "recent" }
    if routeMessage(text: "/new hi", replyTo: 10, threads: threads, lastChat: recent, now: now) != .new { return "/new" }
    let stale = ThreadRecord(sessionId: "s9", at: now.addingTimeInterval(-3600))
    return routeMessage(text: "hi", replyTo: 99, threads: threads, lastChat: stale, now: now) == .new ? nil : "stale"
}

check("extractProposal takes the last PROPOSE line off the answer") {
    let (a, p) = extractProposal("Draft:\n\"On it, will review tomorrow.\"\n\nPROPOSE: Post that comment on WEB-260.\n\n")
    if a != "Draft:\n\"On it, will review tomorrow.\"" || p != "Post that comment on WEB-260." { return "got \(a) | \(String(describing: p))" }
    let (b, q) = extractProposal("Just an answer.")
    return b == "Just an answer." && q == nil ? nil : "plain"
}

check("companion config: read plane and telegram, merge keeps groups; state round-trips") {
    let dir = scratchDir("companion")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/settings.json"
    try write(path, "{\"proactive\": false, \"groups\": [{\"id\": \"work\"}]}")
    if readCompanionConfig(path: path).telegram != nil { return "telegram before setup" }
    try mergeSettings(["plane": ["userId": me], "telegram": ["chatId": 42, "userId": 7, "tokenPath": "~/t"]], path: path)
    if readCompanionConfig(path: path).plane != nil { return "plane without a URL and workspace" }
    if readCompanionConfig(path: path).owner != "the user" { return "default owner" }
    try mergeSettings(["owner": ["name": "Sam Rivera"],
                       "plane": ["userId": me, "baseUrl": "https://plane.example.com/", "workspace": "acme",
                                 "projects": ["WEB": "website"], "group": "work"],
                       "telegram": ["chatId": 42, "userId": 7, "tokenPath": "~/t"]], path: path)
    let cfg = readCompanionConfig(path: path)
    guard let p = cfg.plane, let t = cfg.telegram else { return "missing: \(cfg)" }
    if p.baseURL != "https://plane.example.com" || p.workspace != "acme" || p.userId != me { return "plane: \(p)" }
    if p.mcpServer != "plane" || p.projects != ["WEB": "website"] || p.group != "work"
        || p.tokenPath != NSHomeDirectory() + "/.config/the-companion/plane-token" { return "plane extras: \(p)" }
    if cfg.owner != "Sam Rivera" || readOwnerName(settingsPath: path) != "Sam Rivera" { return "owner: \(cfg.owner)" }
    if t.chatId != 42 || t.userId != 7 || t.times != ["09:00", "16:30"] || t.weekdays != [1, 2, 3, 4, 5] || !t.enabled
        || t.model != "claude-sonnet-5-5" || t.tokenPath != NSHomeDirectory() + "/t" { return "telegram: \(t)" }
    if readSettings(path: path).groups.map(\.id) != ["work"] || readSettings(path: path).proactive { return "groups lost" }
    try setTelegramEnabled(false, path: path)
    if readCompanionConfig(path: path).telegram?.enabled != false || readCompanionConfig(path: path).telegram?.chatId != 42 { return "toggle" }
    if !isFromOwner(chatId: 42, fromId: 7, config: t) || isFromOwner(chatId: 42, fromId: 8, config: t) || isFromOwner(chatId: 43, fromId: 7, config: t) {
        return "owner check"
    }

    var s = CompanionState()
    s.tags["c-c1"] = TagRecord(taskId: "t_1", issueId: "i1", projectId: "p1", taggedAt: "2026-11-19T00:00:00.000000Z")
    s.threads["5"] = ThreadRecord(sessionId: "s", at: Date(timeIntervalSince1970: 1_800_000_000))
    s.threads["6"] = ThreadRecord(sessionId: "old", at: Date(timeIntervalSince1970: 1_700_000_000))
    s.skipped = ["c-c2"]
    s.prune(now: Date(timeIntervalSince1970: 1_800_000_100))
    let sp = "\(dir)/state.json"
    try writeCompanionState(s, path: sp)
    let back = readCompanionState(path: sp)
    if back != s || back.threads.keys.sorted() != ["5"] { return "state: \(back)" }
    if back.knownKeys != ["c-c1", "c-c2"] { return "known" }
    return readCompanionState(path: "\(dir)/missing.json") == CompanionState() ? nil : "missing file"
}

// MARK: - E14: OpenRig

print("OpenRig:")

check("openrig config: defaults without the key, values and ~ expansion with it") {
    let dir = scratchDir("openrig-config")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/settings.json"
    let d = readOpenRigConfig(path: path)
    if d.dashboardURL != nil || !d.alerts || d.waitAlertMinutes != 2 || d.pollSeconds != 60 || d.rigPath.isEmpty { return "defaults: \(d)" }
    try mergeSettings(["openrig": ["rigPath": "~/bin/rig", "dashboardURL": "http://mac.ts.net:7433", "alerts": false,
                                   "waitAlertMinutes": 5, "pollSeconds": 3]], path: path)
    let c = readOpenRigConfig(path: path)
    if c.rigPath != NSHomeDirectory() + "/bin/rig" || c.dashboardURL != "http://mac.ts.net:7433" || c.alerts
        || c.waitAlertMinutes != 5 || c.pollSeconds != 15 { return "read: \(c)" }
    return nil
}

check("rig ps, nodes and queue JSON fold into one team per rig, kernel apart") {
    let ps = #"""
        [{"rigId":"r1","name":"kernel","status":"running","attentionCount":0},
         {"rigId":"r2","name":"qa","status":"running","attentionCount":1},
         {"rigId":"r3","name":"docs","status":"stopped","attentionCount":0}]
        """#
    let nodes = #"""
        [{"rigName":"kernel","logicalId":"operator.agent","canonicalSessionName":"operator@kernel","nodeKind":"agent",
          "agentActivity":{"state":"idle","reason":""}},
         {"rigName":"qa","logicalId":"dev.build","canonicalSessionName":"dev-build@qa","nodeKind":"agent",
          "agentActivity":{"state":"running","reason":"tool call"},"cwd":"/x/qa"},
         {"rigName":"qa","logicalId":"dev.review","canonicalSessionName":"dev-review@qa","nodeKind":"agent",
          "agentActivity":{"state":"idle","reason":""},"activityState":{"needsInput":{"count":1,"reason":"permission prompt"}}},
         {"rigName":"qa","logicalId":"svc.db","nodeKind":"infrastructure"},
         {"rigName":"docs","logicalId":"dev.build","canonicalSessionName":"dev-build@docs","nodeKind":"agent"}]
        """#
    let queue = #"""
        [{"qitemId":"q1","sourceSession":"sam@external","destinationSession":"dev-build@qa","state":"in-progress","summary":"Run B10"},
         {"qitemId":"q2","sourceSession":"x","destinationSession":"dev-build@qa@mac2","state":"done","body":"Old\nmore"},
         {"qitemId":"q3","sourceSession":"x","destinationSession":"lead@docs","state":"pending","body":"Write notes\nmore"}]
        """#
    guard let rows = parseRigRows(Data(ps.utf8)), let seats = parseRigSeats(Data(nodes.utf8)),
          let items = parseRigQueue(Data(queue.utf8)) else { return "didn't parse" }
    if seats.count != 4 { return "infrastructure should be dropped: \(seats.count)" }
    if items.map(\.summary) != ["Run B10", "Old", "Write notes"] || items[1].rig != "qa" || items[1].isOpen { return "queue: \(items)" }
    let snap = buildRigSnapshot(rows: rows, seats: seats, queue: items)
    if snap.kernel?.name != "kernel" || snap.teams.map(\.name) != ["docs", "qa"] { return "teams: \(snap.teams.map(\.name))" }
    let qa = snap.teams[1], docs = snap.teams[0]
    if qa.working != 1 || qa.waiting != 1 || qa.idle != 0 || qa.openItems.map(\.id) != ["q1"] { return "qa: \(qa)" }
    if qa.line != "1 working · 1 waiting · 1 task" { return "qa line: \(qa.line)" }
    if snap.waitingSeats.map(\.session) != ["dev-review@qa"] || snap.waitingSeats[0].reason != "permission prompt" { return "waiting: \(snap.waitingSeats)" }
    // A stopped team shows no seats but still holds its queued work, so it stays busy.
    if !docs.seats.isEmpty || docs.line != "stopped" || !docs.isBusy || !snap.anyBusy { return "docs: \(docs)" }
    if rigName(fromSession: "solo") != "" || rigName(fromSession: "a@b@c") != "b" { return "rigName" }
    if parseRigRows(Data("Daemon not running".utf8)) != nil { return "non-JSON should be nil" }
    return nil
}

check("hooks/agent-status.sh tags OpenRig seats with their rig and seat") {
    let data = scratchDir("hook-rig")
    defer { try? FileManager.default.removeItem(atPath: data) }
    func run(_ env: [String: String]) throws {
        let p = Process()
        p.executableURL = projectDir.appendingPathComponent("hooks/agent-status.sh")
        p.arguments = ["claude", "waiting", "needs permission"]
        p.environment = ["THE_LIST_DATA_DIR": data, "PATH": "/usr/bin:/bin"].merging(env) { $1 }
        let pipe = Pipe()
        p.standardInput = pipe
        try p.run()
        pipe.fileHandleForWriting.write(Data(#"{"session_id":"\#(env["SID"] ?? "s")","cwd":"/x/qa"}"#.utf8))
        try pipe.fileHandleForWriting.close()
        p.waitUntilExit()
    }
    try run(["SID": "a", "OPENRIG_SESSION_NAME": "dev-build@qa"])
    try run(["SID": "b", "OPENRIG_SESSION_NAME": "dev-review@qa@mac2"])
    try run(["SID": "c"])
    try run(["SID": "d", "OPENRIG_SESSION_NAME": "no-at-sign"])
    let byId = Dictionary(uniqueKeysWithValues: loadAgentSessions(dir: data + "/agents").map { ($0.session, $0) })
    if byId["a"]?.rig != "qa" || byId["a"]?.seat != "dev-build" { return "a: \(String(describing: byId["a"]))" }
    if byId["b"]?.rig != "qa" || byId["b"]?.seat != "dev-review" { return "b: \(String(describing: byId["b"]))" }
    if byId["c"]?.isRigSeat != false || byId["d"]?.isRigSeat != false { return "plain sessions got tagged" }
    return nil
}

check("hooks/telegram-guard.sh: read-only rig runs, queue create needs Confirm, nothing else runs") {
    func exitCode(_ tool: [String: Any], confirmed: Bool, plane: String? = "work-plane") throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [projectDir.appendingPathComponent("hooks/telegram-guard.sh").path]
        var env = ["PATH": "/usr/bin:/bin"].merging(confirmed ? ["COMPANION_WRITE_OK": "1"] : [:]) { $1 }
        if let plane { env["COMPANION_PLANE_MCP"] = plane }
        p.environment = env
        let input = Pipe()
        p.standardInput = input
        p.standardError = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: tool))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus
    }
    func bash(_ cmd: String) -> [String: Any] { ["tool_name": "Bash", "tool_input": ["command": cmd]] }
    let create = #"rig queue create --source sam@external --destination lead@qa --summary "Run B10" --body "Run it and report back""#
    // (command, expected exit unconfirmed, expected exit confirmed)
    let cases: [(String, Int32, Int32)] = [
        ("rig ps -A", 0, 0), ("rig ps --nodes -A --json", 0, 0), ("rig capture dev-build@qa --lines 30", 0, 0),
        ("rig queue list -A", 0, 0), ("rig queue show q1 --full", 0, 0), ("rig status", 0, 0),
        (create, 2, 0),
        ("rig queue create --destination lead@qa --body-file notes.txt", 2, 2),
        ("rig send dev-build@qa 1", 2, 2), ("rig broadcast hi", 2, 2), ("rig down qa", 2, 2), ("rig up starter", 2, 2),
        ("rig queue erase q1", 2, 2), ("ls", 2, 2), ("git push", 2, 2),
        ("rig ps; echo chained", 2, 2), ("rig ps && echo chained", 2, 2), ("rig ps | cat", 2, 2),
        ("rig capture $(whoami)", 2, 2), ("rig ps `whoami`", 2, 2), ("rig ps > out.txt", 2, 2),
        ("rig ps\necho second", 2, 2), ("rig ps \\\necho x", 2, 2),
    ]
    var wrong: [String] = []
    for (cmd, plain, ok) in cases {
        let a = try exitCode(bash(cmd), confirmed: false), b = try exitCode(bash(cmd), confirmed: true)
        if a != plain || b != ok { wrong.append("\(cmd.debugDescription): \(a)/\(b), want \(plain)/\(ok)") }
    }
    let planeWrite: [String: Any] = ["tool_name": "mcp__work-plane__workitem", "tool_input": ["action": "update"]]
    if try exitCode(planeWrite, confirmed: false) != 2 || exitCode(planeWrite, confirmed: true) != 0 { wrong.append("plane write") }
    let planeRead: [String: Any] = ["tool_name": "mcp__work-plane__workitem", "tool_input": ["action": "list"]]
    if try exitCode(planeRead, confirmed: false) != 0 { wrong.append("plane read") }
    // Without COMPANION_PLANE_MCP the server is "plane"; another server's name is just another MCP.
    let defaultRead: [String: Any] = ["tool_name": "mcp__plane__workitem", "tool_input": ["action": "list"]]
    if try exitCode(defaultRead, confirmed: false, plane: nil) != 0 { wrong.append("default plane read") }
    if try exitCode(planeRead, confirmed: false, plane: nil) != 2 { wrong.append("unnamed server read") }
    if try exitCode(["tool_name": "Read", "tool_input": [:]], confirmed: false) != 0 { wrong.append("Read") }
    return wrong.isEmpty ? nil : wrong.joined(separator: "\n")
}

check("rig alerts: one per wait after the delay, again after it clears; closures only for my tasks, not on the first read") {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func snap(waiting: Bool) -> RigSnapshot {
        buildRigSnapshot(
            rows: [RigRow(name: "qa", status: "running", attentionCount: waiting ? 1 : 0)],
            seats: [RigSeat(rig: "qa", logicalId: "dev.build", session: "dev-build@qa", activity: waiting ? .needsInput : .running,
                            needsAttention: waiting, reason: waiting ? "permission prompt" : "")],
            queue: [])
    }
    var st = RigAlertState()
    var p = planRigAlerts(snapshot: snap(waiting: true), history: nil, state: &st, waitMinutes: 2, now: t0)
    if !p.waits.isEmpty { return "alerted before the delay" }
    p = planRigAlerts(snapshot: snap(waiting: true), history: nil, state: &st, waitMinutes: 2, now: t0 + 121)
    if p.waits.map(\.session) != ["dev-build@qa"] { return "no alert after 2 min: \(p)" }
    p = planRigAlerts(snapshot: snap(waiting: true), history: nil, state: &st, waitMinutes: 2, now: t0 + 600)
    if !p.waits.isEmpty { return "alerted twice for one wait" }
    _ = planRigAlerts(snapshot: snap(waiting: false), history: nil, state: &st, waitMinutes: 2, now: t0 + 700)
    if !st.waitingSince.isEmpty || !st.alerted.isEmpty { return "didn't clear: \(st)" }
    _ = planRigAlerts(snapshot: snap(waiting: true), history: nil, state: &st, waitMinutes: 2, now: t0 + 800)
    p = planRigAlerts(snapshot: snap(waiting: true), history: nil, state: &st, waitMinutes: 2, now: t0 + 921)
    if p.waits.count != 1 { return "second wait didn't alert" }
    if !planRigAlerts(snapshot: .down, history: nil, state: &st, waitMinutes: 2, now: t0 + 2000).isEmpty { return "down alerted" }

    func q(_ id: String, _ src: String, _ state: String) -> RigQueueItem {
        RigQueueItem(id: id, source: src, destination: "dev-build@qa", state: state, summary: "Task \(id)")
    }
    var c = RigAlertState()
    // First read: an item already done must not alert.
    p = planRigAlerts(snapshot: snap(waiting: false), history: [q("a", "sam@external", "in-progress"), q("old", "sam@external", "done")],
                      state: &c, waitMinutes: 2, now: t0)
    if !p.closed.isEmpty || !c.primed { return "first read alerted: \(p)" }
    p = planRigAlerts(snapshot: snap(waiting: false), history: [
        q("a", "sam@external", "done"), q("b", "operator@kernel", "pending"), q("i", "dev-build@qa", "pending"), q("old", "sam@external", "done"),
    ], state: &c, waitMinutes: 2, now: t0 + 60)
    if p.closed.map(\.id) != ["a"] { return "closed: \(p.closed.map(\.id))" }
    p = planRigAlerts(snapshot: snap(waiting: false), history: [
        q("a", "sam@external", "done"), q("b", "operator@kernel", "failed"), q("i", "dev-build@qa", "done"),
    ], state: &c, waitMinutes: 2, now: t0 + 120)
    if p.closed.map(\.id) != ["b"] { return "operator task / seat handoff: \(p.closed.map(\.id))" }
    if rigClosedAlertText(p.closed[0]) != "⚠️ qa failed: Task b" { return rigClosedAlertText(p.closed[0]) }
    c.prune(now: t0 + 120 + 15 * 86400)
    if !c.queueSeen.isEmpty { return "prune kept \(c.queueSeen)" }

    let html = rigWaitAlertHTML(snap(waiting: true).waitingSeats[0], screen: "a\nb\nAllow <rm>? (y/n)")
    if !html.contains("<b>qa</b> · dev-build is waiting on you: permission prompt") || !html.contains("Allow &lt;rm&gt;? (y/n)") { return html }
    if rigDigestHTML(snap(waiting: true)) != "<b>Teams</b>\n• <b>qa</b>: 1 waiting" { return rigDigestHTML(snap(waiting: true)) ?? "nil" }
    return rigDigestHTML(snap(waiting: false)) == nil ? nil : "digest for a quiet team"
}

check("waiting on you folds team seats into one row per team; rig work keeps agents-finish busy") {
    let t = Date(timeIntervalSince1970: 1_800_000_000)
    func w(_ s: String, _ st: AgentWait.State, rig: String = "", at: TimeInterval) -> AgentWait {
        AgentWait(agent: "claude", session: s, state: st, reason: "", cwd: "/x", since: t + at, path: "/p/\(s)", rig: rig, seat: rig.isEmpty ? "" : "seat-\(s)")
    }
    let split = splitRigWaits(agentWaits([
        w("mine", .waiting, at: 0), w("q1", .finished, rig: "qa", at: 1), w("d1", .finished, rig: "docs", at: 2),
        w("q2", .waiting, rig: "qa", at: 3), w("d2", .finished, rig: "docs", at: 4),
    ]))
    if split.plain.map(\.session) != ["mine"] { return "plain: \(split.plain.map(\.session))" }
    if split.rigs.map(\.rig) != ["qa", "docs"] || split.rigs[0].line != "1 waiting · 1 finished" || split.rigs[1].line != "2 finished" {
        return "groups: \(split.rigs.map { "\($0.rig): \($0.line)" })"
    }
    var clock = AfterAgentsClock(grace: 60)
    clock.update([w("q1", .working, rig: "qa", at: 0)], now: t)
    clock.update([w("q1", .finished, rig: "qa", at: 0)], rigBusy: true, now: t + 10)
    if clock.remaining(now: t + 100) != nil { return "counted down while a team had queued work" }
    clock.update([w("q1", .finished, rig: "qa", at: 0)], rigBusy: false, now: t + 200)
    return clock.due(now: t + 261) ? nil : "didn't count down once the teams were idle"
}

check("telegram runs allow only the rig Bash commands the guard knows; prompts use the owner and Plane server") {
    if !rigSystemPrompt(owner: "Sam Rivera").contains("rig queue create --source sam@external") { return "prompt lost the create form" }
    if !rigSystemPrompt().contains("--source owner@external") || ownerHandle("  ") != "owner" { return "default handle" }
    let chat = telegramSystemPrompt(owner: "Sam", planeServer: "work-plane")
    if !chat.contains("answering Sam") || !chat.contains("work-plane tools") { return "telegram prompt: \(chat.prefix(200))" }
    return rigSystemPrompt().contains("rig send") ? "prompt mentions rig send" : nil
}

// MARK: - E16: Teams review

print("Teams review:")

func teamsItem(_ key: String, _ title: String, link: String? = nil, priority: String = "P1") -> TeamsItem {
    TeamsItem(key: key, title: title, why: "asked you", priority: priority, project: "harbor", group: "work",
              source: TeamsSource(kind: .chat, name: "Harbor Devs", from: "Mia Lopez", at: "2026-12-01T10:14:00+08:00",
                                  link: link, quote: "can you\nconfirm the date?"))
}

check("teams: merge drops seen keys, open tasks (key, Teams message, title) and repeats; the rest go to pending") {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let open = OpenTaskIndex(deriveViews(doc("""
    # Todo

    ## P1 — This week
    - [ ] Reply to Alex — re: logos! {id:t_a}
    - [ ] Something {id:t_b link:https://teams.microsoft.com/l/message/19%3Aabc%40thread.v2/1795000000009?context=x}
    - [ ] Filed earlier {id:t_c teams:chat:19:x@thread.v2/111}
    - [x] Done one {id:t_d}
    """)).items)
    var state = TeamsReviewState()
    state.seen["chat:19:x@thread.v2/222"] = TeamsSeen(status: .skipped, title: "Old", source: "X", at: now)
    let out = TeamsReviewOutput(items: [
        teamsItem("chat:19:x@thread.v2/111", "Already filed by key"),
        teamsItem("chat:19:x@thread.v2/222", "Skipped before"),
        teamsItem("chat:19:y@thread.v2/1795000000009", "Same message as an open task's link"),
        teamsItem("chat:19:y@thread.v2/333", "reply to alex re logos"),
        teamsItem("chat:19:y@thread.v2/444", "New one", priority: "p0"),
        teamsItem("chat:19:y@thread.v2/444", "New one again"),
        teamsItem("chat:19:y@thread.v2/555", "Odd priority", priority: "urgent"),
        teamsItem("chat:19:y@thread.v2/666", "Done one"),
    ], context: nil)
    let fresh = mergeTeamsReview(out, into: &state, open: open, days: 7, now: now)
    if fresh.map(\.title) != ["New one", "Odd priority", "Done one"] { return "fresh: \(fresh.map(\.title))" }
    if fresh[0].priority != "P0" || fresh[1].priority != "P2" { return "priorities: \(fresh.map(\.priority))" }
    if state.pending.count != 3 || state.seen["chat:19:y@thread.v2/444"]?.status != .pending { return "pending not recorded" }
    if state.coveredFrom != now.addingTimeInterval(-7 * 86400) || state.coveredThrough != now { return "covered: \(String(describing: state.coveredFrom))" }
    let again = mergeTeamsReview(out, into: &state, open: open, days: 7, now: now + 60)
    return again.isEmpty ? nil : "second merge returned \(again.map(\.title))"
}

check("teams: unread ranges skip what's covered, with an hour's overlap; covered widens or restarts") {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day = 86400.0
    let fresh = teamsUnreadRanges(days: 7, now: now, coveredFrom: nil, coveredThrough: nil)
    if fresh != [DateInterval(start: now - 7 * day, end: now)] { return "no checkpoint: \(fresh)" }
    // Last run covered 3 days up to 2 hours ago: read the 4 days before it and the last 3 hours.
    let r = teamsUnreadRanges(days: 7, now: now, coveredFrom: now - 3 * day - 7200, coveredThrough: now - 7200)
    if r != [DateInterval(start: now - 7 * day, end: now - 3 * day - 3600), DateInterval(start: now - 10800, end: now)] { return "ranges: \(r)" }
    // A checkpoint older than the window counts for nothing.
    let old = teamsUnreadRanges(days: 1, now: now, coveredFrom: now - 30 * day, coveredThrough: now - 20 * day)
    if old != [DateInterval(start: now - day, end: now)] { return "old: \(old)" }
    let w = teamsWidenCovered(days: 1, now: now, from: now - 7 * day, through: now - 3600)
    if w.from != now - 7 * day || w.through != now { return "widen: \(w)" }
    let gap = teamsWidenCovered(days: 1, now: now, from: now - 30 * day, through: now - 20 * day)
    return gap.from == now - day && gap.through == now ? nil : "restart: \(gap)"
}

check("teams: picks file tasks once with src:teams and a teams: key; skipped ones leave pending for good") {
    let path = try tempTodoPath()
    try write(path, "# Todo\n\n## P1 — This week\n\n## Done\n")
    let a = teamsItem("chat:19:y@thread.v2/444", "Reply to Mia on the go-live date", link: "https://teams.microsoft.com/l/message/y/444")
    var b = teamsItem("channel:t/c/555", "Sign off the template", priority: "P3")
    b.due = "next week"
    let ids = try fileTeamsItems(todoPath: path, [a, b], today: "2026-12-02")
    let again = try fileTeamsItems(todoPath: path, [a], today: "2026-12-02")
    if again != [a.key: ids[a.key]!] { return "filed twice: \(again) vs \(ids)" }
    let text = try read(path)
    for want in ["- [ ] Reply to Mia on the go-live date {id:\(ids[a.key]!) added:2026-12-02 project:harbor group:work src:teams link:https://teams.microsoft.com/l/message/y/444 note:\"From Harbor Devs · Mia Lopez: can you confirm the date?\" teams:chat:19:y@thread.v2/444}",
                 "## P3 — Someday\n- [ ] Sign off the template {id:"] where !text.contains(want) {
        return "missing \(want)\nin:\n\(text)"
    }
    if text.contains("next week") { return "a non-date due was kept" }
    var state = TeamsReviewState()
    state.pending = [a, b, teamsItem("chat:19:y@thread.v2/999", "Not decided")]
    recordTeamsDecisions(&state, added: [a.key: ids[a.key]!], skipped: [b.key], items: [a, b], now: Date())
    if state.pending.map(\.key) != ["chat:19:y@thread.v2/999"] { return "pending: \(state.pending.map(\.key))" }
    if state.seen[a.key]?.status != .added || state.seen[a.key]?.taskId != ids[a.key] || state.seen[b.key]?.status != .skipped { return "seen: \(state.seen)" }
    return nil
}

check("teams: state round-trips, prunes decided items after 60 days, keeps pending") {
    let path = try tempTodoPath()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var state = TeamsReviewState()
    state.seen["old"] = TeamsSeen(status: .skipped, title: "Old", source: "X", at: now - 61 * 86400)
    state.seen["oldPending"] = TeamsSeen(status: .pending, title: "P", source: "X", at: now - 61 * 86400)
    state.seen["new"] = TeamsSeen(status: .added, title: "New", source: "X", at: now - 86400, taskId: "t_1")
    state.pending = [teamsItem("k", "Pending")]
    state.prune(now: now)
    let statePath = teamsReviewStatePath(forTodoPath: path)
    try writeTeamsReviewState(state, path: statePath)
    let back = readTeamsReviewState(path: statePath)
    if back != state { return "round trip differs" }
    if Set(back.seen.keys) != ["oldPending", "new"] { return "prune kept \(back.seen.keys.sorted())" }
    let ctx = teamsContextPath(forTodoPath: path)
    if readTeamsContext(path: ctx) != nil { return "context before writing" }
    try writeTeamsContext("# One", path: ctx)
    try writeTeamsContext("# Two", path: ctx)
    if readTeamsContext(path: ctx) != "# Two\n" || (try? read(ctx + ".bak")) != "# One\n" { return "context or .bak wrong" }
    return readTeamsReviewState(path: "/nonexistent/x.json") == TeamsReviewState() ? nil : "missing file isn't empty state"
}

check("teams: the prompt carries the window, checkpoint, context, picks, surfaced keys and open tasks") {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let tz = TimeZone(identifier: "Asia/Manila")!
    let open = OpenTaskIndex(deriveViews(doc("# Todo\n\n## P1 — This week\n- [ ] Review Kai's repo {id:t_a}\n")).items)
    let first = teamsReviewPrompt(days: 7, now: now, state: TeamsReviewState(), context: nil, open: open, rebuild: false, timeZone: tz)
    for want in ["last 7 days", "Read messages sent in that whole window", "## Build their context first", "## People", "Review Kai's repo"] where !first.contains(want) {
        return "first run lacks \(want)"
    }
    var state = TeamsReviewState()
    state.coveredFrom = now - 3 * 86400
    state.coveredThrough = now - 7200
    state.seen["chat:19:x/1"] = TeamsSeen(status: .added, title: "Reply to Alex", source: "Product x QA", at: now - 100)
    state.seen["chat:19:x/2"] = TeamsSeen(status: .skipped, title: "FYI deploy", source: "Harbor Devs", at: now - 50)
    let later = teamsReviewPrompt(days: 7, now: now, state: state, context: "# Me in Teams\nPM for Harbor.", open: open, rebuild: false, timeZone: tz)
    for want in ["were reviewed already", "PM for Harbor.", "- added: Reply to Alex (Product x QA)", "- skipped: FYI deploy (Harbor Devs)",
                 "- chat:19:x/1: Reply to Alex", "+08:00"] where !later.contains(want) {
        return "later run lacks \(want)\n\(later)"
    }
    if later.contains("## Build their context first") { return "later run rebuilds the context" }
    let rebuilt = teamsReviewPrompt(days: 7, now: now, state: state, context: "# Old", open: open, rebuild: true, timeZone: tz)
    if !rebuilt.contains("## Build their context first") || !rebuilt.contains("# Old") { return "rebuild prompt" }
    // The schema must parse, and decode a sample answer with nulls.
    guard (try? JSONSerialization.jsonObject(with: Data(teamsReviewSchema.utf8))) != nil else { return "schema isn't JSON" }
    let sample = #"{"items":[{"key":"chat:1/2","title":"T","why":"w","priority":"P1","due":null,"project":null,"group":null,"source":{"kind":"channel","name":"Work › General","from":"Alex","at":"2026-12-01T10:00:00Z","link":null,"quote":"q"}}],"context":null}"#
    let decoded = try JSONDecoder().decode(TeamsReviewOutput.self, from: Data(sample.utf8))
    return decoded.items.first?.source.kind == .channel && decoded.context == nil ? nil : "sample didn't decode"
}

check("hooks/teams-guard.sh: Microsoft 365 reads and The List's reads run; sends, other MCP and Bash don't") {
    func exitCode(_ tool: String) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [projectDir.appendingPathComponent("hooks/teams-guard.sh").path]
        p.environment = ["PATH": "/usr/bin:/bin", "COMPANION_WRITE_OK": "1"]
        let input = Pipe()
        p.standardInput = input
        p.standardError = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: ["tool_name": tool, "tool_input": [:]]))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus
    }
    let cases: [(String, Int32)] = [
        ("mcp__claude_ai_Microsoft_365__get_me", 0), ("mcp__claude_ai_Microsoft_365__chat_message_search", 0),
        ("mcp__claude_ai_Microsoft_365__teams_list_chats", 0), ("mcp__claude_ai_Microsoft_365__teams_list_channel_messages", 0),
        ("mcp__claude_ai_Microsoft_365__read_resource", 0), ("mcp__the-list__list_todos", 0), ("mcp__the-list__get_settings", 0),
        ("Read", 0), ("StructuredOutput", 0),
        ("mcp__claude_ai_Microsoft_365__teams_send_chat_message", 2), ("mcp__claude_ai_Microsoft_365__teams_reply_channel_message", 2),
        ("mcp__claude_ai_Microsoft_365__outlook_create_draft", 2), ("mcp__claude_ai_Microsoft_365__Teams_Send_Chat_Message", 2),
        ("mcp__the-list__add_todo", 2), ("mcp__work-plane__workitem", 2), ("mcp__claude_ai_Gmail__search", 2),
        ("Bash", 2), ("Write", 2), ("Edit", 2), ("WebFetch", 2), ("Task", 2),
    ]
    var wrong: [String] = []
    for (tool, want) in cases {
        let got = try exitCode(tool)
        if got != want { wrong.append("\(tool): \(got), want \(want)") }
    }
    return wrong.isEmpty ? nil : wrong.joined(separator: "\n")
}

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
