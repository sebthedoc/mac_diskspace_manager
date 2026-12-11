import SwiftUI
import AppKit

// MARK: - Model

/// A node in the scanned file tree. Reference type so we can mutate sizes
/// bottom-up during scanning and walk back up to a parent when deleting.
/// Identity (`id`) is the object identity, which keeps nodes small — a home
/// folder scan can hold millions of them.
final class FileNode: Identifiable {
    let name: String
    let isDirectory: Bool
    var size: Int64 = 0
    var fileCount: Int = 0        // total files contained (recursive)
    var children: [FileNode] = []
    weak var parent: FileNode?
    /// Only set on a tree's root; every other URL is derived from the parent
    /// chain, so we don't store (or persist) millions of full paths.
    private let rootURL: URL?

    init(name: String, isDirectory: Bool, parent: FileNode?) {
        self.name = name
        self.isDirectory = isDirectory
        self.parent = parent
        self.rootURL = nil
    }

    init(rootURL: URL) {
        self.name = displayName(of: rootURL)
        self.isDirectory = true
        self.parent = nil
        self.rootURL = rootURL
    }

    var url: URL {
        if let rootURL { return rootURL }
        guard let parent else { return URL(fileURLWithPath: name) }
        return parent.url.appendingPathComponent(name, isDirectory: isDirectory)
    }
}

/// One scanned tree plus the lock that guards it. The live scan mutates its
/// tree from a background thread; saved trees are mutated only by Trash.
final class ScanTree: @unchecked Sendable {
    let root: FileNode
    let lock = NSLock()
    init(root: FileNode) { self.root = root }

    /// Root size and file count, read under the lock.
    func totals() -> (size: Int64, files: Int) {
        lock.lock(); defer { lock.unlock() }
        return (root.size, root.fileCount)
    }
}

/// Counter used to report scan progress. `items` is touched only by the
/// scanning thread; `currentFolder` is also read by the UI/control side.
final class ScanProgress: @unchecked Sendable {
    var items: Int = 0
    private let lock = NSLock()
    private var folder = ""
    /// The folder being listed right now — if the scan stalls, this is
    /// usually one waiting for a macOS privacy prompt.
    var currentFolder: String {
        get { lock.lock(); defer { lock.unlock() }; return folder }
        set { lock.lock(); folder = newValue; lock.unlock() }
    }
}

/// Thread-safe cancellation flag. The UI sets it from the main thread;
/// the background scanner reads it. Sendable so it can cross threads.
final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

/// Metadata for a saved scan. The tree itself lives in its own file.
struct ScanRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let rootPath: String
    let date: Date
    var duration: Double
    var totalSize: Int64
    var fileCount: Int
    var itemCount: Int
    var complete: Bool
    var storageBytes: Int

    var rootURL: URL { URL(fileURLWithPath: rootPath, isDirectory: true) }
}

// MARK: - Scan engine

