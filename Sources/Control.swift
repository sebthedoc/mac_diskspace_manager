import Foundation
import AppKit

// Remote control: the same binary is also a command-line tool and an MCP
// server, so scripts and AI assistants can read scan results and start scans.
//
//   DiskSpaceManager status | latest | history | scan | cancel | mcp | help
//
// Saved results are read straight from disk (works even if the app is
// closed). Starting/stopping a scan talks to the running app over a Unix
// socket, launching the app in the background first if needed — so the scan
// runs with the app's own folder permissions and shows up live in its window.

let controlCommands: Set<String> = ["status", "latest", "results", "history", "scan",
                                    "cancel", "mcp", "help", "--help", "-h"]

enum ControlPaths {
    static var socket: String {
        ScanStore.directory.deletingLastPathComponent().appendingPathComponent("control.sock").path
    }
}

// MARK: - Socket plumbing

private func makeAddress(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < capacity else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (i, b) in bytes.enumerated() { buf[i] = b }
        buf[bytes.count] = 0
    }
    return addr
}

private func configure(_ fd: Int32, timeout: Double) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw -> Bool in
        guard var p = raw.baseAddress else { return true }
        var left = raw.count
        while left > 0 {
            let n = write(fd, p, left)
            if n <= 0 { return false }
            p += n; left -= n
        }
        return true
    }
}

/// Read until EOF, or until a newline if `line` is set.
private func readAll(_ fd: Int32, line: Bool, limit: Int = 64 << 20) -> Data {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while out.count < limit {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        out.append(buf, count: n)
        if line, buf[0..<n].contains(10) { break }
    }
    return out
}

/// Listens on the control socket inside the app. Each connection carries one
/// JSON request line; `handler` runs on the main thread and returns the reply.
final class ControlServer: @unchecked Sendable {
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let handler: (Data) -> Data

    init(handler: @escaping (Data) -> Data) { self.handler = handler }

    func start() {
        let path = ControlPaths.socket
        guard fd < 0, var addr = makeAddress(path) else { return }
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok, listen(fd, 16) == 0 else {
            NSLog("Control socket unavailable at \(path)")
            close(fd); fd = -1
            return
        }
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        src.setEventHandler { [weak self] in self?.acceptPending() }
        src.resume()
        source = src
    }

    func stop() {
        source?.cancel()
        if fd >= 0 { close(fd); fd = -1 }
        unlink(ControlPaths.socket)
    }

    private func acceptPending() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            DispatchQueue.global(qos: .utility).async { [self] in serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        // Accepted sockets inherit O_NONBLOCK from the listener; undo that.
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        configure(client, timeout: 5)
        let request = readAll(client, line: true, limit: 1 << 20)
        let reply = DispatchQueue.main.sync { handler(request) }
        _ = writeAll(client, reply + Data([10]))
    }
}

enum ControlClient {
    /// Send one request to the running app. Nil if the app isn't running.
    static func send(_ request: [String: Any], timeout: Double = 15) -> [String: Any]? {
        guard var addr = makeAddress(ControlPaths.socket) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        configure(fd, timeout: timeout)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected,
              let body = try? JSONSerialization.data(withJSONObject: request),
              writeAll(fd, body + Data([10])) else { return nil }
        let data = readAll(fd, line: false)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Like `send`, but starts the app in the background first if needed.
    static func sendLaunching(_ request: [String: Any]) -> [String: Any]? {
        if let reply = send(request) { return reply }
        launchApp()
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            if let reply = send(request) { return reply }
        }
        return nil
    }

    /// Open the .app this binary lives in (falls back to the bundle id).
    static func launchApp() {
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
        let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = app.pathExtension == "app"
            ? ["-g", app.path]
            : ["-g", "-b", "com.free.diskspacemanager"]
        try? task.run()
        task.waitUntilExit()
    }
}

// MARK: - App side

