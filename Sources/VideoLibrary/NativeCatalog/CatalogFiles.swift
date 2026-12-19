import Darwin
import Foundation

extension NativeCatalog {
    private static let indexedLocation = """
        SELECT l.*,a.size_bytes,a.sha256 FROM locations l JOIN assets a ON a.id=l.asset_id
        WHERE l.source_id=? AND l.relative_path=? AND l.asset_id=?
        """

    static func indexWarningForReadOnlyVolume(at path: String) -> String? {
        var mount = statfs()
        guard statfs(path, &mount) == 0, mount.f_flags & UInt32(MNT_RDONLY) != 0 else { return nil }
        return "素材库磁盘以只读方式挂载。恢复写入权限后可重试。"
    }

    func validateIndexedFile(_ row: SQLRow, _ library: NativeLibrary, in db: CatalogDatabase,
                             verifiedVolume: CatalogVolumeObservation? = nil) throws {
        let path = try Self.safePath(library.root, row.string("relative_path"))
        let stored = VideoFileStamp(row)
        let current = try VideoFileStamp.read(path)
        if stored == current { return }
        let volume = verifiedVolume ?? observationVolume(library.root)
        if try unchangedAfterRemount(stored, current, library, db, observation: volume) { return }
        if let volume,
           let observation = try fileObservation(db, library, row: row, volume: volume),
           volume.matches(observation, current) { return }
        throw CatalogError(text: "影片已移动或内容有变化，请重新扫描素材库。")
    }

    func revalidateVideo(_ args: CatalogArguments, _ library: NativeLibrary, cancelled: () throws -> Void) throws -> [String: Any] {
        let relative = args[2]
        let asset = try args.id(1)
        let db = try CatalogDatabase(library.path, readOnly: true)
        let row = try indexedVideo(db, library, relative: relative, asset: asset)
        let path = try Self.safePath(library.root, relative)
        let old = VideoFileStamp(row)
        let current = try VideoFileStamp.read(path)
        let volume = asset > 0 && old != current ? observationVolume(library.root) : nil
        let observed = try volume.flatMap { try fileObservationRecord(db, library, row: row, volume: $0) }
        let reuse = volume.map { volume in observed.map { volume.matches($0.stamp, current) } ?? false } ?? false
        var writeWarning = Self.indexWarningForReadOnlyVolume(at: library.root)
        if old != current && !reuse {
            // For a legacy index or a filesystem with unstable IDs, verify
            // only the selected video rather than re-reading the whole disk.
            let metadataMatch = try unchangedAfterRemount(old, current, library, db, observation: volume)
            if !metadataMatch {
                let changed = CatalogError(text: "该视频的内容已变化，请快速重新扫描此素材库。")
                guard old.size == current.size else { throw changed }
                if asset < 0 {
                    // Pending rows carry no digest or marks. Verify basic
                    // metadata for playback without advancing the paused scan.
                    guard old.modified == current.modified else { throw changed }
                } else {
                    let priority = library.root.hasPrefix("/Volumes/") ? diskReads : nil
                    guard try Self.fingerprint(path, stamp: current, check: cancelled, priority: priority)
                            == row.string("sha256") else { throw changed }
                }
            }
        }
        if asset > 0 && old != current && (!reuse || observed?.needsStableKey == true) && writeWarning == nil {
            try cancelled()
            do {
                try writer {
                    let writable = try CatalogDatabase(library.path)
                    try cancelled()
                    try writable.transaction {
                        guard try writable.rows("SELECT library_id FROM catalog_identity").map({ $0.string("library_id") })
                                == [library.entry.libraryID],
                              try VideoFileStamp.read(path) == current else { throw Self.unavailable }
                        let entry = try indexedVideo(writable, library, relative: relative, asset: asset)
                        guard entry.string("sha256") == row.string("sha256") else { throw Self.unavailable }
                        let recorded = VideoFileStamp(entry)
                        if recorded == current { return }
                        guard recorded == old else { throw Self.unavailable }
                        if let volume, volume.device == current.device {
                            try prepareFileObservations(writable)
                            try saveFileObservation(writable, library: library, volume: volume, relative: relative,
                                                    stamp: current, digest: row.string("sha256"))
                        } else {
                            try writable.run("UPDATE locations SET device=?,inode=?,modified_ns=?,changed_ns=? WHERE source_id=? AND relative_path=?",
                                             current.values + [library.key, .text(relative)])
                        }
                    }
                }
            } catch let error as CatalogSQLiteError where error.mayPreventIndexWrite {
                // The checked media can be previewed even if SQLite cannot renew its recorded stamp.
                try cancelled()
                guard try VideoFileStamp.read(path) == current else { throw Self.unavailable }
                writeWarning = error.localizedDescription
            }
        }
        var updated = row
        for (key, value) in zip(["device", "inode", "modified_ns", "changed_ns"], current.values) { updated[key] = value }
        var result: [String: Any] = ["video": videoJSON(updated, library)]
        result["write_warning"] = writeWarning
        return result
    }