enum Scanner {
    static let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey,
                                         .fileSizeKey, .totalFileAllocatedSizeKey]

    /// Scan the immediate contents of an already-created directory node,
    /// recursing into subfolders. Runs off the main thread. Nodes are
    /// attached to the tree *as they are discovered* (under `lock`) and their
    /// sizes propagate up to ancestors live, so the UI can render progress
    /// while the scan is still running. `lock` guards every structural change
    /// so the main thread can safely read a snapshot at any moment.
    static func scanChildren(of node: FileNode,
                             at url: URL,
                             lock: NSLock,
                             progress: ScanProgress,
                             onProgress: @escaping (Int) -> Void,
                             isCancelled: @escaping () -> Bool) {
        if isCancelled() { return }
        progress.currentFolder = url.path
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: []   // include hidden files — caches/dot-dirs hide the bulk
        ) else { return }

        for childURL in contents {
            if isCancelled() { return }
            scan(url: childURL, parent: node, lock: lock, progress: progress,
                 onProgress: onProgress, isCancelled: isCancelled)
        }
    }

    private static func scan(url: URL,
                             parent: FileNode,
                             lock: NSLock,
                             progress: ScanProgress,
                             onProgress: @escaping (Int) -> Void,
                             isCancelled: @escaping () -> Bool) {
        let values = try? url.resourceValues(forKeys: Set(keys))
        let isSymlink = values?.isSymbolicLink ?? false
        let isDir = values?.isDirectory ?? false

        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        let node = FileNode(name: name, isDirectory: isDir, parent: parent)

        // Attach immediately so the folder shows up in the list right away.
        lock.lock(); parent.children.append(node); lock.unlock()

        progress.items += 1
        if progress.items % 1500 == 0 { onProgress(progress.items) }

        // Never follow symlinks — avoids loops and double counting.
        if isSymlink || !isDir {
            let bytes = Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
            addSize(bytes, to: node, lock: lock)
            return
        }

        // Directory: recurse. Its size grows as descendants are counted.
        scanChildren(of: node, at: url, lock: lock, progress: progress,
                     onProgress: onProgress, isCancelled: isCancelled)
    }

    /// Record a file's size on its node and add it to every ancestor's running
    /// total, so directory sizes climb live as their contents are discovered.
    private static func addSize(_ bytes: Int64, to node: FileNode, lock: NSLock) {
        lock.lock()
        node.size += bytes
        node.fileCount += 1
        var p = node.parent
        while let cur = p {
            cur.size += bytes
            cur.fileCount += 1
            p = cur.parent
        }
        lock.unlock()
    }
}

// MARK: - Persistence

/// Compact binary encoding of a tree: pre-order, one record per node —
/// flags, name, size, file count, child count — with varint integers.
/// The result is LZFSE-compressed on disk.
enum TreeCodec {
    static let magic: [UInt8] = Array("DSM1".utf8)
    struct CorruptData: Error {}

    /// Caller must hold the tree's lock.
    static func encode(_ root: FileNode) -> [UInt8] {
        var out = magic
        out.reserveCapacity(1 << 20)
        func putVar(_ value: UInt64) {
            var v = value
            while v >= 0x80 { out.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
            out.append(UInt8(v))
        }
        func write(_ n: FileNode) {
            out.append(n.isDirectory ? 1 : 0)
            putVar(UInt64(n.name.utf8.count))
            out.append(contentsOf: n.name.utf8)
            putVar(UInt64(max(0, n.size)))
            putVar(UInt64(max(0, n.fileCount)))
            putVar(UInt64(n.children.count))
            for c in n.children { write(c) }
        }
        write(root)
        return out
    }

    static func decode(_ bytes: [UInt8], rootURL: URL) throws -> FileNode {
        guard bytes.count > magic.count, Array(bytes[0..<magic.count]) == magic else { throw CorruptData() }
        return try bytes.withUnsafeBufferPointer { buf -> FileNode in
            var i = magic.count
            func getVar() throws -> UInt64 {
                var result: UInt64 = 0
                var shift: UInt64 = 0
                while true {
                    guard i < buf.count, shift <= 63 else { throw CorruptData() }
                    let b = buf[i]; i += 1
                    result |= UInt64(b & 0x7F) << shift
                    if b < 0x80 { return result }
                    shift += 7
                }
            }
            func read(parent: FileNode?) throws -> FileNode {
                guard i < buf.count else { throw CorruptData() }
                let isDir = buf[i] & 1 == 1; i += 1
                let len = Int(truncatingIfNeeded: try getVar())
                guard len >= 0, i + len <= buf.count else { throw CorruptData() }
                let name = String(decoding: UnsafeBufferPointer(rebasing: buf[i..<(i + len)]), as: UTF8.self)
                i += len
                let node = parent == nil
                    ? FileNode(rootURL: rootURL)
                    : FileNode(name: name, isDirectory: isDir, parent: parent)
                node.size = Int64(truncatingIfNeeded: try getVar())
                node.fileCount = Int(truncatingIfNeeded: try getVar())
                let count = Int(truncatingIfNeeded: try getVar())
                guard count >= 0, count <= buf.count - i else { throw CorruptData() }
                node.children.reserveCapacity(count)
                for _ in 0..<count { node.children.append(try read(parent: node)) }
                return node
            }
            return try read(parent: nil)
        }
    }
}

/// Saved scans live in ~/Library/Application Support/Disk Space Manager/Scans:
/// `index.json` (metadata, newest first) plus one `<id>.dsmscan` per tree.
enum ScanStore {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Disk Space Manager/Scans", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()
    /// Serializes file writes so two saves of the same tree never interleave.
    private static let writeQueue = DispatchQueue(label: "ScanStore.write")