extension AppModel {
    /// Handle one control request. Runs on the main thread.
    func handleControl(_ request: [String: Any]) -> [String: Any] {
        switch request["cmd"] as? String {
        case "status":
            return controlStatus()
        case "scan":
            if isScanning {
                var s = controlStatus()
                s["ok"] = false
                s["error"] = "A scan is already running."
                return s
            }
            if let raw = request["path"] as? String, !raw.isEmpty {
                let path = (raw as NSString).expandingTildeInPath
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                    return ["ok": false, "error": "Not a folder: \(path)"]
                }
                scanRootURL = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            }
            refreshDiskSpace()
            startScan()
            return ["ok": true, "scan_id": liveID?.uuidString ?? "", "root": scanRootURL.path]
        case "cancel":
            guard isScanning else { return ["ok": false, "error": "No scan is running."] }
            cancelScan()
            return ["ok": true, "scan_id": liveID?.uuidString ?? ""]
        default:
            return ["ok": false, "error": "Unknown command."]
        }
    }

    func controlStatus() -> [String: Any] {
        var s: [String: Any] = ["ok": true, "app_running": true, "scanning": isScanning]
        if isScanning, let live = liveTree, let id = liveID {
            live.lock.lock()
            let top = Report.json(live.root, depth: 1, top: 10)
            live.lock.unlock()
            s["scan"] = [
                "id": id.uuidString,
                "root": live.root.url.path,
                "items_scanned": scannedCount,
                "elapsed_seconds": Int(Date().timeIntervalSince(liveStarted ?? Date())),
                "seconds_since_progress": Int(Date().timeIntervalSince(lastProgressAt)),
                "current_folder": liveProgress?.currentFolder ?? "",
                "so_far": top,
            ] as [String: Any]
        }
        return s
    }
}

// MARK: - Reports

enum Report {
    static func count(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }

    static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

    static func relative(_ d: Date) -> String {
        RelativeDateTimeFormatter().localizedString(for: d, relativeTo: Date())
    }

    /// Find a node by absolute path or a path relative to the root.
    static func find(_ root: FileNode, path: String?) -> FileNode? {
        guard let path, !path.isEmpty else { return root }
        var p = (path as NSString).expandingTildeInPath
        let rootPath = root.url.path
        if p.hasPrefix("/") {
            if p == rootPath || p == rootPath + "/" { return root }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            guard p.hasPrefix(prefix) else { return nil }
            p = String(p.dropFirst(prefix.count))
        }
        var node = root
        for comp in p.split(separator: "/") where comp != "." {
            guard let next = node.children.first(where: { $0.name == comp }) else { return nil }
            node = next
        }
        return node
    }

    /// Largest-first tree, `depth` levels below `node`, `top` entries per level.
    /// Caller holds the tree's lock if it's the live scan.
    static func json(_ node: FileNode, depth: Int, top: Int) -> [String: Any] {
        var d: [String: Any] = ["path": node.url.path, "name": node.name, "size": node.size,
                                "size_human": format(node.size), "is_dir": node.isDirectory]
        if node.isDirectory { d["files"] = node.fileCount }
        if node.isDirectory && depth > 0 {
            let kids = node.children.sorted { $0.size > $1.size }
            d["children"] = kids.prefix(top).map { json($0, depth: depth - 1, top: top) }
            if kids.count > top {
                let rest = kids.dropFirst(top)
                d["more_items"] = rest.count
                d["more_size"] = rest.reduce(Int64(0)) { $0 + $1.size }
            }
        }
        return d
    }

    static func text(_ node: FileNode, depth: Int, top: Int) -> String {
        var lines = ["\(node.url.path)  \(format(node.size))  (\(count(node.fileCount)) files)"]
        func pad(_ s: String) -> String { String(repeating: " ", count: max(0, 10 - s.count)) + s }
        func walk(_ n: FileNode, level: Int) {
            let indent = String(repeating: "  ", count: level)
            let kids = n.children.sorted { $0.size > $1.size }
            for c in kids.prefix(top) {
                let extra = c.isDirectory ? "/  (\(count(c.fileCount)) files)" : ""
                lines.append("\(indent)\(pad(format(c.size)))  \(c.name)\(extra)")
                if c.isDirectory && level < depth { walk(c, level: level + 1) }
            }
            if kids.count > top {
                let rest = kids.dropFirst(top)
                let size = rest.reduce(Int64(0)) { $0 + $1.size }
                lines.append("\(indent)\(pad(format(size)))  … \(rest.count) more")
            }
        }
        if depth > 0 { walk(node, level: 1) }
        return lines.joined(separator: "\n")
    }

