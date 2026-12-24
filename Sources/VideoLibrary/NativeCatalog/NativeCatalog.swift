import Darwin
import Foundation

struct LibraryRegistration: Codable, Sendable {
    let id: Int64
    var root: String
    let libraryID: String

    enum CodingKeys: String, CodingKey {
        case id, root
        case libraryID = "library_id"
    }
}

struct NativeLibrary {
    let entry: LibraryRegistration
    let source: Int64
    var key: SQLValue { .integer(source) }
    var identity: SQLValue { .text(entry.libraryID) }
    var root: String { entry.root }
    var path: String { root + "/" + NativeCatalog.catalogName }
}

struct CatalogArguments {
    let command: String
    let options: [String: String]
    let values: [String]
    let flags: Set<String>

    init(_ args: [String]) {
        command = args.first ?? ""
        var options: [String: String] = [:]
        var values: [String] = []
        var flags = Set<String>()
        var remaining = ArraySlice(args.dropFirst())
        while let item = remaining.popFirst() {
            if item == "--" { values.append(contentsOf: remaining); break }
            if ["--source", "--page", "--days", "--owner", "--asset", "--revision", "--sort"].contains(item),
               let value = remaining.popFirst() { options[item] = value }
            else if item.hasPrefix("--") { flags.insert(item) }
            else { values.append(item) }
        }
        self.options = options
        self.values = values
        self.flags = flags
    }

    subscript(_ index: Int) -> String { values.indices.contains(index) ? values[index] : "" }
    func id(_ index: Int) throws -> Int64 {
        guard let id = Int64(self[index]), id != 0 else { throw CatalogError(text: "缺少素材库或影片编号") }
        return id
    }
    func option(_ name: String) -> Int64? { options[name].flatMap(Int64.init) }
}

final class NativeCatalog: @unchecked Sendable {
    static let catalogName = "VideoLocator.catalog.sqlite3"
    static let backupName = "VideoLocator.sqlite3"
    static let nativeCommands: Set<String> = [
        "init", "storage", "scan", "pause-scan", "pending-scans", "reconnect-mounted-libraries", "discover-mounted-libraries", "clean-sidecar-rows", "remove-source",
        "set-storage", "clear-index", "clear-previews", "browse", "mark-search",
        "tag-search-list", "tag-list", "tag-add", "tag-delete", "tag-rename", "tag-copy",
        "tag-import", "tag-legacy-list", "tag-legacy-copy", "mark-list", "mark-commit", "mark-delete",
        "record-video-trash", "move-video", "revalidate-video", "set-favorite",
        "auto-tag-history", "auto-tag-confirm", "auto-tag-undo"
    ]

    private struct Registry: Codable {
        let version: Int
        let libraries: [LibraryRegistration]
        let hiddenLibraries: Set<UUID>?
    }

    let control: String
    let diskReads = DiskReadPriority.shared
    let observationVolume: @Sendable (String) -> CatalogVolumeObservation?
    let volumeDirectory: String
    let mountedPaths: @Sendable () -> [String]
    private let isolated: Bool
    private let lock = NSLock()
    private var summaries: [Int64: [String: Any]] = [:]
    private var verifiedRootBackups: [Int64: RootBackupStamp] = [:]
    private var mountedDirectoryListings: [String: [String: MountedDirectoryListing]] = [:]
    private var requestedScanPause: String?
    private var autoTagVolumeBridges: [String: AutoTagVolumeBridge] = [:]