    static var indexURL: URL { directory.appendingPathComponent("index.json") }
    static func fileURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).dsmscan") }

    static func loadIndex() -> [ScanRecord] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([ScanRecord].self, from: data)) ?? []
        return records.filter { FileManager.default.fileExists(atPath: fileURL($0.id).path) }
    }

    static func saveIndex(_ records: [ScanRecord]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(records) else { return }
        writeQueue.async { try? data.write(to: indexURL, options: .atomic) }
    }

    /// Encode and write a tree. Returns the bytes used on disk.
    static func writeTree(_ tree: ScanTree, id: UUID) throws -> Int {
        tree.lock.lock()
        let raw = TreeCodec.encode(tree.root)
        tree.lock.unlock()
        let data = try (Data(raw) as NSData).compressed(using: .lzfse) as Data
        try writeQueue.sync { try data.write(to: fileURL(id), options: .atomic) }
        return data.count
    }

    static func readTree(id: UUID, rootURL: URL) throws -> FileNode {
        let compressed = try Data(contentsOf: fileURL(id))
        let raw = try (compressed as NSData).decompressed(using: .lzfse) as Data
        return try TreeCodec.decode([UInt8](raw), rootURL: rootURL)
    }

    static func delete(_ id: UUID) {
        writeQueue.async { try? FileManager.default.removeItem(at: fileURL(id)) }
    }
}