    private func unchangedAfterRemount(_ before: VideoFileStamp, _ after: VideoFileStamp, _ library: NativeLibrary,
                                       _ db: CatalogDatabase, observation: CatalogVolumeObservation?) throws -> Bool {
        var info = stat()
        guard before.sameFileOnAnotherMount(after), lstat(library.root, &info) == 0,
              Int64(info.st_dev) == after.device else { return false }
        return try knownVolume(db, library.root, observation: observation)
    }

    func recordTrash(_ args: CatalogArguments, _ library: NativeLibrary) throws -> [String: Any] {
        guard let asset = args.option("--asset") else { throw Self.unavailable }
        let db = try CatalogDatabase(library.path)
        try writer {
            try db.transaction {
                let entries = asset < 0
                    ? try db.rows("SELECT * FROM pending_locations WHERE source_id=? AND relative_path=? AND id=?",
                                  [library.key, .text(args[1]), .integer(-asset)])
                    : try db.rows(Self.indexedLocation, [library.key, .text(args[1]), .integer(asset)])
                guard var row = entries.first else { throw Self.unavailable }
                if asset > 0, let volume = observationVolume(library.root),
                   let observation = try fileObservation(db, library, row: row, volume: volume) {
                    row = volume.present(observation, in: row)
                }
                guard VideoFileStamp(row).revision == args.options["--revision"] else {
                    throw CatalogError(text: "影片的索引记录已变化，请重新扫描素材库。")
                }
                let path = try Self.safePath(library.root, args[1])
                var info = stat()
                guard lstat(path, &info) != 0, errno == ENOENT else {
                    throw CatalogError(text: "原位置已有文件，已保留索引。")
                }
                try db.run("UPDATE locations SET last_state='missing' WHERE source_id=? AND relative_path=?", [library.key, .text(args[1])])
                try db.run("DELETE FROM pending_locations WHERE source_id=? AND relative_path=?", [library.key, .text(args[1])])
            }
        }
        forgetSummary(library.entry.id)
        return ["recorded": true]
    }