    init(testControl: String?,
         observationVolume: @escaping @Sendable (String) -> CatalogVolumeObservation? = {
             CatalogVolumeObservation.removable($0)
         }, volumeDirectory: String = "/Volumes", mountedPaths: @escaping @Sendable () -> [String] = {
             FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [])?.map(\.path) ?? []
         }) {
        isolated = testControl != nil
        self.observationVolume = observationVolume
        self.volumeDirectory = volumeDirectory
        self.mountedPaths = mountedPaths
        control = testControl ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Local Video Search").path
    }

    func execute(_ arguments: [String], input: Data?, progress: (@Sendable (String) -> Void)?,
                 cancelled: @escaping () throws -> Void) throws -> Data {
        try cancelled()
        let args = CatalogArguments(arguments)
        try prepareControl()
        if args.command == "discover-mounted-libraries" {
            let ids = try discoverMountedLibraries(check: cancelled)
            return try JSONSerialization.data(withJSONObject: ["discovered": ids])
        }
        let exclusive = ["init", "remove-source", "clear-index", "clear-previews"].contains(args.command)
        let result = try withLock("storage.lock", shared: !exclusive) {
            // A request cancelled while waiting for the registry lock must not
            // start browsing after the lock is released; it would compete with
            // the live request for the same library databases.
            try Task.checkCancellation()
            return try route(args, input: input, progress: progress, cancelled: cancelled)
        }
        return try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])
    }

    private func route(_ args: CatalogArguments, input: Data?, progress: (@Sendable (String) -> Void)?,
                       cancelled: @escaping () throws -> Void) throws -> [String: Any] {
        switch args.command {
        case "init":
            try adoptLegacyRegistrations()
            for entry in try entries() where Self.canonicalDirectory(entry.root) == entry.root {
                if !Self.exists(entry.root + "/" + Self.catalogName),
                   (try? portableIdentity(entry.root)) == entry.libraryID {
                    _ = try createLibrary(root: entry.root)
                    try setMarker(pendingMarker(entry.id))
                }
            }
            _ = try reconnectMountedLibraries(check: cancelled)
            if !args.flags.contains("--defer-sidecar-cleanup") {
                _ = try cleanSidecarsInRegisteredLibraries(check: cancelled)
            }
            return storage()
        case "clean-sidecar-rows":
            return ["removed": try cleanSidecarsInRegisteredLibraries(check: cancelled)]
        case "storage": return storage()
        case "set-storage": throw CatalogError(text: "索引固定保存在各素材库文件夹中")
        case "clear-previews":
            let folder = control + "/PreviewCache"
            var count = 0
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
                where file.range(of: #"^preview-[0-9a-f]{64}\.(jpg|png|webp|heic)$"#, options: .regularExpression) != nil {
                try CatalogDatabase.checkFile(folder + "/" + file)
                try FileManager.default.removeItem(atPath: folder + "/" + file)
                count += 1
            }
            return ["clearedPreviews": count]
        case "clear-index":
            let list = try entries()
            let count = list.reduce(Int64.zero) { total, entry in
                guard let library = try? openLibrary(entry), let stat = try? sourceSummary(library) else { return total }
                return total + (stat["count"] as? Int64 ?? 0)
            }
            try writeEntries([], hiding: list)
            for entry in list { try? clearMarker(pendingMarker(entry.id)) }
            resetSummaries()
            return ["clearedAssets": count]
        case "scan": return try withLock("scan.lock", noWait: true) {
            lock.withLock { requestedScanPause = nil }
            defer { lock.withLock { requestedScanPause = nil } }
            return try scan(args[0], resumeOnly: args.flags.contains("--resume-pending"), progress: progress, cancelled: cancelled)
        }
        case "pause-scan": return try pause(args[0])
        case "reconnect-mounted-libraries":
            return ["reconnected": try reconnectMountedLibraries(check: cancelled)]
        case "pending-scans":
            var folders: [String] = []
            var paused: [String] = []
            for entry in try entries() {
                try cancelled()
                let isPaused = Self.exists(pauseMarker(entry.root))
                guard isPaused || hasPendingScan(entry), (try? openLibrary(entry)) != nil else { continue }
                if isPaused { paused.append(entry.root) }
                else if Self.indexWarningForReadOnlyVolume(at: entry.root) == nil { folders.append(entry.root) }
            }
            return ["folders": folders, "pausedFolders": paused]
        case "browse", "mark-search": return try browse(args, progress: progress, check: cancelled)
        case "tag-legacy-list": return ["tags": []]
        case "tag-legacy-copy": return ["saved": true, "copied": 0, "skipped": 0]
        case "tag-search-list":
            guard let library = try library(args.option("--source"), required: false) else { return ["tags": []] }
            return ["tags": try tags(CatalogDatabase(library.path, readOnly: true), library)]
        case "tag-copy": return try copyTags(args)
        case "move-video": return try moveVideo(args, progress: progress, cancelled: cancelled)
        default:
            let reference = try args.id(0)
            guard let library = try library(reference) else { throw Self.unavailable }
            if args.command == "remove-source" {
                guard library.root == args[1] else { throw Self.unavailable }
                if Self.indexWarningForReadOnlyVolume(at: library.root) == nil { try syncRoot(library) }
                let db = try CatalogDatabase(library.path, readOnly: true)
                let count = try db.rows("SELECT count(*) AS count FROM locations WHERE source_id=?", [library.key])
                    .first?.integer("count") ?? 0
                try writeEntries(entries().filter { $0.id != reference }, hiding: [library.entry])
                try? clearMarker(pendingMarker(reference))
                forgetSummary(reference)
                return ["removedLocations": count]
            }
            if args.command == "record-video-trash" { return try recordTrash(args, library) }
            if args.command == "revalidate-video" { return try revalidateVideo(args, library, cancelled: cancelled) }
            if args.command.hasPrefix("auto-tag-") {
                return try routeAutoTags(args, library, input: input, progress: progress, cancelled: cancelled)
            }
            return try routeMarks(args, library, input: input)
        }
    }

    static var unavailable: CatalogError { CatalogError(text: "素材库不可用，请连接原磁盘并重试。") }
    static var ambiguousLocation: CatalogError { CatalogError(text: "发现身份相同的素材库，无法安全判断是移动还是复制。") }
    static func exists(_ path: String) -> Bool { var info = stat(); return lstat(path, &info) == 0 }

    static func catalogFilesAreAbsent(at root: String) -> Bool {
        [catalogName, backupName].allSatisfy { name in
            var info = stat()
            return lstat(root + "/" + name, &info) != 0 && errno == ENOENT
        }
    }

    static func canonicalDirectory(_ path: String) -> String? {
        guard let buffer = realpath(path, nil) else { return nil }
        defer { free(buffer) }
        let resolved = String(cString: buffer)
        var info = stat()
        guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return resolved
    }

    static func normalize(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    static func publishFile(_ path: String, to destination: String) throws {
        if renamex_np(path, destination, UInt32(RENAME_EXCL)) == 0 { return }
        let reason = errno
        guard [ENOTSUP, ENOSYS].contains(reason) else { throw POSIXError(.init(rawValue: reason) ?? .EIO) }
        let fd = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var reserved = stat(), current = stat()
        guard fstat(fd, &reserved) == 0, lstat(destination, &current) == 0,
              reserved.st_dev == current.st_dev, reserved.st_ino == current.st_ino, current.st_size == 0 else {
            throw POSIXError(.EEXIST)
        }
        if rename(path, destination) != 0 {
            let reason = errno
            if lstat(destination, &current) == 0, reserved.st_dev == current.st_dev,
               reserved.st_ino == current.st_ino, current.st_size == 0 { unlink(destination) }
            throw POSIXError(.init(rawValue: reason) ?? .EIO)
        }
    }

    func prepareControl() throws {
        if isolated {
            let parent = (control as NSString).deletingLastPathComponent
            guard control.hasPrefix("/private/tmp/"), Self.canonicalDirectory(parent) == parent else {
                throw CatalogError(text: "隔离测试目录必须位于 /private/tmp。")
            }
        }
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard let canonical = Self.canonicalDirectory(control), canonical == control else { throw Self.unavailable }
        var info = stat()
        guard lstat(control, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw CatalogError(text: "本机素材库登记目录的权限不正确。")
        }
    }

    func withLock<T>(_ name: String, shared: Bool = false, noWait: Bool = false, _ perform: () throws -> T) throws -> T {
        let fd = open(control + "/" + name, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw CatalogError(text: "素材库锁文件权限或类型不正确。")
        }
        while flock(fd, (shared ? LOCK_SH : LOCK_EX) | (noWait ? LOCK_NB : 0)) != 0 {
            if noWait && errno == EWOULDBLOCK { throw CatalogError(text: "已有扫描任务正在进行。") }
            if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        return try perform()
    }

    func writer<T>(_ perform: () throws -> T) throws -> T {
        try withLock("catalog-write.lock", perform)
    }

    private func storage() -> [String: Any] {
        ["database": "各素材库文件夹 / " + Self.catalogName, "previewCache": control + "/PreviewCache", "schemaVersion": 1]
    }

    private func readRegistry() throws -> Registry {
        let path = control + "/libraries.json"
        guard Self.exists(path) else { return Registry(version: 1, libraries: [], hiddenLibraries: nil) }
        try CatalogDatabase.checkFile(path)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let registry = try JSONDecoder().decode(Registry.self, from: data)
        guard registry.version == 1, Set(registry.libraries.map(\.id)).count == registry.libraries.count,
              Set(registry.libraries.map(\.root)).count == registry.libraries.count,
              registry.libraries.allSatisfy({ $0.id > 0 && $0.root.hasPrefix("/") && UUID(uuidString: $0.libraryID) != nil })
        else { throw CatalogError(text: "素材库登记文件已损坏。") }
        return registry
    }

    func entries() throws -> [LibraryRegistration] { try readRegistry().libraries }

    func directoryListings(for volume: String) -> [String: MountedDirectoryListing] {
        lock.withLock { mountedDirectoryListings[volume] ?? [:] }
    }

    func rememberDirectoryListings(_ listings: [String: MountedDirectoryListing], for volume: String) {
        lock.withLock {
            if mountedDirectoryListings.count >= 4 && mountedDirectoryListings[volume] == nil {
                mountedDirectoryListings.removeAll()
            }
            mountedDirectoryListings[volume] = listings
        }
    }

    func hiddenLibraries() throws -> Set<UUID> { try readRegistry().hiddenLibraries ?? [] }

    func writeEntries(_ entries: [LibraryRegistration], hiding: [LibraryRegistration] = []) throws {
        var hidden = try hiddenLibraries()
        hidden.formUnion(hiding.compactMap { UUID(uuidString: $0.libraryID) })
        hidden.subtract(entries.compactMap { UUID(uuidString: $0.libraryID) })
        let data = try JSONEncoder().encode(Registry(version: 1, libraries: entries,
                                                     hiddenLibraries: hidden.isEmpty ? nil : hidden))
        let path = control + "/libraries.json"
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        guard chmod(path, 0o600) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let fd = open(control, O_RDONLY | O_DIRECTORY)
        if fd >= 0 { _ = fsync(fd); close(fd) }
    }

    func register(root: String, identity: String) throws -> LibraryRegistration {
        var list = try entries()
        if let existing = list.first(where: { $0.root == root }) {
            guard existing.libraryID == identity else { throw Self.unavailable }
            return existing
        }
        let same = list.indices.filter { list[$0].libraryID == identity }
        if let index = same.first {
            guard same.count == 1, Self.catalogFilesAreAbsent(at: list[index].root) else {
                throw Self.ambiguousLocation
            }
            list[index].root = root
            try writeEntries(list)
            forgetSummary(list[index].id)
            return list[index]
        }
        let entry = newRegistration(root: root, identity: identity, excluding: Set(list.map(\.id)))
        try writeEntries(list + [entry])
        return entry
    }

    func newRegistration(root: String, identity: String, excluding ids: Set<Int64>) -> LibraryRegistration {
        var id = Int64.random(in: 1..<(1 << 62))
        while ids.contains(id) { id = Int64.random(in: 1..<(1 << 62)) }
        return LibraryRegistration(id: id, root: root, libraryID: identity)
    }

    func portableIdentity(_ root: String) throws -> String {
        let db = try CatalogDatabase(root + "/" + Self.backupName, readOnly: true)
        // One read snapshot keeps the VFS from reacquiring the device lock
        // and checking for a journal between validation queries.
        return try db.transaction(write: false) {
            guard try db.rows("PRAGMA application_id").first?.integer("application_id") == 0x564C4F43,
                  try db.rows("PRAGMA user_version").first?.integer("user_version") == 1 else {
                throw CatalogError(text: "同名文件不是 Video Locator 备份索引。")
            }
            let identities = try db.rows("SELECT library_id FROM library_identity")
            guard identities.count == 1, let id = identities.first?.string("library_id"), UUID(uuidString: id) != nil else {
                throw CatalogError(text: "素材库备份缺少有效身份。")
            }
            return id
        }
    }

    func openLibrary(_ entry: LibraryRegistration, relocate: Bool = false) throws -> NativeLibrary {
        try openLibraryDatabase(entry, relocate: relocate).0
    }

    private func cleanSidecarsInRegisteredLibraries(check: () throws -> Void) throws -> Int {
        var removed = 0
        for entry in try entries() {
            try check()
            guard let (library, db) = try? openLibraryDatabase(entry),
                  let count = try? cleanSidecars(in: library, checking: db), count > 0 else { continue }
            forgetSummary(entry.id)
            removed += count
        }
        return removed
    }

    func openLibraryDatabase(_ entry: LibraryRegistration, relocate: Bool = false) throws -> (NativeLibrary, CatalogDatabase) {
        guard Self.canonicalDirectory(entry.root) == entry.root, try portableIdentity(entry.root) == entry.libraryID else {
            throw Self.unavailable
        }
        return try checkedCatalog(entry, relocate: relocate)
    }

    func inspectPortableLibrary(at root: String, excluding known: Set<UUID>, reattaching moved: Set<UUID>) throws -> LibraryRegistration? {
        guard Self.canonicalDirectory(root) == root else { throw Self.unavailable }
        let identity = try portableIdentity(root)
        guard let uuid = UUID(uuidString: identity), !known.contains(uuid) || moved.contains(uuid) else { return nil }
        let entry = LibraryRegistration(id: 0, root: root, libraryID: identity)
        return try checkedCatalog(entry, relocate: false, inspectMovedRoot: moved.contains(uuid)).0.entry
    }

    // The caller has verified the directory and the portable backup identity.
    func checkedCatalog(_ entry: LibraryRegistration, relocate: Bool, inspectMovedRoot: Bool = false) throws
        -> (NativeLibrary, CatalogDatabase) {
        let db = try CatalogDatabase(entry.root + "/" + Self.catalogName, readOnly: !relocate)
        let rows = try db.transaction(write: false) {
            guard try db.rows("PRAGMA user_version").first?.integer("user_version") == 1,
                  try db.rows("SELECT library_id FROM catalog_identity").map({ $0.string("library_id") }) == [entry.libraryID]
            else { throw Self.unavailable }
            return try db.rows("SELECT s.id,s.root,l.library_id FROM sources s JOIN library_sources l ON l.source_id=s.id")
        }
        guard rows.count == 1, let row = rows.first, row.string("library_id") == entry.libraryID else {
            throw Self.unavailable
        }
        let recordedRoot = row.string("root")
        if recordedRoot != entry.root {
            // Windows can record its drive path when it opens the same portable
            // catalog. The checked local registration and both identities still
            // identify this library; resolve relative media paths from entry.root.
            let windowsRoot = recordedRoot.range(of: #"^(?:[A-Za-z]:[/\\]|\\\\[^\\]+\\[^\\]+)"#,
                                                  options: .regularExpression) != nil
            let sameRelativePath = volumeLocation(recordedRoot).flatMap { old in
                volumeLocation(entry.root).map { $0.suffix.utf8.elementsEqual(old.suffix.utf8) }
            } ?? false
            if !windowsRoot && !sameRelativePath {
                guard relocate || inspectMovedRoot else { throw Self.unavailable }
                guard Self.catalogFilesAreAbsent(at: recordedRoot) else { throw Self.ambiguousLocation }
                if relocate {
                    try db.run("UPDATE sources SET root=? WHERE id=?", [.text(entry.root), .integer(row.integer("id"))])
                }
            }
        }
        return (NativeLibrary(entry: entry, source: row.integer("id")), db)
    }

    func library(_ id: Int64?, required: Bool = true) throws -> NativeLibrary? {
        if let id, let entry = try entries().first(where: { $0.id == id }) {
            if let library = try? openLibrary(entry) { return library }
        } else if id == nil {
            for entry in try entries() {
                if let library = try? openLibrary(entry) { return library }
            }
        }
        if required { throw Self.unavailable }
        return nil
    }

    func pendingMarker(_ id: Int64) -> String { control + "/scan-\(id).pending" }
    func scanMarker(_ root: String) -> String { root + "/.VideoLocator.needs-scan" }
    func pauseMarker(_ root: String) -> String { root + "/.VideoLocator.scan-paused" }
    func enumerationMarker(_ root: String) -> String { root + "/.VideoLocator.enumerating" }
    func hasPendingScan(_ entry: LibraryRegistration) -> Bool {
        Self.exists(pendingMarker(entry.id)) || Self.exists(scanMarker(entry.root))
    }

    private func checkMarker(_ path: String) throws {
        let name = (path as NSString).lastPathComponent
        if [".VideoLocator.needs-scan", ".VideoLocator.scan-paused", ".VideoLocator.enumerating"].contains(name) {
            // Some NTFS mounts report multiple links even for an empty state
            // marker. We only inspect or unlink this directory entry.
            var info = stat()
            guard lstat(path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 else {
                throw CatalogError(text: "扫描状态标记必须是空的普通文件。\n\(path)")
            }
        } else {
            try CatalogDatabase.checkFile(path)
        }
    }

    func setMarker(_ path: String) throws {
        let fd = open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        if fd >= 0 { close(fd) }
        else if errno == EEXIST { try checkMarker(path) }
        else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func clearMarker(_ path: String) throws {
        guard Self.exists(path) else { return }
        do { try checkMarker(path) }
        catch let error as POSIXError where error.code == .ENOENT { return }
        if unlink(path) != 0 && errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func pause(_ path: String) throws -> [String: Any] {
        guard let root = Self.canonicalDirectory(path),
              let entry = try entries().first(where: { $0.root == root }) else { throw Self.unavailable }
        return try writer {
            guard Self.exists(pendingMarker(entry.id)) else { return ["paused": false] }
            try setMarker(scanMarker(root))
            try setMarker(pauseMarker(root))
            lock.withLock { requestedScanPause = root }
            return ["paused": true]
        }
    }

    func scanPauseRequested(for root: String) -> Bool {
        lock.withLock { requestedScanPause == root }
    }

    func cachedSummary(_ id: Int64) -> [String: Any]? { lock.withLock { summaries[id] } }
    func saveSummary(_ id: Int64, _ summary: [String: Any]) { lock.withLock { summaries[id] = summary } }
    func forgetSummary(_ id: Int64) {
        lock.withLock {
            summaries[id] = nil
            verifiedRootBackups[id] = nil
        }
    }
    func resetSummaries() {
        lock.withLock {
            summaries.removeAll()
            verifiedRootBackups.removeAll()
        }
    }
    func verifiedRootBackup(_ id: Int64) -> RootBackupStamp? { lock.withLock { verifiedRootBackups[id] } }
    func saveVerifiedRootBackup(_ id: Int64, _ stamp: RootBackupStamp?) { lock.withLock { verifiedRootBackups[id] = stamp } }

    func autoTagVolumeBridge(for library: NativeLibrary) -> AutoTagVolumeBridge? {
        lock.withLock { autoTagVolumeBridges[library.entry.libraryID] }
    }

    func saveAutoTagVolumeBridge(_ bridge: AutoTagVolumeBridge, for library: NativeLibrary) {
        lock.withLock { autoTagVolumeBridges[library.entry.libraryID] = bridge }
    }

    var hasVisualSelection: Bool { Self.exists(control + "/Components/active.json") }

    private func adoptLegacyRegistrations() throws {
        guard !Self.exists(control + "/libraries.json") else { return }
        let settings = control + "/storage.json"
        let defaultParent = (control as NSString).deletingLastPathComponent
        let parent = (try? Data(contentsOf: URL(fileURLWithPath: settings))).flatMap { data in
            (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["parent"]
        }.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? defaultParent
        let legacy = parent + "/Local Video Search/视频索引.sqlite3"
        guard Self.exists(legacy) else { return }
        let db = try CatalogDatabase(legacy, readOnly: true)
        let hasIdentityTable = !(try db.rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='library_sources'")).isEmpty
        let rows = try db.rows(hasIdentityTable ? """
            SELECT s.id,s.root,l.library_id FROM sources s LEFT JOIN library_sources l ON l.source_id=s.id
            """ : "SELECT id,root FROM sources")
        var registrations: [LibraryRegistration] = []
        for row in rows {
            let root = row.string("root")
            if !row.string("library_id").isEmpty {
                registrations.append(LibraryRegistration(id: row.integer("id"), root: root, libraryID: row.string("library_id")))
            } else if Self.canonicalDirectory(root) == root, let identity = try? portableIdentity(root) {
                registrations.append(LibraryRegistration(id: row.integer("id"), root: root, libraryID: identity))
            }
        }
        // Preserve the old database for recovery of pre-portable records.
        try writeEntries(registrations)
    }
}