// MARK: - View model

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    /// Saved scans, newest first.
    @Published var history: [ScanRecord] = []
    /// The scan being shown: a saved record's id, or the live scan's id.
    @Published private(set) var viewedID: UUID?
    @Published private(set) var tree: ScanTree?
    @Published var current: FileNode?
    @Published var isScanning = false
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var scannedCount = 0
    @Published var scanRootURL: URL
    @Published var selection: Set<FileNode.ID> = []

    // Live disk status for the volume holding the scanned folder.
    @Published var freeBytes: Int64 = 0
    @Published var totalBytes: Int64 = 0
    @Published var volumeName: String = "Disk"

    /// The running scan, kept separately so you can browse an older scan
    /// while a new one fills in.
    private(set) var liveID: UUID?
    private(set) var liveTree: ScanTree?
    private(set) var liveStarted: Date?
    private(set) var liveProgress: ScanProgress?
    /// When `scannedCount` last changed — lets the control side spot a stall.
    private(set) var lastProgressAt = Date()
    private var controlServer: ControlServer?
    /// Keeps App Nap from throttling a scan when the app is in the background
    /// (e.g. started remotely by the CLI), and the Mac from idle-sleeping.
    private var scanActivity: NSObjectProtocol?
    private var cancelToken = CancelToken()
    private var refreshTask: Task<Void, Never>?
    private var diskMonitor: Task<Void, Never>?
    private var loadGeneration = 0
    private var didLaunch = false

    /// Oldest scans beyond this are deleted automatically — a disk space tool
    /// shouldn't quietly eat disk space.
    static let maxHistory = 10

    init() {
        scanRootURL = FileManager.default.homeDirectoryForCurrentUser
    }

    var root: FileNode? { tree?.root }
    var viewedRecord: ScanRecord? { history.first { $0.id == viewedID } }
    var isViewingLive: Bool { isScanning && viewedID != nil && viewedID == liveID }
    var historyStorageBytes: Int64 { Int64(history.reduce(0) { $0 + $1.storageBytes }) }

    /// Open the most recent saved scan instantly; scan only if there is none.
    func launch() {
        guard !didLaunch else { return }
        didLaunch = true
        startDiskMonitor()
        startControlServer()
        history = ScanStore.loadIndex()
        if let latest = history.first {
            open(latest.id)
        } else {
            startScan()
        }
    }

    /// Let the command-line tool / MCP server (see Control.swift) drive the app.
    private func startControlServer() {
        let server = ControlServer { [weak self] data in
            MainActor.assumeIsolated {
                let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                let reply = self?.handleControl(request) ?? ["ok": false, "error": "App is shutting down."]
                return (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{}".utf8)
            }
        }
        server.start()
        controlServer = server
    }

    func stopControlServer() { controlServer?.stop() }

    /// Poll the volume's free space continuously so the gauge reflects changes
    /// (downloads, builds, emptying the Trash, …) live.
    func startDiskMonitor() {
        guard diskMonitor == nil else { return }
        refreshDiskSpace()
        diskMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.refreshDiskSpace()
            }
        }
    }

    func refreshDiskSpace() {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey,
            .volumeLocalizedNameKey,
        ]
        guard let v = try? scanRootURL.resourceValues(forKeys: keys) else { return }
        if let free = v.volumeAvailableCapacityForImportantUsage { freeBytes = free }
        if let total = v.volumeTotalCapacity { totalBytes = Int64(total) }
        if let name = v.volumeLocalizedName, !name.isEmpty { volumeName = name }
    }

    /// A stable, sorted snapshot of a node's children, copied under the lock so
    /// the main thread never iterates the array while the scanner mutates it.
    func displayRows(of node: FileNode) -> [FileNode] {
        guard let tree else { return [] }
        tree.lock.lock()
        let copy = node.children
        tree.lock.unlock()
        return copy.sorted { $0.size > $1.size }
    }

    func chooseFolder() {
        guard !isScanning else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = scanRootURL
        panel.prompt = "Scan"
        if panel.runModal() == .OK, let url = panel.url {
            scanRootURL = url
            refreshDiskSpace()
            startScan()
        }
    }

    // MARK: Viewing scans

    /// Show a saved scan (loaded from disk in the background) or the live one.
    func open(_ id: UUID?) {
        guard let id, id != viewedID || tree == nil else { return }
        selection = []
        errorMessage = nil
        loadGeneration += 1

        if id == liveID, let live = liveTree {
            viewedID = id
            isLoading = false
            tree = live
            current = live.root
            scanRootURL = live.root.url
            refreshDiskSpace()
            return
        }

        guard let record = history.first(where: { $0.id == id }) else { return }
        viewedID = id
        tree = nil
        current = nil
        isLoading = true
        scanRootURL = record.rootURL
        refreshDiskSpace()

        let generation = loadGeneration
        let rootURL = record.rootURL
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = try? ScanStore.readTree(id: id, rootURL: rootURL)
            let loadedTree = loaded.map { ScanTree(root: $0) }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.isLoading = false
                if let loadedTree {
                    self.tree = loadedTree
                    self.current = loadedTree.root
                } else {
                    self.errorMessage = "Could not open the saved scan."
                }
            }
        }
    }

    func deleteScan(_ id: UUID) {
        history.removeAll { $0.id == id }
        ScanStore.delete(id)
        ScanStore.saveIndex(history)
        guard viewedID == id else { return }
        if isScanning, let liveID {
            open(liveID)
        } else if let next = history.first {
            open(next.id)
        } else {
            viewedID = nil
            tree = nil
            current = nil
        }
    }

    // MARK: Scanning

    func startScan() {
        guard !isScanning else { return }
        let token = CancelToken()
        cancelToken = token
        let id = UUID()
        let url = scanRootURL
        let started = Date()

        // Create the root node up front and show it immediately, so the list
        // is live from the first frame and fills in as the scan proceeds.
        let rootNode = FileNode(rootURL: url)
        let live = ScanTree(root: rootNode)
        liveTree = live
        liveID = id
        liveStarted = started
        scanActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Scanning disk usage")
        isScanning = true
        scannedCount = 0
        selection = []
        errorMessage = nil
        loadGeneration += 1      // drop any saved scan still loading
        isLoading = false
        viewedID = id
        tree = live
        current = rootNode

        // Refresh the view ~5×/sec while scanning so bars grow and reorder live.
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while self?.isScanning == true {
                self?.objectWillChange.send()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            self?.objectWillChange.send()
        }

        let progress = ScanProgress()
        liveProgress = progress
        lastProgressAt = started
        Task.detached(priority: .userInitiated) { [weak self] in
            Scanner.scanChildren(
                of: rootNode,
                at: url,
                lock: live.lock,
                progress: progress,
                onProgress: { count in
                    Task { @MainActor in
                        self?.scannedCount = count
                        self?.lastProgressAt = Date()
                    }
                },
                isCancelled: { token.isCancelled }
            )

            // Persist the result (a stopped scan is kept too, marked as such).
            var record: ScanRecord?
            if progress.items > 0, let bytes = try? ScanStore.writeTree(live, id: id) {
                let (total, files) = live.totals()
                record = ScanRecord(id: id, rootPath: url.path, date: started,
                                    duration: Date().timeIntervalSince(started),
                                    totalSize: total, fileCount: files,
                                    itemCount: progress.items,
                                    complete: !token.isCancelled,
                                    storageBytes: bytes)
            }
            let items = progress.items
            let saved = record
            await MainActor.run { [weak self] in
                self?.finishScan(record: saved, items: items)
            }
        }
    }

    private func finishScan(record: ScanRecord?, items: Int) {
        scannedCount = items
        if let record {
            history.insert(record, at: 0)
            pruneHistory()
            ScanStore.saveIndex(history)
        }
        liveID = nil
        liveTree = nil   // still referenced by `tree` if it's being viewed
        liveStarted = nil
        liveProgress = nil
        if let scanActivity { ProcessInfo.processInfo.endActivity(scanActivity) }
        scanActivity = nil
        isScanning = false
    }

    private func pruneHistory() {
        while history.count > Self.maxHistory {
            let old = history.removeLast()
            ScanStore.delete(old.id)
        }
    }

    func cancelScan() {
        cancelToken.cancel()
    }

    // MARK: Navigation

    func navigate(into node: FileNode) {
        guard node.isDirectory else { return }
        current = node
        selection = []
    }

    func goUp() {
        if let parent = current?.parent {
            current = parent
            selection = []
        }
    }

    func navigate(to node: FileNode) {
        current = node
        selection = []
    }

    /// Breadcrumb chain from root to current.
    var breadcrumb: [FileNode] {
        var chain: [FileNode] = []
        var n = current
        while let node = n {
            chain.append(node)
            n = node.parent
        }
        return chain.reversed()
    }

    // MARK: Trash

    /// Move the selected nodes (or the given node) to the Trash, then update
    /// the in-memory tree sizes so the UI reflects the change without rescan.
    /// A saved scan is re-saved so the deletion sticks in history too.
    func trash(nodes: [FileNode]) {
        guard let tree else { return }
        let fm = FileManager.default
        var trashed: [FileNode] = []
        for node in nodes {
            do {
                try fm.trashItem(at: node.url, resultingItemURL: nil)
                trashed.append(node)
            } catch {
                NSLog("Failed to trash \(node.url.path): \(error)")
            }
        }
        guard !trashed.isEmpty else { return }

        tree.lock.lock()
        for node in trashed {
            guard let parent = node.parent else { continue }
            parent.children.removeAll { $0 === node }
            // Propagate the freed size/count up the chain.
            var p: FileNode? = parent
            while let cur = p {
                cur.size -= node.size
                cur.fileCount -= node.fileCount
                p = cur.parent
            }
        }
        let newTotal = tree.root.size
        let newFiles = tree.root.fileCount
        tree.lock.unlock()
        selection = []
        refreshDiskSpace()
        objectWillChange.send()

        // The live scan is saved when it finishes; a saved one is updated now.
        if let id = viewedID, id != liveID, let idx = history.firstIndex(where: { $0.id == id }) {
            history[idx].totalSize = newTotal
            history[idx].fileCount = newFiles
            Task.detached(priority: .utility) { [weak self] in
                let bytes = try? ScanStore.writeTree(tree, id: id)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if let bytes, let i = self.history.firstIndex(where: { $0.id == id }) {
                        self.history[i].storageBytes = bytes
                    }
                    ScanStore.saveIndex(self.history)
                }
            }
        }
    }

    // MARK: Labels

    func title(for record: ScanRecord) -> String {
        var parts = [displayName(of: record.rootURL),
                     record.date.formatted(date: .abbreviated, time: .shortened),
                     format(record.totalSize)]
        if !record.complete { parts.append("stopped") }
        return parts.joined(separator: "  ·  ")
    }
}

