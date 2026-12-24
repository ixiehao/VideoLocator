import CryptoKit
import Darwin
import Foundation

struct VideoFileStamp: Equatable {
    let device: Int64
    let inode: Int64
    let modified: Int64
    let changed: Int64
    let size: Int64

    init(_ file: stat) {
        device = Int64(file.st_dev)
        inode = Int64(bitPattern: file.st_ino)
        modified = Int64(file.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(file.st_mtimespec.tv_nsec)
        changed = Int64(file.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(file.st_ctimespec.tv_nsec)
        size = file.st_size
    }

    init(_ row: SQLRow) {
        device = row.integer("device")
        inode = row.integer("inode")
        modified = row.integer("modified_ns")
        changed = row.integer("changed_ns")
        size = row.integer("size_bytes")
    }

    static func read(_ path: String, rejectPathSymlinks: Bool = false) throws -> Self {
        var info = stat()
        let status = rejectPathSymlinks ? fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) : lstat(path, &info)
        guard status == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw CatalogError(text: "需要非空普通视频文件。")
        }
        return Self(info)
    }

    func sameFileOnAnotherMount(_ other: Self) -> Bool {
        inode == other.inode && size == other.size && modified == other.modified && changed == other.changed
    }

    var values: [SQLValue] { [device, inode, modified, changed].map(SQLValue.integer) }
    var revision: String { "\(device):\(UInt64(bitPattern: inode)):\(size):\(modified):\(changed)" }
}

extension NativeCatalog {
    private struct PauseScan: Error {}
    private struct ScanItem {
        let relative: String
        let stamp: VideoFileStamp
        var pathKey: Data { Data(relative.utf8) }
    }

    private final class ScanFileDirectory {
        private var directory: String?
        private var fd: Int32 = -1

        deinit { if fd >= 0 { close(fd) } }

        func file(in root: String, relative: String) throws -> (name: String, parent: Int32) {
            let path = root + "/" + relative
            let parent = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            guard !name.isEmpty, name != ".", name != "..", !name.contains("\0"), path.utf8.elementsEqual((parent + "/" + name).utf8) else {
                throw CatalogError(text: "视频相对路径无效。")
            }
            if directory?.utf8.elementsEqual(parent.utf8) != true {
                _ = try NativeCatalog.safePath(root, relative)
                let next = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard next >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                if fd >= 0 { close(fd) }
                fd = next
                directory = parent
            }
            // Hold the verified directory open instead of relying on a cached
            // pathname, which may be replaced while scanning an external disk.
            return (name, fd)
        }
    }

    // The database is the worklist. Only counts and completion cross threads.
    private final class ScanDiscovery: @unchecked Sendable {
        typealias Completion = (failures: Int, backups: Set<Data>)
        private let changed = NSCondition()
        private var count = 0
        private var completion: Result<Completion, Error>?
        private var stopped = false

        func check() throws {
            changed.lock()
            defer { changed.unlock() }
            if stopped { throw CancellationError() }
        }

        func publish(_ count: Int) {
            changed.lock()
            self.count = count
            changed.signal()
            changed.unlock()
        }

        func finish(_ result: Result<Completion, Error>) {
            changed.lock()
            completion = result
            changed.signal()
            changed.unlock()
        }

        func snapshot() -> (count: Int, completion: Result<Completion, Error>?) {
            changed.lock()
            defer { changed.unlock() }
            return (count, completion)
        }

        func wait(after count: Int) {
            changed.lock()
            if self.count == count && completion == nil && !stopped {
                _ = changed.wait(until: Date().addingTimeInterval(0.1))
            }
            changed.unlock()
        }

        func cancel() {
            changed.lock()
            stopped = true
            changed.signal()
            changed.unlock()
        }
    }