    func moveVideo(_ args: CatalogArguments, progress: (@Sendable (String) -> Void)?,
                   cancelled: @escaping () throws -> Void) throws -> [String: Any] {
        let asset = try args.id(1)
        guard let origin = try library(args.id(0)), let target = try library(args.id(2)),
              origin.entry.id != target.entry.id, asset > 0 else { throw Self.unavailable }
        let relative = args[3]
        let path = try Self.safePath(origin.root, relative)
        let name = (relative as NSString).lastPathComponent
        let destination = target.root + "/" + name
        let db = try CatalogDatabase(origin.path)
        let row = try indexedVideo(db, origin, relative: relative, asset: asset)
        try validateIndexedFile(row, origin, in: db)
        let stamp = try VideoFileStamp.read(path)
        var targetInfo = stat()
        guard lstat(target.root, &targetInfo) == 0 else { throw Self.unavailable }
        let sameDisk = UInt64(bitPattern: stamp.device) == UInt64(bitPattern: Int64(targetInfo.st_dev))
        let digest = row.string("sha256")
        let staging = target.root + "/.VideoLocator.move-" + UUID().uuidString
        var transferred = path
        if !sameDisk {
            try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            transferred = staging + "/" + name
        }
        defer { if !sameDisk { try? FileManager.default.removeItem(atPath: staging) } }
        guard !Self.exists(destination) else { throw CatalogError(text: "目标素材库已有同名文件：\(name)") }
        if !sameDisk {
            progress?("正在复制并校验 \(name)…")
            try FileManager.default.copyItem(atPath: path, toPath: transferred)
            let staged = try VideoFileStamp.read(transferred)
            guard try Self.fingerprint(transferred, stamp: staged, check: cancelled) == digest else {
                throw CatalogError(text: "目标文件校验失败，源视频已保留。")
            }
        }
        try cancelled()
        try syncRoot(origin)
        try syncRoot(target)
        let targetDB = try CatalogDatabase(target.path)
        let targetAsset = try writer {
            _ = try openLibrary(target.entry)
            _ = try openLibrary(origin.entry)
            let checked = try indexedVideo(db, origin, relative: relative, asset: asset)
            guard checked.string("sha256") == digest, try VideoFileStamp.read(path) == stamp else { throw Self.unavailable }
            let movingStamp = try VideoFileStamp.read(transferred)
            try Self.publishFile(transferred, to: destination)
            do {
                let stored = try VideoFileStamp.read(destination)
                guard stored.inode == movingStamp.inode, stored.device == movingStamp.device,
                      stored.size == movingStamp.size, stored.modified == movingStamp.modified else { throw Self.unavailable }
                return try targetDB.transaction {
                    let targetAsset = try indexLocation(targetDB, library: target, relative: name, stamp: stored, digest: digest)
                    try copyAssetPayload(db, origin, asset, targetDB, target, targetAsset)
                    return targetAsset
                }
            } catch {
                if let current = try? VideoFileStamp.read(destination), current.inode == movingStamp.inode,
                   current.device == movingStamp.device, current.modified == movingStamp.modified, current.size == movingStamp.size {
                    do { try Self.publishFile(destination, to: transferred) }
                    catch { throw CatalogError(text: "索引未完成，影片保留在目标目录，请重新扫描。") }
                }
                throw error
            }
        }
        var backupWarning: String?
        do { try syncBackup(target, directory: target.root, asset: targetAsset, storeModels: true) }
        catch {
            let warning = "影片索引已保存，目标库的附加备份未更新。"
            if !sameDisk { return ["relative_path": name, "warning": warning + " 两处视频均已保留。"] }
            backupWarning = warning
        }
        if !sameDisk {
            do {
                try cancelled()
                let parking = (path as NSString).deletingLastPathComponent + "/.VideoLocator.move-" + UUID().uuidString
                guard try VideoFileStamp.read(path) == stamp else { throw Self.unavailable }
                try Self.publishFile(path, to: parking)
                var remove = false
                defer { if !remove { try? Self.publishFile(parking, to: path) } }
                let parked = try VideoFileStamp.read(parking)
                guard parked.device == stamp.device, parked.inode == stamp.inode, parked.size == stamp.size,
                      parked.modified == stamp.modified else { throw Self.unavailable }
                guard unlink(parking) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                remove = true
            } catch {
                return ["relative_path": name, "warning": "目标视频和索引已保存。源目录出现变化或无法移除，源文件已保留。"]
            }
        }
        do {
            _ = try writer {
                try db.run("UPDATE locations SET last_state='missing' WHERE source_id=? AND relative_path=? AND asset_id=?",
                           [origin.key, .text(relative), .integer(asset)])
            }
        } catch {
            return ["relative_path": name, "warning": "影片已移动，源索引待更新，请快速重新扫描。"]
        }
        forgetSummary(origin.entry.id)
        forgetSummary(target.entry.id)
        var result: [String: Any] = ["relative_path": name]
        result["warning"] = backupWarning
        return result
    }