// MARK: - Views

/// One binary, two faces: with a known command (`status`, `scan`, `mcp`, …)
/// it runs as a command-line tool; otherwise it's the normal app.
@main
enum Entry {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if let first = args.first, controlCommands.contains(first) {
            exit(CLI.run(args))
        }
        DiskSpaceManagerApp.main()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Also runs when the app is started hidden/in the background by the CLI,
    // where no window may appear to trigger `onAppear`.
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.launch()
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.stopControlServer()
    }
}

struct DiskSpaceManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup("Disk Space Manager") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 720, minHeight: 480)
                .onAppear { model.launch() }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appSettings) {
                Button("Full Disk Access Settings…") {
                    NSWorkspace.shared.open(URL(string:
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                }
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ToolbarView()
            Divider()
            DiskStatusView()
            Divider()
            BreadcrumbView()
            Divider()
            if let current = model.current {
                FileListView(node: current)
            } else if model.isLoading {
                Spacer()
                ProgressView("Opening saved scan…")
                Spacer()
            } else {
                Spacer()
                Text(model.errorMessage ?? "No folder scanned")
                    .foregroundColor(.secondary)
                Spacer()
            }
            Divider()
            StatusBarView()
        }
    }
}

/// Live disk gauge — updates ~every 1.5s and immediately after a trash.
struct DiskStatusView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let total = model.totalBytes
        let free = model.freeBytes
        let used = max(0, total - free)
        let frac = total > 0 ? min(1.0, Double(used) / Double(total)) : 0

        HStack(spacing: 10) {
            Image(systemName: "internaldrive.fill")
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(model.volumeName).fontWeight(.semibold)
                    Spacer()
                    Text("\(format(free)) free")
                        .foregroundColor(barColor(frac))
                        .fontWeight(.semibold)
                        .monospacedDigit()
                    Text("of \(format(total))")
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                .font(.callout)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.18))
                        Capsule().fill(barColor(frac))
                            .frame(width: max(3, geo.size.width * frac))
                            .animation(.easeInOut(duration: 0.4), value: frac)
                    }
                }
                .frame(height: 7)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func barColor(_ frac: Double) -> Color {
        switch frac {
        case 0.9...: return .red
        case 0.75...: return .orange
        default: return .accentColor
        }
    }
}