    static func recordJSON(_ r: ScanRecord) -> [String: Any] {
        ["id": r.id.uuidString, "root": r.rootPath, "date": iso(r.date),
         "duration_seconds": Int(r.duration), "total_size": r.totalSize,
         "total_size_human": format(r.totalSize), "files": r.fileCount,
         "items": r.itemCount, "complete": r.complete]
    }

    static func recordLine(_ r: ScanRecord) -> String {
        let when = r.date.formatted(date: .abbreviated, time: .shortened)
        return "\(r.rootPath)  ·  \(when) (\(relative(r.date)))  ·  \(format(r.totalSize)), "
            + "\(count(r.fileCount)) files  ·  took \(duration(r.duration))"
            + (r.complete ? "" : "  ·  STOPPED (partial)")
    }

    static func disk(for path: String) -> (name: String, free: Int64, total: Int64)? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey,
                                         .volumeTotalCapacityKey, .volumeLocalizedNameKey]
        guard let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
              let free = v.volumeAvailableCapacityForImportantUsage,
              let total = v.volumeTotalCapacity else { return nil }
        return (v.volumeLocalizedName ?? "Disk", free, Int64(total))
    }

    static func diskJSON(_ path: String) -> [String: Any]? {
        guard let d = disk(for: path) else { return nil }
        return ["volume": d.name, "free": d.free, "free_human": format(d.free),
                "total": d.total, "total_human": format(d.total)]
    }

    static func diskLine(_ path: String) -> String? {
        guard let d = disk(for: path) else { return nil }
        return "Disk \"\(d.name)\": \(format(d.free)) free of \(format(d.total))"
    }
}

// MARK: - Operations (shared by CLI and MCP)

struct Output {
    var ok = true
    var json: [String: Any]
    var text: String
}

enum Ops {
    static func fail(_ message: String) -> Output {
        Output(ok: false, json: ["ok": false, "error": message], text: "Error: \(message)")
    }

    static func liveScanLines(_ status: [String: Any]) -> [String] {
        guard status["scanning"] as? Bool == true, let scan = status["scan"] as? [String: Any] else { return [] }
        let root = scan["root"] as? String ?? "?"
        let items = scan["items_scanned"] as? Int ?? 0
        let secs = Double(scan["elapsed_seconds"] as? Int ?? 0)
        var lines = ["Scan in progress: \(root) — \(Report.count(items)) items in \(Report.duration(secs))"]
        let idle = scan["seconds_since_progress"] as? Int ?? 0
        if idle >= 30 {
            lines.append("  ⚠️ No progress for \(Report.duration(Double(idle))) — stuck at \(scan["current_folder"] as? String ?? "?"). "
                + "Most likely a macOS privacy prompt is waiting on screen for someone to click. "
                + "Fix for good: give Disk Space Manager Full Disk Access (System Settings → Privacy & Security).")
        }
        if let so = scan["so_far"] as? [String: Any], let kids = so["children"] as? [[String: Any]] {
            lines.append("  So far: \(so["size_human"] as? String ?? "?")")
            for k in kids.prefix(10) {
                lines.append("    \(k["size_human"] as? String ?? "?")  \(k["name"] as? String ?? "?")")
            }
        }
        return lines
    }