    private func copyAssetPayload(_ origin: CatalogDatabase, _ source: NativeLibrary, _ oldAsset: Int64,
                                  _ target: CatalogDatabase, _ destination: NativeLibrary, _ asset: Int64) throws {
        let old = SQLValue.integer(oldAsset)
        let new = SQLValue.integer(asset)
        if let scene = try origin.rows("SELECT engine,duration FROM visual_assets WHERE asset_id=?", [old]).first,
           try target.run("INSERT OR IGNORE INTO visual_assets VALUES (?,?,?)", [new] + scene.values("engine", "duration")) > 0 {
            let labels = try origin.rows("""
                SELECT f.time,l.label,l.score FROM visual_frames f JOIN visual_labels l ON l.frame_id=f.id WHERE f.asset_id=?
                """, [old])
            for label in labels {
                try target.run("INSERT OR IGNORE INTO visual_frames(asset_id,time) VALUES(?,?)", [new] + label.values("time"))
                try target.run("""
                    INSERT OR IGNORE INTO visual_labels SELECT id,?,? FROM visual_frames WHERE asset_id=? AND time=?
                    """, label.values("label", "score") + [new] + label.values("time"))
            }
        }
        for row in try origin.rows("SELECT engine,duration FROM embedding_assets WHERE asset_id=?", [old]) {
            let engine = row["engine"] ?? .null
            if try target.run("INSERT OR IGNORE INTO embedding_assets VALUES (?,?,?)", [engine, new] + row.values("duration")) > 0 {
                for frame in try origin.rows("SELECT time,embedding FROM embedding_frames WHERE engine=? AND asset_id=?", [engine, old]) {
                    try target.run("INSERT INTO embedding_frames VALUES (?,?,?,?)", [engine, new] + frame.values("time", "embedding"))
                }
            }
        }
        for row in try origin.rows("SELECT engine,action_key,duration FROM action_assets WHERE asset_id=?", [old]) {
            let key = row.values("engine", "action_key")
            if try target.run("INSERT OR IGNORE INTO action_assets VALUES (?,?,?,?)", key + [new] + row.values("duration")) > 0 {
                for window in try origin.rows("SELECT time,status FROM action_windows WHERE engine=? AND action_key=? AND asset_id=?", key + [old]) {
                    try target.run("INSERT INTO action_windows VALUES (?,?,?,?,?)", key + [new] + window.values("time", "status"))
                }
            }
        }
        for row in try origin.rows("SELECT id,time,label,updated_ns,deleted FROM library_marks WHERE source_id=? AND asset_id=?",
                                   [source.key, old]) {
            if let previous = try target.rows("SELECT asset_id,updated_ns FROM library_marks WHERE source_id=? AND id=?",
                                              [destination.key] + row.values("id")).first {
                guard previous.integer("asset_id") == asset else {
                    throw CatalogError(text: "目标素材库存在相同标记编号。")
                }
                if previous.integer("updated_ns") >= row.integer("updated_ns") { continue }
            }
            let originalLabel = row.string("label")
            let label: String
            if originalLabel == ManualMark.favoriteLabel { label = originalLabel }
            else if row.integer("deleted") != 0 { label = "" }
            else { label = try addTag(target, destination, originalLabel) }
            try target.run("""
                INSERT INTO library_marks VALUES (?,?,?,?,?,?,?) ON CONFLICT(source_id,id) DO UPDATE SET
                time=excluded.time,label=excluded.label,updated_ns=excluded.updated_ns,deleted=excluded.deleted
                """, [destination.key] + row.values("id") + [new] + row.values("time") + [.text(label)] + row.values("updated_ns", "deleted"))
        }
    }