struct ToolbarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Button {
                model.goUp()
            } label: {
                Image(systemName: "arrow.up")
            }
            .disabled(model.current?.parent == nil)
            .help("Go up one level")

            Button {
                model.chooseFolder()
            } label: {
                Label("Choose Folder", systemImage: "folder")
            }
            .disabled(model.isScanning)

            if model.isScanning {
                Button(role: .destructive) {
                    model.cancelScan()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                ProgressView()
                    .scaleEffect(0.6)
                    .frame(width: 18, height: 18)
            } else {
                Button {
                    model.startScan()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r")
                .help("Scan \(model.scanRootURL.path) again")
            }

            HistoryMenu()

            Spacer()

            Button {
                if let url = model.current?.url { NSWorkspace.shared.open(url) }
            } label: {
                Label("Open in Finder", systemImage: "arrow.up.forward.app")
            }
            .disabled(model.current == nil)
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .help("Open the folder you're viewing in Finder (⇧⌘F)")


            let selected = selectedNodes()
            Button(role: .destructive) {
                confirmAndTrash(selected)
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
            .disabled(selected.isEmpty)
            .keyboardShortcut(.delete, modifiers: [.command])
            .help("Move selected items to Trash")
        }
        .padding(8)
    }

    private func selectedNodes() -> [FileNode] {
        guard let current = model.current else { return [] }
        return model.displayRows(of: current).filter { model.selection.contains($0.id) }
    }

    private func confirmAndTrash(_ nodes: [FileNode]) {
        guard !nodes.isEmpty else { return }
        let alert = NSAlert()
        let totalSize = nodes.reduce(Int64(0)) { $0 + $1.size }
        alert.messageText = nodes.count == 1
            ? "Move “\(nodes[0].name)” to Trash?"
            : "Move \(nodes.count) items to Trash?"
        alert.informativeText = "This frees \(format(totalSize)). Items go to the Trash and can be restored from there."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            model.trash(nodes: nodes)
        }
    }
}