    static func status() -> Output {
        let app = ControlClient.send(["cmd": "status"], timeout: 3)
        let history = ScanStore.loadIndex()
        var json: [String: Any] = ["ok": true, "app_running": app != nil,
                                   "scanning": app?["scanning"] as? Bool ?? false]
        if let scan = app?["scan"] { json["scan"] = scan }
        var lines: [String] = []
        if let app { lines += liveScanLines(app) }
        if app == nil { lines.append("App is not running (a scan will start it in the background).") }
        else if app?["scanning"] as? Bool != true { lines.append("No scan running.") }
        if let latest = history.first {
            json["latest"] = Report.recordJSON(latest)
            lines.append("Latest saved scan: " + Report.recordLine(latest))
        } else {
            lines.append("No saved scans yet.")
        }
        let diskPath = history.first?.rootPath ?? NSHomeDirectory()
        if let d = Report.diskJSON(diskPath) { json["disk"] = d }
        if let line = Report.diskLine(diskPath) { lines.append(line) }
        return Output(json: json, text: lines.joined(separator: "\n"))
    }

    static func history() -> Output {
        let records = ScanStore.loadIndex()
        let lines = records.isEmpty ? ["No saved scans yet."]
            : records.enumerated().map { "\($0.offset == 0 ? "*" : " ") \($0.element.id.uuidString)  \(Report.recordLine($0.element))" }
        return Output(json: ["ok": true, "scans": records.map(Report.recordJSON)],
                      text: lines.joined(separator: "\n"))
    }

    static func latest(id: String?, path: String?, depth: Int, top: Int) -> Output {
        let records = ScanStore.loadIndex()
        let record: ScanRecord?
        if let id, !id.isEmpty {
            record = records.first { $0.id.uuidString.lowercased().hasPrefix(id.lowercased()) }
            guard record != nil else { return fail("No saved scan with id \(id).") }
        } else {
            record = records.first
        }
        guard let record else { return fail("No saved scans yet. Run a scan first.") }
        guard let root = try? ScanStore.readTree(id: record.id, rootURL: record.rootURL) else {
            return fail("Could not read saved scan \(record.id.uuidString).")
        }
        guard let node = Report.find(root, path: path) else {
            return fail("\(path ?? "") is not inside the scanned folder \(record.rootPath) (or wasn't found in the scan).")
        }
        var json: [String: Any] = ["ok": true, "scan": Report.recordJSON(record),
                                   "tree": Report.json(node, depth: depth, top: top)]
        var lines = ["Scan: " + Report.recordLine(record)]
        if let d = Report.diskJSON(record.rootPath) { json["disk"] = d }
        if let line = Report.diskLine(record.rootPath) { lines.append(line) }
        if let app = ControlClient.send(["cmd": "status"], timeout: 2), app["scanning"] as? Bool == true {
            json["scan_in_progress"] = app["scan"]
            lines.append("(A newer scan is running — see `status`.)")
        }
        lines.append("")
        lines.append(Report.text(node, depth: depth, top: top))
        return Output(json: json, text: lines.joined(separator: "\n"))
    }

    static func cancel() -> Output {
        guard let reply = ControlClient.send(["cmd": "cancel"]) else { return fail("The app is not running.") }
        guard reply["ok"] as? Bool == true else { return fail(reply["error"] as? String ?? "Cancel failed.") }
        return Output(json: reply, text: "Scan stopped. The partial result is saved (marked stopped).")
    }