    func reconcileFinderMoves(_ target: NativeLibrary, assets: Set<Int64>, check: () throws -> Void) throws -> Int {
        guard !assets.isEmpty else { return 0 }
        let targetDB = try CatalogDatabase(target.path, reuseStatements: true)
        var rootInfo = stat()
        guard lstat(target.root, &rootInfo) == 0 else { throw Self.unavailable }
        let volume = observationVolume(target.root)
        try targetDB.script("CREATE TEMP TABLE scan_new_assets(id INTEGER PRIMARY KEY)")
        try targetDB.transaction(write: false) {
            for asset in assets { try targetDB.run("INSERT INTO scan_new_assets VALUES (?)", [.integer(asset)]) }
        }
        var candidates: [Data: [(NativeLibrary, SQLRow)]] = [:]
        for entry in try entries() where entry.id != target.entry.id {
            try check()
            var info = stat()
            guard lstat(entry.root, &info) == 0, info.st_dev == rootInfo.st_dev,
                  let origin = try? openLibrary(entry) else { continue }
            try targetDB.run("ATTACH DATABASE ? AS original", [.text(origin.path)])
            defer { _ = try? targetDB.run("DETACH DATABASE original") }
            let observationJoin: String
            let observedFile: String
            var bindings: [SQLValue] = [target.key, origin.key]
            if let volume, !(try targetDB.rows("SELECT 1 FROM original.sqlite_master WHERE type='table' AND name='file_observations'")).isEmpty {
                observationJoin = """
                    LEFT JOIN original.file_observations f ON f.source_id=o.source_id AND f.relative_path=o.relative_path
                      AND f.platform='macos' AND f.volume_key=? AND f.sha256=v.sha256 AND f.size_bytes=v.size_bytes
                    """
                observedFile = "OR f.inode=d.inode"
                bindings.insert(.text(volume.key), at: 0)
            } else {
                observationJoin = ""
                observedFile = ""
            }
            let related = try targetDB.rows("""
                SELECT d.relative_path AS destination,d.asset_id AS target_asset, o.relative_path AS original,
                       o.asset_id AS old_asset,o.last_state AS old_state
                FROM scan_new_assets n CROSS JOIN main.locations d ON d.asset_id=n.id
                JOIN main.assets a ON a.id=n.id
                JOIN original.assets v ON v.sha256=a.sha256 AND v.size_bytes=a.size_bytes
                JOIN original.locations o ON o.asset_id=v.id
                \(observationJoin)
                WHERE d.source_id=? AND d.last_state='present' AND o.source_id=?
                  AND ((o.device=d.device AND o.inode=d.inode) \(observedFile))
                """, bindings)
            for row in related {
                candidates[Data(row.string("destination").utf8), default: []].append((origin, row))
            }
        }
        var count = 0
        for matches in candidates.values where matches.count == 1 {
            try check()
            let (library, item) = matches[0]
            let relative = item.string("destination")
            do {
                let original = try Self.safePath(library.root, item.string("original"))
                var info = stat()
                guard lstat(original, &info) != 0, errno == ENOENT else { continue }
                let old = item.integer("old_asset")
                let new = item.integer("target_asset")
                let origin = try CatalogDatabase(library.path)
                try writer {
                    try targetDB.transaction {
                        let row = try indexedVideo(targetDB, target, relative: relative, asset: new)
                        try validateIndexedFile(row, target, in: targetDB)
                        try copyAssetPayload(origin, library, old, targetDB, target, new)
                    }
                }
                try syncBackup(target, directory: ((target.root + "/" + relative) as NSString).deletingLastPathComponent,
                               asset: new, storeModels: true)
                try syncRoot(target, asset: new)
                _ = try writer {
                    try origin.run("UPDATE locations SET last_state='missing' WHERE source_id=? AND relative_path=? AND asset_id=?",
                                   [library.key, .text(item.string("original")), .integer(old)])
                }
                forgetSummary(library.entry.id)
                count += 1
            } catch {
                // Leave both catalogs recoverable when a file or disk changes.
                continue
            }
        }
        return count
    }
}