struct BreadcrumbView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(model.breadcrumb.enumerated()), id: \.element.id) { idx, node in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Button {
                        model.navigate(to: node)
                    } label: {
                        Text(node.name)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(idx == model.breadcrumb.count - 1 ? .primary : .accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }
}

struct FileListView: View {
    @EnvironmentObject var model: AppModel
    let node: FileNode

    var body: some View {
        let children = model.displayRows(of: node)
        let maxSize = max(children.first?.size ?? 1, 1)

        if children.isEmpty {
            VStack {
                Spacer()
                Text(model.isViewingLive ? "Scanning…" : "Empty folder")
                    .foregroundColor(.secondary)
                Spacer()
            }
        } else {
            // A LazyVStack (not List) so we can refresh many times per second
            // during a live scan without tripping NSTableView's reentrancy
            // guard. Selection is handled manually below.
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(children.enumerated()), id: \.element.id) { idx, child in
                        FileRow(node: child, maxSize: maxSize, onReveal: {
                            NSWorkspace.shared.activateFileViewerSelecting([child.url])
                        }, onTrash: {
                            trashSingle(child)
                        })
                            .padding(.horizontal, 12)
                            .padding(.vertical, 3)
                            .background(rowBackground(idx: idx, selected: model.selection.contains(child.id)))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                // Single click: open folders, select files.
                                // ⌘-click always (de)selects for batch actions.
                                if NSEvent.modifierFlags.contains(.command) {
                                    select(child.id)
                                } else if child.isDirectory {
                                    model.navigate(into: child)
                                } else {
                                    model.selection = [child.id]
                                }
                            }
                            .contextMenu {
                                if child.isDirectory {
                                    Button("Open in Browser") { model.navigate(into: child) }
                                }
                                Button("Reveal in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([child.url])
                                }
                                if child.isDirectory {
                                    Button("Open in Finder") { NSWorkspace.shared.open(child.url) }
                                }
                                Divider()
                                Button("Move to Trash", role: .destructive) {
                                    trashSingle(child)
                                }
                            }
                    }
                }
            }
        }
    }

    private func rowBackground(idx: Int, selected: Bool) -> Color {
        if selected { return Color.accentColor.opacity(0.30) }
        return idx % 2 == 1 ? Color.secondary.opacity(0.06) : Color.clear
    }

    /// Toggle a row's membership in the multi-selection (⌘-click).
    private func select(_ id: FileNode.ID) {
        if model.selection.contains(id) { model.selection.remove(id) }
        else { model.selection.insert(id) }
    }

    private func trashSingle(_ child: FileNode) {
        let alert = NSAlert()
        alert.messageText = "Move “\(child.name)” to Trash?"
        alert.informativeText = "This frees \(format(child.size))."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            model.trash(nodes: [child])
        }
    }
}