    /// Start a scan in the app. With `wait`, block until it finishes (or
    /// `timeout` seconds pass) and return its results.
    static func scan(path: String?, wait: Bool, timeout: Double?, depth: Int, top: Int,
                     progress: ((Int) -> Void)? = nil) -> Output {
        guard let reply = ControlClient.sendLaunching(["cmd": "scan", "path": path ?? ""]) else {
            return fail("Could not start or reach Disk Space Manager.")
        }
        guard reply["ok"] as? Bool == true, let id = reply["scan_id"] as? String else {
            let msg = reply["error"] as? String ?? "Scan failed to start."
            let extra = liveScanLines(reply)
            return Output(ok: false, json: reply,
                          text: (["Error: \(msg)"] + extra).joined(separator: "\n"))
        }
        let root = reply["root"] as? String ?? "?"
        guard wait else {
            return Output(json: reply, text: "Scan started: \(root) (id \(id)). Check progress with `status`; results with `latest` when done.")
        }

        let started = Date()
        while true {
            Thread.sleep(forTimeInterval: 2)
            guard let s = ControlClient.send(["cmd": "status"]) else {
                return fail("Lost contact with the app while scanning.")
            }
            let scan = s["scan"] as? [String: Any]
            guard s["scanning"] as? Bool == true, scan?["id"] as? String == id else { break }
            progress?(scan?["items_scanned"] as? Int ?? 0)
            if let timeout, Date().timeIntervalSince(started) > timeout {
                var json = s
                json["timed_out"] = true
                return Output(json: json, text: (["Still scanning after \(Report.duration(timeout)) — it keeps running in the app. Check later with `status` / `latest`."]
                    + liveScanLines(s)).joined(separator: "\n"))
            }
        }
        // The app saves the index right after the scan ends; give it a moment.
        for _ in 0..<40 {
            if ScanStore.loadIndex().contains(where: { $0.id.uuidString == id }) {
                return latest(id: id, path: nil, depth: depth, top: top)
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return fail("The scan ended but no result was saved (nothing could be read?).")
    }
}

// MARK: - CLI

enum CLI {
    static let usage = """
    Disk Space Manager — command line / AI control

    Usage: DiskSpaceManager <command> [options]

      status                      Is a scan running? Latest scan summary, free disk space.
      latest [options]            Results of the latest saved scan (alias: results).
          --path P                  Show a subfolder (absolute, ~/…, or relative to the scan root)
          --depth N                 Levels to expand (default 2)
          --top N                   Largest entries per folder (default 15)
          --id ID                   A specific saved scan (see `history`; prefix is enough)
      history                     List saved scans (newest first).
      scan [PATH] [--wait] [--timeout SEC]
                                  Start a new scan in the app (default: the last scanned
                                  folder). Starts the app in the background if needed.
                                  --wait blocks until done and prints the results.
      cancel                      Stop the running scan.
      mcp                         Run as an MCP server over stdio (for AI assistants).

      --json                      Machine-readable output (any command).
    """

    static func run(_ args: [String]) -> Int32 {
        guard let cmd = args.first else { print(usage); return 0 }
        var rest = Array(args.dropFirst())
        let json = rest.contains("--json")
        rest.removeAll { $0 == "--json" }

        func value(_ flag: String) -> String? {
            guard let i = rest.firstIndex(of: flag), i + 1 < rest.count else { return nil }
            let v = rest[i + 1]
            rest.removeSubrange(i...(i + 1))
            return v
        }
        func flag(_ name: String) -> Bool {
            guard let i = rest.firstIndex(of: name) else { return false }
            rest.remove(at: i)
            return true
        }

        let out: Output
        switch cmd {
        case "help", "--help", "-h":
            print(usage); return 0
        case "mcp":
            MCPServer.run(); return 0
        case "status":
            out = Ops.status()
        case "history":
            out = Ops.history()
        case "latest", "results":
            let path = value("--path"), id = value("--id")
            let depth = Int(value("--depth") ?? "") ?? 2
            let top = Int(value("--top") ?? "") ?? 15
            out = Ops.latest(id: id, path: path ?? rest.first, depth: depth, top: top)
        case "scan":
            let wait = flag("--wait")
            let timeout = Double(value("--timeout") ?? "")
            let depth = Int(value("--depth") ?? "") ?? 2
            let top = Int(value("--top") ?? "") ?? 15
            let isTTY = isatty(STDERR_FILENO) != 0
            out = Ops.scan(path: rest.first, wait: wait, timeout: timeout, depth: depth, top: top) { n in
                guard isTTY else { return }
                FileHandle.standardError.write("\rScanning… \(Report.count(n)) items".data(using: .utf8)!)
            }
            if wait && isTTY { FileHandle.standardError.write("\r\u{1B}[K".data(using: .utf8)!) }
        case "cancel":
            out = Ops.cancel()
        default:
            print(usage); return 2
        }

        if json {
            let data = (try? JSONSerialization.data(withJSONObject: out.json,
                                                     options: [.prettyPrinted, .sortedKeys])) ?? Data()
            print(String(decoding: data, as: UTF8.self))
        } else {
            print(out.text)
        }
        return out.ok ? 0 : 1
    }
}

// MARK: - MCP server (JSON-RPC 2.0 over stdio, newline-delimited)

enum MCPServer {
    static let tools: [[String: Any]] = [
        [
            "name": "disk_status",
            "description": "Disk Space Manager: whether a scan is running (with live progress), a summary of the latest saved scan, and free/total disk space.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "get_scan_results",
            "description": "Disk Space Manager: largest folders/files from the latest saved scan (or a given one), largest first. Use `path` to drill into a subfolder.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Subfolder to show: absolute, ~/…, or relative to the scan root. Default: the scan root."],
                    "depth": ["type": "integer", "description": "Levels to expand (default 2)."],
                    "top": ["type": "integer", "description": "Largest entries per folder (default 15)."],
                    "scan_id": ["type": "string", "description": "A saved scan id from list_scans (default: latest)."],
                ],
            ],
        ],
        [
            "name": "list_scans",
            "description": "Disk Space Manager: list saved scans, newest first (id, folder, date, total size).",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "start_scan",
            "description": "Disk Space Manager: start a new scan (launches the app in the background if needed). By default waits for it to finish and returns the results; a long scan keeps running after the wait times out — then check disk_status / get_scan_results later.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Folder to scan. Default: the folder of the last scan."],
                    "wait": ["type": "boolean", "description": "Wait for the scan to finish (default true)."],
                    "timeout_seconds": ["type": "integer", "description": "Max seconds to wait (default 600)."],
                    "depth": ["type": "integer", "description": "Levels of results to return (default 2)."],
                    "top": ["type": "integer", "description": "Largest entries per folder (default 15)."],
                ],
            ],
        ],
        [
            "name": "cancel_scan",
            "description": "Disk Space Manager: stop the running scan (the partial result is kept).",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
    ]

    static func run() {
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                send(["jsonrpc": "2.0", "id": NSNull(),
                      "error": ["code": -32700, "message": "Parse error"]])
                continue
            }
            guard let id = msg["id"] else { continue }   // notification
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                send(["jsonrpc": "2.0", "id": id, "result": [
                    "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "disk-space-manager", "version": "1.1"],
                ] as [String: Any]])
            case "ping":
                send(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
            case "tools/list":
                send(["jsonrpc": "2.0", "id": id, "result": ["tools": tools]])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let a = params["arguments"] as? [String: Any] ?? [:]
                let out = call(name, a)
                send(["jsonrpc": "2.0", "id": id, "result": [
                    "content": [["type": "text", "text": out.text]],
                    "isError": !out.ok,
                ] as [String: Any]])
            default:
                send(["jsonrpc": "2.0", "id": id,
                      "error": ["code": -32601, "message": "Method not found: \(method)"]])
            }
        }
    }

    static func call(_ name: String, _ a: [String: Any]) -> Output {
        func int(_ k: String, _ d: Int) -> Int { (a[k] as? NSNumber)?.intValue ?? Int(a[k] as? String ?? "") ?? d }
        switch name {
        case "disk_status": return Ops.status()
        case "list_scans": return Ops.history()
        case "get_scan_results":
            return Ops.latest(id: a["scan_id"] as? String, path: a["path"] as? String,
                              depth: int("depth", 2), top: int("top", 15))
        case "start_scan":
            return Ops.scan(path: a["path"] as? String, wait: a["wait"] as? Bool ?? true,
                            timeout: Double(int("timeout_seconds", 600)),
                            depth: int("depth", 2), top: int("top", 15))
        case "cancel_scan": return Ops.cancel()
        default: return Ops.fail("Unknown tool \(name).")
        }
    }

    static func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        FileHandle.standardOutput.write(data + Data([10]))
    }
}