    static let extensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "mpg", "mpeg"]

    static func isAppleDouble(_ path: String) -> Bool {
        guard (path as NSString).lastPathComponent.hasPrefix("._") else { return false }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 8)
        guard read(fd, &bytes, 8) == 8 else { return false }
        return bytes == [0, 5, 22, 7, 0, 1, 0, 0] || bytes == [0, 5, 22, 7, 0, 2, 0, 0]
    }

    static func safePath(_ root: String, _ relative: String, allowMissingDirectory: Bool = false) throws -> String {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") })
        else { throw CatalogError(text: "视频相对路径无效。") }
        let path = root + "/" + relative
        let parent = (path as NSString).deletingLastPathComponent
        guard canonicalDirectory(parent) == parent else {
            if allowMissingDirectory {
                var info = stat()
                if lstat(parent, &info) != 0 && [ENOENT, ENOTDIR].contains(errno) { throw POSIXError(.ENOENT) }
            }
            throw CatalogError(text: "视频目录已移动或磁盘不可用。")
        }
        return path
    }

    func cleanSidecars(in library: NativeLibrary, checking reader: CatalogDatabase) throws -> Int {
        let sidecars = try reader.rows("""
            SELECT relative_path FROM locations WHERE source_id=? AND last_state='present'
              AND (relative_path GLOB '._*' OR relative_path GLOB '*/._*')
            """, [library.key])
        let names = sidecars.map { $0.string("relative_path") }.filter {
            guard ($0 as NSString).lastPathComponent.hasPrefix("._") else { return false }
            guard let path = try? Self.safePath(library.root, $0) else { return false }
            return Self.isAppleDouble(path)
        }
        guard !names.isEmpty else { return 0 }
        return try writer {
            guard (try? openLibrary(library.entry))?.source == library.source else { return 0 }
            let db = try CatalogDatabase(library.path)
            let confirmed = names.filter {
                guard let path = try? Self.safePath(library.root, $0) else { return false }
                return Self.isAppleDouble(path)
            }
            guard !confirmed.isEmpty else { return 0 }
            try db.transaction {
                for name in confirmed {
                    try db.run("UPDATE locations SET last_state='missing' WHERE source_id=? AND relative_path=? AND last_state='present'",
                               [library.key, .text(name)])
                }
            }
            return confirmed.count
        }
    }

    func createLibrary(root: String) throws -> String {
        let sidePath = root + "/" + Self.backupName
        let identity: String
        if Self.exists(sidePath) { identity = try portableIdentity(root) }
        else {
            identity = UUID().uuidString.lowercased()
            let db = try CatalogDatabase(":memory:")
            try db.transaction {
                try db.script(CatalogSchema.portable)
                try db.run("INSERT INTO library_identity VALUES (?)", [.text(identity)])
            }
            try db.publish(to: sidePath)
        }
        let db = try CatalogDatabase(":memory:", reuseStatements: true)
        try db.transaction {
            try db.script(CatalogSchema.main)
            try db.run("INSERT INTO sources(id,root) VALUES(1,?)", [.text(root)])
            try db.run("INSERT INTO library_sources VALUES(1,?,1)", [.text(identity)])
            try db.run("INSERT INTO catalog_identity VALUES(?)", [.text(identity)])
            try db.run("INSERT INTO library_migration VALUES (1)")
        }
        try db.publish(to: root + "/" + Self.catalogName)
        return identity
    }

    private func putPending(_ db: CatalogDatabase, source: Int64, relative: String, stamp: VideoFileStamp) throws {
        try db.run("""
            INSERT INTO pending_locations(source_id,relative_path,search_path,size_bytes,device,inode,modified_ns,changed_ns)
            VALUES (?,?,?,?,?,?,?,?) ON CONFLICT(source_id,relative_path) DO UPDATE SET search_path=excluded.search_path,
            size_bytes=excluded.size_bytes,device=excluded.device,inode=excluded.inode,modified_ns=excluded.modified_ns,
            changed_ns=excluded.changed_ns
            """, [.integer(source), .text(relative), .text(Self.normalize(relative)), .integer(stamp.size)] + stamp.values)
    }

    @discardableResult
    func indexLocation(_ db: CatalogDatabase, library: NativeLibrary, relative: String,
                       stamp: VideoFileStamp, digest: String) throws -> Int64 {
        try db.run("INSERT OR IGNORE INTO assets(sha256,size_bytes) VALUES(?,?)", [.text(digest), .integer(stamp.size)])
        guard let row = try db.rows("SELECT id,size_bytes FROM assets WHERE sha256=?", [.text(digest)]).first,
              row.integer("size_bytes") == stamp.size else { throw CatalogError(text: "视频指纹或大小不一致。") }
        let asset = row.integer("id")
        try db.run("""
            INSERT INTO locations VALUES (?,?,?,?,?,?,?,?,'present') ON CONFLICT(source_id,relative_path) DO UPDATE SET
            search_path=excluded.search_path,asset_id=excluded.asset_id,device=excluded.device,inode=excluded.inode,
            modified_ns=excluded.modified_ns,changed_ns=excluded.changed_ns,last_state='present'
            """, [library.key, .text(relative), .text(Self.normalize(relative)), .integer(asset)] + stamp.values)
        try db.run("DELETE FROM pending_locations WHERE source_id=? AND relative_path=?", [library.key, .text(relative)])
        return asset
    }

    static func fingerprint(_ path: String, stamp: VideoFileStamp, check: () throws -> Void,
                            priority: DiskReadPriority? = nil, writing output: FileHandle? = nil,
                            adaptiveReads: Bool = false, yieldToDiscovery: Bool = false,
                            directoryFD: Int32 = AT_FDCWD, validatePathAfterReading: Bool = true,
                            onRead: ((Int64) -> Void)? = nil) throws -> String {
        let fd = openat(directoryFD, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, VideoFileStamp(info) == stamp else {
            throw CatalogError(text: "读取前视频已变更。")
        }
        var hasher = SHA256()
        let adaptive = adaptiveReads && priority != nil
        let externalReadSize = 1024 * 1024
        let maximumReadSize = (priority == nil || adaptive ? 4 : 1) * externalReadSize
        var readSize = priority == nil ? maximumReadSize : externalReadSize
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: maximumReadSize, alignment: 64)
        defer { buffer.deallocate() }
        var remaining = stamp.size
        while remaining > 0 {
            if let priority { try priority.wait(on: info.st_dev, yieldToDiscovery: yieldToDiscovery, checking: check) }
            else { try check() }
            let started = adaptive ? DispatchTime.now().uptimeNanoseconds : 0
            let count = read(fd, buffer, Int(min(remaining, Int64(readSize))))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard count > 0 else { throw CatalogError(text: "读取时视频已变更。") }
            if adaptive && count == readSize {
                let elapsed = DispatchTime.now().uptimeNanoseconds - started
                // Grow sequential requests when the volume responds quickly.
                // Keep short boundaries for cancellation and foreground I/O.
                if elapsed < 22_000_000 { readSize = min(maximumReadSize, readSize * 2) }
                if elapsed > 65_000_000 { readSize = max(externalReadSize, readSize / 2) }
            }
            let bytes = UnsafeRawBufferPointer(start: buffer, count: count)
            hasher.update(bufferPointer: bytes)
            if let output { try output.write(contentsOf: Data(bytes)) }
            remaining -= Int64(count)
            onRead?(stamp.size - remaining)
        }
        try check()
        guard fstat(fd, &info) == 0, VideoFileStamp(info) == stamp else {
            throw CatalogError(text: "读取时视频已变更。")
        }
        if validatePathAfterReading, try VideoFileStamp.read(path) != stamp {
            throw CatalogError(text: "读取时视频已变更。")
        }
        let hex = Array("0123456789abcdef".utf8)
        var digest: [UInt8] = []
        digest.reserveCapacity(64)
        for byte in hasher.finalize() {
            digest.append(hex[Int(byte >> 4)])
            digest.append(hex[Int(byte & 0xf)])
        }
        return String(decoding: digest, as: UTF8.self)
    }

    // Remounts can change st_dev even for the same unchanged on-disk file.
    // Trust that shortcut only when the catalog was bound to this volume UUID.
    static func volumeUUID(_ root: String) -> String? {
        try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    private func storedVolumeBinding(_ db: CatalogDatabase) throws -> String? {
        guard !(try db.rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='native_volume_binding'")).isEmpty else {
            return nil
        }
        return try db.rows("SELECT uuid FROM native_volume_binding").first?.string("uuid")
    }

    func knownVolume(_ db: CatalogDatabase, _ root: String, observation: CatalogVolumeObservation?) throws -> Bool {
        guard let stored = try storedVolumeBinding(db) else { return false }
        if let observation, observation.hasPhysicalIdentity {
            return stored == observation.key || stored == observation.legacyBinding
        }
        return stored == Self.volumeUUID(root)
    }

    private func rememberVolume(_ db: CatalogDatabase, _ root: String,
                                observation: CatalogVolumeObservation?) throws {
        let uuid = observation.flatMap { $0.hasPhysicalIdentity ? $0.key : nil } ?? Self.volumeUUID(root)
        guard let uuid, try storedVolumeBinding(db) != uuid else { return }
        try db.transaction {
            try db.script("CREATE TABLE IF NOT EXISTS native_volume_binding(uuid TEXT PRIMARY KEY)")
            try db.run("DELETE FROM native_volume_binding")
            try db.run("INSERT INTO native_volume_binding VALUES (?)", [.text(uuid)])
        }
    }

    private func discoverVideos(in root: String, check: () throws -> Void,
                                found: (ScanItem) throws -> Void) throws -> (skipped: [String], unreadable: [String], backups: Set<Data>) {
        var directories = [""]
        var skipped: [String] = []
        var unreadable: [String] = []
        var backups: Set<Data> = []
        var visited = 0
        while let relative = directories.popLast() {
            try check()
            let folder = relative.isEmpty ? root : root + "/" + relative
            let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { skipped.append(folder); continue }
            guard let stream = fdopendir(fd) else { close(fd); skipped.append(folder); continue }
            defer { closedir(stream) }
            let prefix = relative.isEmpty ? "" : relative + "/"
            var children: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { skipped.append(folder) }
                    break
                }
                visited += 1
                if visited.isMultiple(of: 32) { try check() }
                let type = Int32(entry.pointee.d_type)
                if type != DT_DIR && type != DT_REG && type != DT_UNKNOWN { continue }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name, name != ".", name != "..", !name.hasPrefix(".VideoLocator.move-") else { continue }
                if type == DT_DIR { children.append(prefix + name); continue }
                // Note which directories hold a backup while they are already
                // open. Probing each one later costs a seek on removable media.
                let isBackup = name.utf8.count == Self.backupName.utf8.count
                    && name.caseInsensitiveCompare(Self.backupName) == .orderedSame
                let ext = name.lastIndex(of: ".").map { name[name.index(after: $0)...].lowercased() }
                let isVideo = ext.map(Self.extensions.contains) ?? false
                guard type == DT_UNKNOWN || isVideo || isBackup else { continue }
                var info = stat()
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    if isVideo { unreadable.append(prefix + name) }
                    else if type == DT_UNKNOWN { skipped.append(root + "/" + prefix + name) }
                    continue
                }
                if info.st_mode & S_IFMT == S_IFDIR { children.append(prefix + name); continue }
                if isBackup {
                    // An alternate spelling is relevant only if the volume
                    // resolves the canonical name used when opening backups.
                    if name != Self.backupName && fstatat(fd, Self.backupName, &info, AT_SYMLINK_NOFOLLOW) != 0 { continue }
                    if info.st_mode & S_IFMT == S_IFREG { backups.insert(Data(folder.utf8)) }
                    continue
                }
                guard isVideo, info.st_mode & S_IFMT == S_IFREG else { continue }
                let path = prefix + name
                if info.st_size <= 0 { unreadable.append(path); continue }
                if name.hasPrefix("._"), Self.isAppleDouble(root + "/" + path) { continue }
                try found(ScanItem(relative: path, stamp: VideoFileStamp(info)))
            }
            directories.append(contentsOf: children.reversed())
        }
        return (skipped, unreadable, backups)
    }

    private func discoverPendingVideos(_ paths: [String], in root: String,
                                       check: () throws -> Void) throws -> (items: [ScanItem], unreadable: [String]) {
        var found: [ScanItem] = []
        var unreadable: [String] = []
        for relative in paths {
            try check()
            let path: String
            do {
                path = try Self.safePath(root, relative, allowMissingDirectory: true)
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            }
            do {
                let stamp = try VideoFileStamp.read(path)
                guard !Self.isAppleDouble(path) else { continue }
                found.append(ScanItem(relative: relative, stamp: stamp))
            } catch is CatalogError {
                // Empty files and links can replace a queued video while offline.
                unreadable.append(relative)
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            } catch let error as POSIXError where [.EACCES, .EPERM].contains(error.code) {
                unreadable.append(relative)
            }
        }
        return (found, unreadable)
    }

    private func recoverScanObservations(_ db: CatalogDatabase, library: NativeLibrary, volume: CatalogVolumeObservation,
                                         current: [Data: CatalogFileObservation], discovered: [ScanItem],
                                         progress: (@Sendable (String) -> Void)?,
                                         check: () throws -> Void) throws -> [Data: CatalogFileObservation] {
        guard volume.hasPhysicalIdentity, let driver = volume.key.split(separator: ":").first else { return current }
        let oldKeys = try db.rows("""
            SELECT DISTINCT volume_key FROM file_observations WHERE source_id=? AND platform='macos'
            """, [library.key]).map { $0.string("volume_key") }.filter { key in
                let parts = key.split(separator: ":")
                return !volume.readableKeys.contains(key) && parts.count == 2 && parts[0] == driver
                    && UUID(uuidString: String(parts[1])) != nil
            }
        guard oldKeys.count == 1, let oldKey = oldKeys.first else { return current }
        var bridged = volume
        bridged.legacyKey = oldKey
        let older = try fileObservations(db, library: library, volume: bridged)
        let unverified = discovered.filter { item in
            guard let candidate = older[item.pathKey], candidate.needsStableKey,
                  volume.matches(candidate.stamp, item.stamp) else { return false }
            return current[item.pathKey].map { !volume.matches($0.stamp, item.stamp) } ?? true
        }
        guard unverified.count > 2 else { return current }
        var seenDigests = Set<String>()
        var witnesses: [(ScanItem, String)] = []
        for item in unverified.sorted(by: { $0.stamp.size < $1.stamp.size }) {
            guard let record = older[item.pathKey], seenDigests.insert(record.digest).inserted else { continue }
            witnesses.append((item, record.digest))
            if witnesses.count == 2 { break }
        }
        guard witnesses.count == 2 else { return current }

        // A legacy FUSE mount UUID can change. Bind it to the current volume
        // only after two different files independently match their full digests.
        for (index, witness) in witnesses.enumerated() {
            try check()
            progress?("正在读取视频 \(index + 1)/\(witnesses.count) · 当前文件 0%")
            let (item, digest) = witness
            do {
                let path = try Self.safePath(library.root, item.relative)
                guard try Self.fingerprint(path, stamp: item.stamp, check: check,
                                           priority: library.root.hasPrefix("/Volumes/") ? diskReads : nil,
                                           adaptiveReads: true, yieldToDiscovery: true) == digest else { return current }
            } catch let error as PauseScan { throw error }
            catch let error as CancellationError { throw error }
            catch let error as POSIXError where [.EIO, .ENODEV, .ENXIO, .ESTALE].contains(error.code) { throw error }
            catch { return current }
        }
        try check()
        guard let present = observationVolume(library.root), present.key == volume.key, present.device == volume.device else {
            throw Self.unavailable
        }
        var recovered = current.merging(older) { trusted, _ in trusted }
        for item in unverified { recovered[item.pathKey] = older[item.pathKey] }
        return recovered
    }

    private func streamDiscovery(_ library: NativeLibrary, discovery: ScanDiscovery,
                                 priority: DiskReadPriority?, device: Int32,
                                 checkRoot: () throws -> Void, progress: (@Sendable (String) -> Void)?) throws -> (failures: Int, backups: Set<Data>) {
        let db = try CatalogDatabase(library.path, reuseStatements: true)
        var batch: [ScanItem] = []
        var count = 0
        var lastPublish = Date()
        // A removable volume can spend more time committing its SQLite
        // journal than collecting paths. Publish the first result immediately
        // and amortize later journal writes across larger discovery batches.
        let publishInterval: TimeInterval = priority == nil ? 0.25 : 2.5
        let publishLimit = priority == nil ? 64 : 256
        func check() throws {
            try discovery.check()
            if scanPauseRequested(for: library.root) { throw PauseScan() }
        }
        func publish() throws {
            guard !batch.isEmpty else { return }
            var added = 0
            try writer {
                try check()
                try checkRoot()
                try db.transaction {
                    for item in batch {
                        // The first scan has no prior pending rows. Ignore duplicate
                        // paths if a directory changes while readdir is in progress.
                        // Keep ids increasing even if the consumer empties the table.
                        let id = SQLValue.integer(Int64(count + added + 1))
                        added += try db.run("""
                            INSERT INTO pending_locations(id,source_id,relative_path,search_path,size_bytes,device,inode,modified_ns,changed_ns)
                            VALUES (?,?,?,?,?,?,?,?,?) ON CONFLICT(source_id,relative_path) DO NOTHING
                            """, [id, library.key, .text(item.relative), .text(Self.normalize(item.relative)), .integer(item.stamp.size)] + item.stamp.values)
                    }
                }
            }
            batch.removeAll(keepingCapacity: true)
            count += added
            lastPublish = Date()
            discovery.publish(count)
            progress?("已发现 \(count) 个视频，正在后台创建索引…")
        }
        let result = try discoverVideos(in: library.root, check: {
            if let priority { try priority.wait(on: device, yieldToDiscovery: true, checking: check) }
            else { try check() }
        }) { item in
            batch.append(item)
            if count == 0 || batch.count >= publishLimit || Date().timeIntervalSince(lastPublish) >= publishInterval { try publish() }
        }
        try publish()
        try writer {
            try check()
            try checkRoot()
            try clearMarker(enumerationMarker(library.root))
        }
        return (result.skipped.count + result.unreadable.count, result.backups)
    }

    func scan(_ path: String, resumeOnly: Bool = false, progress: (@Sendable (String) -> Void)?,
              cancelled: @escaping () throws -> Void) throws -> [String: Any] {
        guard let root = Self.canonicalDirectory(path), root != "/" else { throw Self.unavailable }
        var rootInfo = stat()
        guard lstat(root, &rootInfo) == 0 else { throw Self.unavailable }
        let rootDevice = rootInfo.st_dev
        let rootInode = rootInfo.st_ino
        let checkRoot: @Sendable () throws -> Void = {
            var current = stat()
            guard lstat(root, &current) == 0, current.st_dev == rootDevice, current.st_ino == rootInode,
                  Self.canonicalDirectory(root) == root else { throw Self.unavailable }
        }
        let first = !Self.exists(root + "/" + Self.catalogName)
        var registered: LibraryRegistration? = first ? try entries().first { $0.root == root } : nil
        let paused = pauseMarker(root)
        func skippedResume() -> [String: Any] {
            ["indexed": 0, "reused": 0, "unreadable": 0, "missing": 0, "skipped": true,
             "paused": Self.exists(paused), "source_id": registered?.id ?? 0]
        }
        if resumeOnly && first { return skippedResume() }
        var existingLibrary: NativeLibrary?
        var reattached = false
        if !first {
            existingLibrary = try writer { () -> NativeLibrary? in
                try checkRoot()
                let identity = try portableIdentity(root)
                let registrations = try entries()
                let prior = registrations.first { $0.libraryID == identity }
                let atRoot = registrations.first { $0.root == root }
                registered = atRoot
                if resumeOnly {
                    guard let atRoot, atRoot.libraryID == identity, hasPendingScan(atRoot), !Self.exists(paused),
                          Self.indexWarningForReadOnlyVolume(at: root) == nil else { return nil }
                }
                if let prior, prior.root != root, !Self.catalogFilesAreAbsent(at: prior.root) {
                    throw Self.ambiguousLocation
                }
                if let atRoot, atRoot.libraryID != identity { throw Self.unavailable }
                let tentative = LibraryRegistration(id: prior?.id ?? 0, root: root, libraryID: identity)
                let (checked, _) = try checkedCatalog(tentative, relocate: true)
                let entry = try atRoot ?? register(root: root, identity: identity)
                reattached = prior != nil && prior?.root != root
                try setMarker(pendingMarker(entry.id))
                if !resumeOnly { try clearMarker(paused) }
                return NativeLibrary(entry: entry, source: checked.source)
            }
            if resumeOnly && existingLibrary == nil { return skippedResume() }
            registered = existingLibrary?.entry
        }
        let priority = root.hasPrefix("/Volumes/") ? diskReads : nil
        var lastPauseCheck: UInt64 = 0
        func check(force: Bool = false) throws {
            try cancelled()
            guard registered != nil else { return }
            if scanPauseRequested(for: root) { throw PauseScan() }
            let now = DispatchTime.now().uptimeNanoseconds
            // In-app pause is signalled in memory after persisting its marker.
            // Avoid querying the removable drive for that marker every 125 ms.
            if force || now - lastPauseCheck >= 2_000_000_000 {
                lastPauseCheck = now
                if Self.exists(paused) { throw PauseScan() }
            }
        }

        do {
            var needsInitialSync = true
            if first {
                existingLibrary = try writer {
                    try checkRoot()
                    // On restart, a partially materialized worklist must not
                    // be mistaken for a complete directory enumeration.
                    try setMarker(scanMarker(root))
                    try setMarker(enumerationMarker(root))
                    needsInitialSync = Self.exists(root + "/" + Self.backupName)
                    let identity = try createLibrary(root: root)
                    let entry = try register(root: root, identity: identity)
                    try setMarker(pendingMarker(entry.id))
                    try clearMarker(paused)
                    return try openLibrary(entry)
                }
            }
            guard let library = existingLibrary else { throw Self.unavailable }
            registered = library.entry
            if first {
                saveSummary(library.entry.id, ["id": library.entry.id, "root": root, "count": 0, "indexed_count": 0])
            }
            if first || reattached {
                progress?(ScanRegistration.prefix + "{\"source_id\":\(library.entry.id)}")
            } else {
                progress?("已发现素材库 · 正在检查变化…")
            }
            let enumerationIncomplete = Self.exists(enumerationMarker(root))
            // The persisted worklist belongs to this scan. Device metadata can
            // change between mounts, so re-enumerating the whole folder here
            // could schedule already committed files for another content read.
            let resumeWorklist: [String]? = try { () -> [String]? in
                guard resumeOnly && !enumerationIncomplete else { return nil }
                let db = try CatalogDatabase(library.path, readOnly: true)
                let pending = try db.rows("SELECT relative_path FROM pending_locations WHERE source_id=? ORDER BY id",
                                          [library.key]).map { $0.string("relative_path") }
                if !pending.isEmpty { return pending }
                let hasLocations = try !db.rows("SELECT 1 FROM locations WHERE source_id=? LIMIT 1", [library.key]).isEmpty
                // A recovered backup without a materialized file list still
                // needs its first directory enumeration.
                return hasLocations ? [] : nil
            }()
            let checkRead = {
                if let priority { try priority.wait(on: rootDevice, yieldToDiscovery: true, checking: { try check() }) }
                else { try check() }
            }
            var discovered: [ScanItem] = []
            let skipped: [String], unreadable: [String]
            // Directories seen holding a backup during enumeration. Nil when no
            // enumeration ran, so the scan tail falls back to probing on disk.
            var enumeratedBackups: Set<Data>?
            if first {
                skipped = []
                unreadable = []
            } else if let resumeWorklist {
                (discovered, unreadable) = try discoverPendingVideos(resumeWorklist, in: root, check: checkRead)
                skipped = []
            } else {
                let enumeration = try discoverVideos(in: root, check: checkRead) { item in
                    discovered.append(item)
                }
                skipped = enumeration.skipped
                unreadable = enumeration.unreadable
                enumeratedBackups = enumeration.backups
            }
            try check()
            try checkRoot()
            let db = try CatalogDatabase(library.path, reuseStatements: true)
            let columns = "l.relative_path,l.device,l.inode,l.modified_ns,l.changed_ns,l.last_state,a.size_bytes,a.sha256"
            let old: [SQLRow]
            if first {
                old = []
            } else if resumeWorklist != nil {
                old = try db.rows("""
                    SELECT \(columns) FROM pending_locations p
                    JOIN locations l ON l.source_id=p.source_id AND l.relative_path=p.relative_path
                    JOIN assets a ON a.id=l.asset_id WHERE p.source_id=?
                    """, [library.key])
            } else {
                old = try db.rows("""
                    SELECT \(columns) FROM locations l JOIN assets a ON a.id=l.asset_id WHERE l.source_id=?
                    """, [library.key])
            }
            // SQLite path keys are byte-exact. Swift String equality folds
            // canonically equivalent names that NTFS can store separately.
            let previous = Dictionary(uniqueKeysWithValues: old.map { (Data($0.string("relative_path").utf8), $0) })
            let pendingColumns = "relative_path,device,inode,modified_ns,changed_ns,size_bytes"
            let stale = first ? [] : try db.rows("SELECT \(pendingColumns) FROM pending_locations WHERE source_id=?", [library.key])
            let previousPending = Dictionary(uniqueKeysWithValues: stale.map {
                (Data($0.string("relative_path").utf8), VideoFileStamp($0))
            })
            let volume = observationVolume(root)
            let sameVolume = !first ? try knownVolume(db, root, observation: volume) : false
            let pathsToCheck = resumeWorklist.flatMap { $0.count <= 256 ? $0 : nil }
            let observations = try volume.flatMap { volume -> [Data: CatalogFileObservation]? in
                guard !first, try hasFileObservations(db) else { return nil }
                let current = try fileObservations(db, library: library, volume: volume, paths: pathsToCheck)
                guard discovered.contains(where: { item in
                    current[item.pathKey].map { !volume.matches($0.stamp, item.stamp) } ?? true
                }) else { return current }
                return try recoverScanObservations(db, library: library, volume: volume, current: current,
                                                   discovered: discovered, progress: progress, check: { try check() })
            } ?? [:]
            if !first { try prepareScanMarkBackups(db, library, check: { try check(); try checkRoot() }) }

            // Leave a confirmed location's legacy stamp available to the other
            // platform. New or replaced content still gets a normal index row.
            func saveLocation(_ item: ScanItem, digest: String) throws -> Int64? {
                guard let volume, item.stamp.device == volume.device else {
                    let asset = try indexLocation(db, library: library, relative: item.relative, stamp: item.stamp, digest: digest)
                    if !first { try queueScanMarkBackup(db, library, relative: item.relative, asset: asset) }
                    return asset
                }
                let key = [library.key, .text(item.relative)]
                let matching = try db.rows("""
                    SELECT l.last_state FROM locations l JOIN assets a ON a.id=l.asset_id
                    WHERE l.source_id=? AND l.relative_path=? AND a.sha256=? AND a.size_bytes=?
                    """, key + [.text(digest), .integer(item.stamp.size)]).first
                let newlyIndexed: Int64?
                if let matching {
                    if matching.string("last_state") != "present" {
                        try db.run("UPDATE locations SET last_state='present' WHERE source_id=? AND relative_path=?", key)
                    }
                    try db.run("DELETE FROM pending_locations WHERE source_id=? AND relative_path=?", key)
                    newlyIndexed = nil
                } else {
                    newlyIndexed = try indexLocation(db, library: library, relative: item.relative, stamp: item.stamp, digest: digest)
                    if !first, let newlyIndexed {
                        try queueScanMarkBackup(db, library, relative: item.relative, asset: newlyIndexed)
                    }
                }
                try saveFileObservation(db, library: library, volume: volume, relative: item.relative, stamp: item.stamp, digest: digest)
                return newlyIndexed
            }
            var queue: [ScanItem] = []
            var reused: [(ScanItem, String)] = []
            var reusedCount = 0
            let skippedPrefix = skipped.map { Data(($0 + "/").utf8) }
            let seen = Set(discovered.map(\.pathKey)).union(unreadable.map { Data($0.utf8) })
            let prefix = Data((root + "/").utf8)
            let missing: (Data) -> Bool = { relative in
                !seen.contains(relative) && !skippedPrefix.contains { (prefix + relative).starts(with: $0) }
            }
            let absent = previous.filter { missing($0.key) && $0.value.string("last_state") != "missing" }
            let abandoned = previousPending.keys.filter(missing).map { String(decoding: $0, as: UTF8.self) }
            // Index history stays keyed by bytes. An exact file stamp can
            // reuse a digest after a path move, including a verified remount.
            var movesByInode: [Int64: [(stamp: VideoFileStamp, digest: String, observed: Bool)]] = [:]
            if discovered.contains(where: { previous[$0.pathKey] == nil }) {
                for (key, row) in previous where missing(key) {
                    let digest = row.string("sha256")
                    if let cached = observations[key], cached.digest == digest {
                        movesByInode[cached.stamp.inode, default: []].append((cached.stamp, digest, true))
                    }
                    let stored = VideoFileStamp(row)
                    movesByInode[stored.inode, default: []].append((stored, digest, false))
                }
            }
            func movedDigest(_ item: ScanItem) -> String? {
                guard let candidates = movesByInode[item.stamp.inode] else { return nil }
                let matches = Set(candidates.compactMap { candidate -> String? in
                    if candidate.observed {
                        return volume?.matches(candidate.stamp, item.stamp) == true ? candidate.digest : nil
                    }
                    return (volume == nil && candidate.stamp == item.stamp) ||
                        (sameVolume && item.stamp.device == Int64(rootDevice)
                         && candidate.stamp.sameFileOnAnotherMount(item.stamp)) ? candidate.digest : nil
                })
                return matches.count == 1 ? matches.first : nil
            }
            for item in discovered {
                let key = item.pathKey
                guard let row = previous[key] else {
                    if let digest = movedDigest(item) {
                        reusedCount += 1
                        reused.append((item, digest))
                    } else { queue.append(item) }
                    continue
                }
                let digest = row.string("sha256")
                let stored = VideoFileStamp(row)
                let observation = observations[key]
                let localMatch = observation.map { record in
                    record.digest == digest && volume?.matches(record.stamp, item.stamp) == true
                } ?? false
                let legacyMatch = stored == item.stamp || (sameVolume && item.stamp.device == Int64(rootInfo.st_dev)
                    && stored.sameFileOnAnotherMount(item.stamp))
                guard localMatch || legacyMatch else { queue.append(item); continue }
                reusedCount += 1
                let needsStamp = volume?.device == item.stamp.device
                    ? !localMatch || observation?.needsStableKey == true : stored != item.stamp
                if needsStamp || row.string("last_state") != "present" || previousPending[key] != nil {
                    reused.append((item, digest))
                }
            }
            let changed = queue.filter { previousPending[$0.pathKey] != $0.stamp }
            var newAssets: Set<Int64> = []
            var dirtyDirectories: [Data: String] = [:]
            if !changed.isEmpty || !reused.isEmpty || !absent.isEmpty || !abandoned.isEmpty || !unreadable.isEmpty {
                try setMarker(scanMarker(root))
                // Metadata is published before any full file read. Bound each
                // commit, leaving time for tag writes and other library reads.
                for start in stride(from: 0, to: changed.count, by: 512) {
                    try writer {
                        try check()
                        try checkRoot()
                        try db.transaction {
                            for item in changed[start..<min(start + 512, changed.count)] {
                                try putPending(db, source: library.source, relative: item.relative, stamp: item.stamp)
                            }
                        }
                    }
                }
                for start in stride(from: 0, to: reused.count, by: 512) {
                    try writer {
                        try check()
                        try checkRoot()
                        try db.transaction {
                            if volume != nil { try prepareFileObservations(db) }
                            for (item, digest) in reused[start..<min(start + 512, reused.count)] {
                                let path = root + "/" + item.relative
                                guard (try? VideoFileStamp.read(path, rejectPathSymlinks: true)) == item.stamp else { continue }
                                if let asset = try saveLocation(item, digest: digest), previous[item.pathKey] == nil {
                                    newAssets.insert(asset)
                                    let parent = (path as NSString).deletingLastPathComponent
                                    dirtyDirectories[Data(parent.utf8)] = parent
                                }
                            }
                        }
                    }
                }
                if !absent.isEmpty || !unreadable.isEmpty || !abandoned.isEmpty {
                    try writer {
                        try check()
                        try checkRoot()
                        try db.transaction {
                            for row in absent.values {
                                try db.run("UPDATE locations SET last_state='missing' WHERE source_id=? AND relative_path=?", [library.key, .text(row.string("relative_path"))])
                            }
                            for name in unreadable {
                                try db.run("UPDATE locations SET last_state='unreadable' WHERE source_id=? AND relative_path=? AND last_state!='unreadable'", [library.key, .text(name)])
                            }
                            for name in abandoned + unreadable {
                                try db.run("DELETE FROM pending_locations WHERE source_id=? AND relative_path=?", [library.key, .text(name)])
                            }
                        }
                    }
                }
            }
            if !first {
                if enumerationIncomplete {
                    try writer {
                        try check()
                        try checkRoot()
                        try clearMarker(enumerationMarker(root))
                    }
                }
                if queue.isEmpty {
                    progress?("已发现 \(discovered.count) 个视频 · 无需重新读取视频")
                } else {
                    progress?("已发现 \(discovered.count) 个视频，正在后台创建索引…")
                }
            }
            try check(force: true)
            let reportBackupMerge: () -> Void = { progress?("正在核对素材库标签备份…") }
            var batch: [(ScanItem, String?)] = []
            // Leave longer sequential reads between writes on removable media.
            // The first visible rows and explicitly paused scans still commit immediately.
            let writeInterval: TimeInterval = priority == nil ? 1.5 : 5
            var lastWrite = Date()
            var indexed = 0
            var leadingCommitted = false
            var failed = unreadable.count + skipped.count
            var caseSensitiveNames: Bool?
            func commit() throws {
                guard !batch.isEmpty else { return }
                if caseSensitiveNames == nil {
                    let properties = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                    caseSensitiveNames = properties?.volumeSupportsCaseSensitiveNames == true
                }
                var batchAssets: Set<Int64> = []
                var batchDirectories: [Data: String] = [:]
                var batchIndexed = 0
                try writer {
                    try checkRoot()
                    try db.transaction {
                        if volume != nil { try prepareFileObservations(db) }
                        var verifiedParents: [Data: Bool] = [:]
                        for (item, digest) in batch {
                            let path = root + "/" + item.relative
                            let parent = (path as NSString).deletingLastPathComponent
                            let key = Data(parent.utf8)
                            // Case-insensitive volumes still need the spelling
                            // check. A nested mount can have different rules.
                            let rejectPathSymlinks = caseSensitiveNames == true && item.stamp.device == Int64(rootDevice)
                            if digest != nil && !rejectPathSymlinks && verifiedParents[key] == nil {
                                verifiedParents[key] = Self.canonicalDirectory(parent) == parent
                            }
                            if let digest, rejectPathSymlinks || verifiedParents[key] == true,
                               (try? VideoFileStamp.read(path, rejectPathSymlinks: rejectPathSymlinks)) == item.stamp {
                                if let asset = try saveLocation(item, digest: digest) {
                                    batchAssets.insert(asset)
                                    batchDirectories[key] = parent
                                }
                                batchIndexed += 1
                            } else {
                                try db.run("UPDATE locations SET last_state='unreadable' WHERE source_id=? AND relative_path=?",
                                           [library.key, .text(item.relative)])
                                try db.run("DELETE FROM pending_locations WHERE source_id=? AND relative_path=?", [library.key, .text(item.relative)])
                            }
                        }
                    }
                }
                newAssets.formUnion(batchAssets)
                dirtyDirectories.merge(batchDirectories) { current, _ in current }
                indexed += batchIndexed
                failed += batch.count - batchIndexed
                batch.removeAll(keepingCapacity: true)
                lastWrite = Date()
                progress?("已索引 \(indexed) 个视频 · 复用 \(reusedCount) 个")
            }
            var lastReadProgress: UInt64 = 0
            var processed = 0
            let scanDirectory = ScanFileDirectory()
            func readFingerprint(_ item: ScanItem, total: Int) throws {
                let digest: String?
                do {
                    try check()
                    let (name, parent) = try scanDirectory.file(in: root, relative: item.relative)
                    var lastPercent = -1
                    let reportRead: ((Int64) -> Void)? = progress.map { emit in
                        { bytes in
                            let now = DispatchTime.now().uptimeNanoseconds
                            guard now - lastReadProgress >= 500_000_000 else { return }
                            let percent = min(100, Int(Double(bytes) / Double(item.stamp.size) * 100))
                            guard percent != lastPercent else { return }
                            lastPercent = percent
                            lastReadProgress = now
                            emit("正在读取视频 \(processed + 1)/\(total) · 当前文件 \(percent)%")
                        }
                    }
                    reportRead?(0)
                    // commit() verifies the pathname immediately before the
                    // index write. Keep the descriptor's post-read check here.
                    digest = try Self.fingerprint(name, stamp: item.stamp, check: { try check() }, priority: priority,
                                                  adaptiveReads: true, yieldToDiscovery: true,
                                                  directoryFD: parent, validatePathAfterReading: false, onRead: reportRead)
                }
                catch let error as PauseScan { throw error }
                catch let error as CancellationError { throw error }
                catch let error as POSIXError where [.EIO, .ENODEV, .ENXIO, .ESTALE].contains(error.code) { throw error }
                catch { try checkRoot(); digest = nil }
                processed += 1
                batch.append((item, digest))
                // Commit the first read right away so the leading row becomes
                // markable. Later files join full batches; a second single-row
                // commit costs a full fsync cycle on removable media.
                let firstBatchReady = first && !leadingCommitted
                if firstBatchReady || batch.count >= 128 || Date().timeIntervalSince(lastWrite) >= writeInterval {
                    leadingCommitted = true
                    try commit()
                }
            }

            func consumeInitialWorklist() throws {
                let discovery = ScanDiscovery()
                let producer = DispatchGroup()
                DispatchQueue.global(qos: .utility).async(group: producer) {
                    discovery.finish(Result {
                        try self.streamDiscovery(library, discovery: discovery, priority: priority, device: rootDevice,
                                                 checkRoot: checkRoot, progress: progress)
                    })
                }
                defer { discovery.cancel(); producer.wait() }
                var canReadEarlyOnMountedVolume = true
                // Slice tails are carried into the next slice uncommitted, so
                // paginate by id instead of relying on committed rows leaving.
                var pendingCursor: Int64 = 0
                while true {
                    try check()
                    let state = discovery.snapshot()
                    let discoveryResult = try state.completion?.get()
                    if let discoveryResult { enumeratedBackups = discoveryResult.backups }
                    let discoveringOnMountedVolume = priority != nil && discoveryResult == nil
                    if discoveringOnMountedVolume && !canReadEarlyOnMountedVolume {
                        discovery.wait(after: state.count)
                        continue
                    }
                    var pending = try db.rows("""
                        SELECT id,\(pendingColumns) FROM pending_locations
                        WHERE source_id=? AND id>? ORDER BY id LIMIT ?
                        """, [library.key, .integer(pendingCursor), .integer(discoveringOnMountedVolume ? 1 : 128)])
                    if pending.isEmpty {
                        if let discoveryResult { failed += discoveryResult.failures; break }
                        if !batch.isEmpty && Date().timeIntervalSince(lastWrite) >= writeInterval { try commit() }
                        discovery.wait(after: state.count)
                    } else {
                        // Only advance past rows this slice actually reads. A
                        // large file skipped during discovery stays reachable.
                        let sliceMaxID = pending[pending.count - 1].integer("id")
                        if discoveringOnMountedVolume {
                            // Sustained content reads compete with directory I/O
                            // on mounted drives. Allow one small file through,
                            // then give the full list priority on that drive.
                            canReadEarlyOnMountedVolume = false
                            if pending[0].integer("size_bytes") > 16 * 1024 * 1024 { continue }
                        }
                        // Exclude idle discovery time only when there is no tail
                        // waiting to be written from an earlier slice.
                        if batch.isEmpty { lastWrite = Date() }
                        let total = max(state.count, processed + pending.count)
                        // Give the newest known rows a head start. Later batches
                        // keep directory order for sequential disk reads.
                        for offset in 0..<min(max(0, 2 - indexed), pending.count) {
                            let leading = pending.indices.dropFirst(offset).min { left, right in
                                let lhs = pending[left], rhs = pending[right]
                                if lhs.integer("modified_ns") != rhs.integer("modified_ns") {
                                    return lhs.integer("modified_ns") > rhs.integer("modified_ns")
                                }
                                return lhs.string("relative_path").utf8.lexicographicallyPrecedes(rhs.string("relative_path").utf8)
                            }
                            if let leading, leading != offset {
                                let row = pending.remove(at: leading)
                                pending.insert(row, at: offset)
                            }
                        }
                        for row in pending {
                            let item = ScanItem(relative: row.string("relative_path"), stamp: VideoFileStamp(row))
                            try readFingerprint(item, total: total)
                        }
                        pendingCursor = sliceMaxID
                        // A small slice tail rides into the next slice. Committing
                        // it here would cost a full fsync for a handful of rows.
                        if batch.count >= 32 { try commit() }
                    }
                }
            }
            do {
                if first { try consumeInitialWorklist() }
                else { for item in queue { try readFingerprint(item, total: queue.count) } }
            } catch let error as PauseScan {
                try commit()
                throw error
            } catch let error as CancellationError {
                try commit()
                throw error
            }
            try commit()
            try check(force: true)
            try checkRoot()
            // Enumeration already noted which directories hold a backup. Check
            // those candidates again so a removed backup is not recreated.
            // A resumed worklist has no enumeration and checks all directories.
            // Backups created mid-scan by mark writes are already in sync.
            for (key, folder) in dirtyDirectories where folder != root
                && (enumeratedBackups?.contains(key) ?? true) && Self.exists(folder + "/" + Self.backupName) {
                try check()
                try syncBackup(library, directory: folder)
            }
            // Scans do not edit tags. Reconcile the root once, when both newly
            // indexed assets and anything restored from child backups are visible.
            if needsInitialSync || !newAssets.isEmpty {
                try syncRootDuringScan(library, restoreModels: dirtyDirectories[Data(root.utf8)] != nil,
                                       willMerge: reportBackupMerge)
            }
            if !first { try finishScanMarkBackups(db, library, check: { try check(); try checkRoot() }) }
            let relinked = try reconcileFinderMoves(library, assets: newAssets, check: { try check() })
            try writer {
                try check(force: true)
                try checkRoot()
                if failed == 0 && resumeWorklist == nil { try rememberVolume(db, root, observation: volume) }
                try clearMarker(pendingMarker(library.entry.id))
                try clearMarker(scanMarker(root))
            }
            if let summary = try? sourceSummary(library) { saveSummary(library.entry.id, summary) }
            return ["indexed": indexed, "reused": reusedCount, "unreadable": failed, "missing": absent.count,
                    "source_id": library.entry.id, "relinked": relinked]
        } catch is PauseScan {
            return ["indexed": 0, "reused": 0, "unreadable": 0, "missing": 0, "paused": true,
                    "source_id": registered?.id ?? 0]
        }
    }
}