struct FileRow: View {
    let node: FileNode
    let maxSize: Int64
    let onReveal: () -> Void
    let onTrash: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: node.isDirectory ? "folder.fill" : iconName(for: node.url))
                .foregroundColor(node.isDirectory ? .accentColor : .secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                Text(node.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.secondary.opacity(0.15))
                            .frame(height: 5)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(barColor)
                            .frame(width: max(2, geo.size.width * fraction), height: 5)
                    }
                }
                .frame(height: 5)
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 3) {
                Text(format(node.size))
                    .monospacedDigit()
                    .font(.system(.body, design: .rounded))
                Text(node.isDirectory ? "\(node.fileCount) items" : "")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .frame(width: 110, alignment: .trailing)

            Button(action: onReveal) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")

            Button(action: onTrash) {
                Image(systemName: "trash")
                    .foregroundColor(.red)
            }
            .buttonStyle(.borderless)
            .help("Move to Trash")

            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundColor(node.isDirectory ? .secondary : .clear)
        }
        .padding(.vertical, 2)
    }

    private var fraction: Double {
        maxSize > 0 ? min(1.0, Double(node.size) / Double(maxSize)) : 0
    }

    private var barColor: Color {
        // Warmer color for the heavier hitters.
        switch fraction {
        case 0.66...: return .red
        case 0.33...: return .orange
        default: return .accentColor
        }
    }

    private func iconName(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "gif", "heic", "tiff", "bmp": return "photo"
        case "mp4", "mov", "avi", "mkv", "m4v": return "film"
        case "mp3", "wav", "aac", "flac", "m4a": return "music.note"
        case "pdf": return "doc.richtext"
        case "zip", "gz", "tar", "dmg", "pkg", "7z", "rar": return "doc.zipper"
        case "app": return "app.badge"
        default: return "doc"
        }
    }
}

struct StatusBarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            if model.isViewingLive {
                Text("Scanning… \(model.scannedCount) items")
            } else if model.isLoading {
                Text("Opening saved scan…")
            } else if let root = model.root {
                Text("Total: \(format(root.size))  •  \(root.fileCount) files")
                if let current = model.current, current !== root {
                    Text("•  This folder: \(format(current.size))")
                        .foregroundColor(.secondary)
                }
                if let record = model.viewedRecord {
                    Text("•  Scanned \(record.date.formatted(.relative(presentation: .named)))\(record.complete ? "" : " (stopped)")")
                        .foregroundColor(.secondary)
                        .help(record.date.formatted(date: .complete, time: .standard))
                }
            } else if let error = model.errorMessage {
                Text(error).foregroundColor(.red)
            } else {
                Text("Ready")
            }
            Spacer()
            if model.isScanning && !model.isViewingLive {
                ProgressView().scaleEffect(0.4).frame(width: 12, height: 12)
                Text("New scan running… \(model.scannedCount) items")
                    .foregroundColor(.secondary)
                Button("Show") { model.open(model.liveID) }
                    .buttonStyle(.link)
            }
            if !model.selection.isEmpty {
                Text("\(model.selection.count) selected")
                    .foregroundColor(.secondary)
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}

/// Pick which scan to browse: any saved one, or the scan in progress.
struct HistoryMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Menu {
            Picker("Scans", selection: Binding(
                get: { model.viewedID },
                set: { model.open($0) }
            )) {
                if model.isScanning, let live = model.liveID {
                    Text("● Scan in progress (\(model.scannedCount) items)")
                        .tag(Optional(live))
                }
                ForEach(model.history) { record in
                    Text(model.title(for: record)).tag(Optional(record.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            if !model.history.isEmpty {
                Divider()
                Menu("Delete Scan") {
                    ForEach(model.history) { record in
                        Button(model.title(for: record)) { model.deleteScan(record.id) }
                    }
                }
                Text("Keeps the last \(AppModel.maxHistory) scans · \(format(model.historyStorageBytes)) used")
            }
        } label: {
            Label("History", systemImage: "clock.arrow.circlepath")
        }
        .fixedSize()
        .disabled(model.history.isEmpty && !model.isScanning)
        .help("Browse earlier scans")
    }
}

// MARK: - Helpers

func format(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func displayName(of url: URL) -> String {
    url.lastPathComponent.isEmpty || url.path == "/" ? url.path : url.lastPathComponent
}
