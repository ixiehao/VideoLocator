import Darwin
import Foundation

struct RootBackupStamp: Equatable {
    private let catalog: VideoFileStamp
    private let backup: VideoFileStamp

    init?(_ library: NativeLibrary) {
        let backupPath = library.root + "/" + NativeCatalog.backupName
        for path in [library.path, backupPath] {
            for suffix in ["-wal", "-shm", "-journal"] {
                var info = stat()
                guard lstat(path + suffix, &info) != 0, errno == ENOENT else { return nil }
            }
        }
        guard let catalog = try? VideoFileStamp.read(library.path),
              let backup = try? VideoFileStamp.read(backupPath) else { return nil }
        self.catalog = catalog
        self.backup = backup
    }
}

extension NativeCatalog {
    private func validateBackup(_ db: CatalogDatabase, schema: String = "main") throws {
        guard try db.rows("PRAGMA \(schema).application_id").first?.integer("application_id") == 0x564C4F43,
              try db.rows("PRAGMA \(schema).user_version").first?.integer("user_version") == 1 else {
            throw CatalogError(text: "同名文件不是 Video Locator 备份索引。")
        }
    }

    private func backupPath(_ directory: String, create: Bool) throws -> String {
        let path = directory + "/" + Self.backupName
        if !Self.exists(path), create {
            let db = try CatalogDatabase(":memory:")
            try db.script(CatalogSchema.portable)
            try db.publish(to: path)
        }
        try CatalogDatabase.checkFile(path, portableIndex: true)
        for suffix in ["-wal", "-shm", "-journal"] {
            try CatalogDatabase.checkFile(path + suffix, optional: true, portableIndex: true)
        }
        return path
    }

    func syncRoot(_ library: NativeLibrary, asset: Int64? = nil) throws {
        try syncBackup(library, directory: library.root, asset: asset)
    }

    func syncRootDuringScan(_ library: NativeLibrary, restoreModels: Bool, willMerge: () -> Void) throws {
        try writer {
            let before = RootBackupStamp(library)
            if !restoreModels, let before, verifiedRootBackup(library.entry.id) == before { return }
            willMerge()
            saveVerifiedRootBackup(library.entry.id, nil)
            try mergeBackup(library, directory: library.root, restoreRootModels: restoreModels)
            // A merge that changed either database may have created tag entries
            // that the next pass needs to propagate. Only remember a no-op.
            if let before, RootBackupStamp(library) == before {
                saveVerifiedRootBackup(library.entry.id, before)
            }
        }
    }

    func syncBackup(_ library: NativeLibrary, directory: String, asset: Int64? = nil, marksOnly: Bool = false,
                    storeModels: Bool = false) throws {
        try writer {
            try mergeBackup(library, directory: directory, asset: asset, marksOnly: marksOnly,
                            storeModels: storeModels)
        }
    }

    private func mergeBackup(_ library: NativeLibrary, directory: String, asset: Int64? = nil, marksOnly: Bool = false,
                             storeModels: Bool = false, restoreRootModels: Bool = false) throws {
        guard (directory == library.root || directory.hasPrefix(library.root + "/")),
              Self.canonicalDirectory(directory) == directory else { throw Self.unavailable }
        let isRoot = directory == library.root
        let path = try backupPath(directory, create: !isRoot)
        let db = try CatalogDatabase(library.path, reuseStatements: true)
        try db.run("ATTACH DATABASE ? AS portable", [.text(path)])
        try db.script("CREATE TEMP TABLE scoped_assets (id INTEGER PRIMARY KEY, sha256 TEXT NOT NULL, size_bytes INTEGER NOT NULL)")
        try db.transaction {
            try validateBackup(db, schema: "portable")
            if isRoot, try db.rows("SELECT library_id FROM portable.library_identity")
                .map({ $0.string("library_id") }) != [library.entry.libraryID] { throw Self.unavailable }
            if let asset {
                try db.run("INSERT INTO scoped_assets SELECT id,sha256,size_bytes FROM assets WHERE id=?", [.integer(asset)])
            } else if isRoot {
                try db.run("""
                    INSERT OR IGNORE INTO scoped_assets
                    SELECT a.id,a.sha256,a.size_bytes FROM
                        (SELECT DISTINCT sha256 FROM portable.library_marks WHERE library_id=?) p
                    JOIN assets a ON a.sha256=p.sha256
                    """, [library.identity])
                try db.run("""
                    INSERT OR IGNORE INTO scoped_assets
                    SELECT a.id,a.sha256,a.size_bytes FROM
                        (SELECT DISTINCT asset_id FROM library_marks WHERE source_id=?) m
                    JOIN assets a ON a.id=m.asset_id
                    """, [library.key])
            } else {
                let relative = String(directory.dropFirst(library.root.count + 1)) + "/"
                try db.run("""
                    INSERT INTO scoped_assets SELECT DISTINCT a.id,a.sha256,a.size_bytes FROM assets a
                    JOIN locations l ON l.asset_id=a.id
                    WHERE l.source_id=? AND l.last_state='present' AND substr(l.relative_path,1,length(?))=?
                    AND instr(substr(l.relative_path,length(?)+1),'/')=0
                    """, [library.key, .text(relative), .text(relative), .text(relative)])
            }
            if isRoot {
                try syncTagHistory(db, library: library, restoring: true)
            }
            try mergeMarks(db, library: library)
            if isRoot {
                // Restoring marks can create missing tags. Export them in the
                // same transaction, after the marks and their renames settle.
                try syncTagHistory(db, library: library, restoring: false)
            }
            if !marksOnly && (!isRoot || asset != nil || restoreRootModels) {
                if restoreRootModels {
                    try db.run("""
                        INSERT OR IGNORE INTO scoped_assets SELECT a.id,a.sha256,a.size_bytes
                        FROM locations l JOIN assets a ON a.id=l.asset_id
                        WHERE l.source_id=? AND l.last_state='present' AND instr(l.relative_path,'/')=0
                        """, [library.key])
                }
                try restoreAnalysis(db)
            }
            if storeModels { try backupAnalysis(db) }
        }
    }

    func prepareScanMarkBackups(_ db: CatalogDatabase, _ library: NativeLibrary, check: () throws -> Void) throws {
        guard try db.rows("SELECT 1 FROM sqlite_master WHERE name='pending_scan_mark_backups' AND type='table'").isEmpty
        else { return }
        try writer {
            try check()
            // Seed existing libraries once. An older scan may already have
            // indexed a relocated film without updating its directory backup.
            try db.transaction {
                try db.script("""
                    CREATE TABLE IF NOT EXISTS pending_scan_mark_backups (relative_path TEXT PRIMARY KEY) WITHOUT ROWID
                    """)
                try db.run("""
                    INSERT OR IGNORE INTO pending_scan_mark_backups
                    SELECT DISTINCT l.relative_path FROM library_marks m
                    JOIN locations l ON l.asset_id=m.asset_id AND l.source_id=m.source_id
                    WHERE m.source_id=? AND l.last_state='present' AND instr(l.relative_path,'/')>0
                    """, [library.key])
            }
        }
    }

    func queueScanMarkBackup(_ db: CatalogDatabase, _ library: NativeLibrary, relative: String, asset: Int64) throws {
        guard relative.contains("/") else { return }
        try db.run("""
            INSERT OR IGNORE INTO pending_scan_mark_backups
            SELECT ? WHERE EXISTS (SELECT 1 FROM library_marks WHERE source_id=? AND asset_id=?)
            """, [.text(relative), library.key, .integer(asset)])
    }

    func finishScanMarkBackups(_ db: CatalogDatabase, _ library: NativeLibrary, check: () throws -> Void) throws {
        let pending = try db.rows("""
            SELECT p.relative_path,l.last_state FROM pending_scan_mark_backups p
            LEFT JOIN locations l ON l.source_id=? AND l.relative_path=p.relative_path
            """, [library.key])
        guard !pending.isEmpty else { return }
        var directories: [Data: String] = [:]
        for row in pending where row.string("last_state") == "present" {
            let path = try Self.safePath(library.root, row.string("relative_path"))
            let directory = (path as NSString).deletingLastPathComponent
            directories[Data(directory.utf8)] = directory
        }
        for directory in directories.values.sorted() {
            try check()
            try syncBackup(library, directory: directory, marksOnly: true)
        }
        try writer {
            try check()
            let verified = verifiedRootBackup(library.entry.id).map { RootBackupStamp(library) == $0 } == true
            try db.transaction {
                for row in pending {
                    try db.run("DELETE FROM pending_scan_mark_backups WHERE relative_path=?", row.values("relative_path"))
                }
            }
            // Removing the completed work changes the database timestamp
            // without changing the already reconciled marks in either file.
            if verified { saveVerifiedRootBackup(library.entry.id, RootBackupStamp(library)) }
        }
    }

    private func syncTagHistory(_ db: CatalogDatabase, library: NativeLibrary, restoring: Bool) throws {
        let (destination, destinationKey, destinationID) = restoring
            ? ("main", "source_id", library.key) : ("portable", "library_id", library.identity)
        let (source, sourceKey, sourceID) = restoring
            ? ("portable", "library_id", library.identity) : ("main", "source_id", library.key)
        for (table, key, data) in [("library_tags", "name", ["updated_ns", "deleted"]),
                                   ("library_renames", "old_name", ["new_name", "updated_ns"])] {
            let columns = ([key] + data).joined(separator: ",")
            let updates = data.map { "\($0)=excluded.\($0)" }.joined(separator: ",")
            try db.run("""
                INSERT INTO \(destination).\(table)(\(destinationKey),\(columns))
                SELECT ?,\(columns) FROM \(source).\(table) WHERE \(sourceKey)=?
                ON CONFLICT(\(destinationKey),\(key)) DO UPDATE SET \(updates)
                WHERE excluded.updated_ns>\(table).updated_ns
                """, [destinationID, sourceID])
        }
    }

    private func mergeMarks(_ db: CatalogDatabase, library: NativeLibrary) throws {
        if try !db.rows("""
            SELECT 1 FROM scoped_assets a
            CROSS JOIN library_marks m ON m.source_id=? AND m.asset_id=a.id
            JOIN portable.library_marks p ON p.library_id=? AND p.id=m.id WHERE p.sha256!=a.sha256
            UNION ALL
            SELECT 1 FROM scoped_assets a
            CROSS JOIN portable.library_marks p ON p.library_id=? AND p.sha256=a.sha256
            JOIN library_marks m ON m.source_id=? AND m.id=p.id WHERE m.asset_id!=a.id
            LIMIT 1
            """, [library.key, library.identity, library.identity, library.key]).isEmpty {
            throw CatalogError(text: "素材库标记与视频指纹不一致。")
        }
        try db.run("""
            INSERT INTO main.library_marks
            SELECT ?,p.id,a.id,p.time,p.label,p.updated_ns,p.deleted FROM scoped_assets a
            CROSS JOIN portable.library_marks p ON p.library_id=? AND p.sha256=a.sha256
            LEFT JOIN main.library_marks m ON m.source_id=? AND m.id=p.id
            WHERE m.id IS NULL OR m.updated_ns<p.updated_ns
            ON CONFLICT(source_id,id) DO UPDATE SET time=excluded.time,label=excluded.label,
            updated_ns=excluded.updated_ns,deleted=excluded.deleted
            WHERE excluded.updated_ns>library_marks.updated_ns AND excluded.asset_id=library_marks.asset_id
            """, [library.key, library.identity, library.key])
        try db.run("""
            UPDATE library_marks AS m SET label=r.new_name,updated_ns=r.updated_ns+1
            FROM library_renames r WHERE r.source_id=? AND m.source_id=r.source_id AND m.deleted=0
            AND m.asset_id IN (SELECT id FROM scoped_assets) AND m.label=r.old_name AND m.updated_ns<r.updated_ns
            """, [library.key])
        try db.run("""
            INSERT INTO library_tags
            SELECT m.source_id,m.label,max(m.updated_ns),0 FROM scoped_assets a
            CROSS JOIN library_marks m ON m.source_id=? AND m.asset_id=a.id AND m.deleted=0 AND m.label NOT IN (?,?)
            WHERE NOT EXISTS (
                SELECT 1 FROM library_tags t WHERE t.source_id=m.source_id AND t.name=m.label AND t.deleted=0)
            GROUP BY m.source_id,m.label ON CONFLICT(source_id,name) DO UPDATE SET
            deleted=0,updated_ns=max(library_tags.updated_ns+1,excluded.updated_ns)
            """, [library.key, .text(ManualMark.coverLabel), .text(ManualMark.favoriteLabel)])
        try db.run("""
            INSERT INTO portable.library_marks
            SELECT ?,m.id,a.sha256,m.time,m.label,m.updated_ns,m.deleted FROM scoped_assets a
            CROSS JOIN main.library_marks m ON m.source_id=? AND m.asset_id=a.id
            LEFT JOIN portable.library_marks p ON p.library_id=? AND p.id=m.id
            WHERE p.id IS NULL OR p.updated_ns<m.updated_ns
            ON CONFLICT(library_id,id) DO UPDATE SET time=excluded.time,label=excluded.label,
            updated_ns=excluded.updated_ns,deleted=excluded.deleted
            WHERE excluded.updated_ns>library_marks.updated_ns AND excluded.sha256=library_marks.sha256
            """, [library.identity, library.key, library.identity])
    }

    private func restoreAnalysis(_ db: CatalogDatabase) throws {
        try db.script("""
            INSERT OR IGNORE INTO visual_assets
              SELECT a.id,p.engine,p.duration FROM portable.scene_assets p JOIN scoped_assets a ON a.sha256=p.sha256;
            INSERT OR IGNORE INTO visual_frames (asset_id,time)
              SELECT a.id,f.time FROM portable.scene_frames f JOIN scoped_assets a ON a.sha256=f.sha256
              JOIN visual_assets v ON v.asset_id=a.id;
            INSERT OR IGNORE INTO visual_labels
              SELECT v.id,f.label,f.score FROM portable.scene_frames f JOIN scoped_assets a ON a.sha256=f.sha256
              JOIN visual_frames v ON v.asset_id=a.id AND v.time=f.time;
            INSERT OR IGNORE INTO embedding_assets
              SELECT DISTINCT v.engine,a.id,v.duration FROM portable.vectors v JOIN scoped_assets a ON a.sha256=v.sha256;
            INSERT OR IGNORE INTO embedding_frames
              SELECT v.engine,a.id,v.time,v.embedding FROM portable.vectors v JOIN scoped_assets a ON a.sha256=v.sha256;
            INSERT OR IGNORE INTO action_assets
              SELECT v.engine,v.action_key,a.id,v.duration FROM portable.action_assets v JOIN scoped_assets a ON a.sha256=v.sha256;
            INSERT OR IGNORE INTO action_windows
              SELECT v.engine,v.action_key,a.id,v.time,v.status FROM portable.action_windows v JOIN scoped_assets a ON a.sha256=v.sha256;
            """)
    }

    private func backupAnalysis(_ db: CatalogDatabase) throws {
        try db.script("""
            INSERT OR IGNORE INTO portable.images SELECT sha256,size_bytes FROM scoped_assets;
            INSERT OR IGNORE INTO portable.scene_assets
              SELECT a.sha256,v.engine,v.duration FROM visual_assets v JOIN scoped_assets a ON a.id=v.asset_id;
            INSERT OR IGNORE INTO portable.scene_frames
              SELECT a.sha256,f.time,l.label,l.score FROM scoped_assets a JOIN visual_frames f ON f.asset_id=a.id
              JOIN visual_labels l ON l.frame_id=f.id;
            INSERT OR IGNORE INTO portable.vectors
              SELECT a.sha256,f.engine,f.time,v.duration,f.embedding FROM scoped_assets a
              JOIN embedding_frames f ON f.asset_id=a.id JOIN embedding_assets v ON v.asset_id=a.id AND v.engine=f.engine;
            INSERT OR IGNORE INTO portable.action_assets
              SELECT a.sha256,v.engine,v.action_key,v.duration FROM scoped_assets a JOIN action_assets v ON v.asset_id=a.id;
            INSERT OR IGNORE INTO portable.action_windows
              SELECT a.sha256,v.engine,v.action_key,v.time,v.status FROM scoped_assets a JOIN action_windows v ON v.asset_id=a.id;
            """)
    }

    // Keep recovery bidirectional when an older backup was replaced or contains newer edits.
    private func backupChanges(_ main: [SQLRow], _ portable: [SQLRow], key: String) -> [SQLRow]? {
        func timestampByKey(_ rows: [SQLRow]) -> [Data: Int64] {
            Dictionary(rows.map { (Data($0.string(key).utf8), $0.integer("updated_ns")) }, uniquingKeysWith: max)
        }
        let local = timestampByKey(main)
        for row in portable {
            guard let updated = local[Data(row.string(key).utf8)], updated >= row.integer("updated_ns") else { return nil }
        }
        let saved = timestampByKey(portable)
        return main.filter { row in saved[Data(row.string(key).utf8)].map { $0 < row.integer("updated_ns") } ?? true }
    }

    private func writeMarkBackup(_ db: CatalogDatabase, _ library: NativeLibrary, directory: String,
                                 asset: Int64) throws -> Bool {
        guard (directory == library.root || directory.hasPrefix(library.root + "/")),
              Self.canonicalDirectory(directory) == directory else { throw Self.unavailable }
        let isRoot = directory == library.root
        let path = directory + "/" + Self.backupName
        let create = !isRoot && !Self.exists(path)
        let identity = library.identity
        let scope = [library.key, .integer(asset)]
        guard let digest = try db.rows("SELECT sha256 FROM assets WHERE id=?", [.integer(asset)]).first?["sha256"] else {
            throw Self.unavailable
        }
        let marks = try db.rows("SELECT id,time,label,updated_ns,deleted FROM library_marks WHERE source_id=? AND asset_id=?", scope)
        let portable = try CatalogDatabase(create ? ":memory:" : path, reuseStatements: true)
        if create { try portable.script(CatalogSchema.portable) }
        else { try validateBackup(portable) }

        let copied = try portable.transaction { () throws -> Bool in
            if isRoot {
                guard try portable.rows("SELECT library_id FROM library_identity").map({ $0.string("library_id") }) == [library.entry.libraryID]
                else { throw Self.unavailable }
            }
            let saved = try portable.rows("SELECT id,updated_ns FROM library_marks WHERE library_id=? AND sha256=?", [identity, digest])
            guard let changes = backupChanges(marks, saved, key: "id") else { return false }
            // Reject IDs already attached to a different asset, including when a backup has no rows for this digest.
            for mark in changes {
                if try !portable.rows("SELECT 1 FROM library_marks WHERE library_id=? AND id=? AND sha256!=?",
                                      [identity] + mark.values("id") + [digest]).isEmpty {
                    throw CatalogError(text: "素材库标记与视频指纹不一致。")
                }
            }
            let tagChanges: [SQLRow]
            let renameChanges: [SQLRow]
            if isRoot {
                let tags = try db.rows("SELECT name,updated_ns,deleted FROM library_tags WHERE source_id=?", [library.key])
                let renames = try db.rows("SELECT old_name,new_name,updated_ns FROM library_renames WHERE source_id=?", [library.key])
                let savedTags = try portable.rows("SELECT name,updated_ns FROM library_tags WHERE library_id=?", [identity])
                let savedRenames = try portable.rows("SELECT old_name,updated_ns FROM library_renames WHERE library_id=?", [identity])
                guard let tagDelta = backupChanges(tags, savedTags, key: "name"),
                      let renameDelta = backupChanges(renames, savedRenames, key: "old_name") else { return false }
                tagChanges = tagDelta
                renameChanges = renameDelta
            } else {
                tagChanges = []
                renameChanges = []
            }
            // A restored mark can predate a rename or its entry in the tag library.
            guard try db.rows("""
                SELECT 1 FROM library_marks m WHERE m.source_id=? AND m.asset_id=? AND m.deleted=0
                AND (EXISTS (SELECT 1 FROM library_renames r WHERE r.source_id=m.source_id
                    AND r.old_name=m.label AND m.updated_ns<r.updated_ns)
                OR (m.label NOT IN (?,?) AND NOT EXISTS (SELECT 1 FROM library_tags t
                    WHERE t.source_id=m.source_id AND t.name=m.label AND t.deleted=0))) LIMIT 1
                """, scope + [.text(ManualMark.coverLabel), .text(ManualMark.favoriteLabel)]).isEmpty else { return false }

            for tag in tagChanges {
                try portable.run("""
                    INSERT INTO library_tags VALUES (?,?,?,?) ON CONFLICT(library_id,name) DO UPDATE SET
                    updated_ns=excluded.updated_ns,deleted=excluded.deleted
                    """, [identity] + tag.values("name", "updated_ns", "deleted"))
            }
            for rename in renameChanges {
                try portable.run("""
                    INSERT INTO library_renames VALUES (?,?,?,?) ON CONFLICT(library_id,old_name) DO UPDATE SET
                    new_name=excluded.new_name,updated_ns=excluded.updated_ns
                    """, [identity] + rename.values("old_name", "new_name", "updated_ns"))
            }
            for mark in changes {
                try portable.run("""
                    INSERT INTO library_marks VALUES (?,?,?,?,?,?,?) ON CONFLICT(library_id,id) DO UPDATE SET
                    time=excluded.time,label=excluded.label,updated_ns=excluded.updated_ns,deleted=excluded.deleted
                    """, [identity] + mark.values("id") + [digest] + mark.values("time", "label", "updated_ns", "deleted"))
            }
            return true
        }
        if create && copied { try portable.publish(to: path) }
        return copied
    }

    func backupMarks(_ db: CatalogDatabase, _ library: NativeLibrary, asset: Int64) -> (warning: String?, reconciled: Bool) {
        var failure: Error?
        var children: [Data: String] = [:]
        do {
            let rows = try db.rows("SELECT relative_path FROM locations WHERE source_id=? AND asset_id=? AND last_state='present'",
                                   [library.key, .integer(asset)])
            for row in rows {
                do {
                    let path = try Self.safePath(library.root, row.string("relative_path"))
                    let directory = (path as NSString).deletingLastPathComponent
                    if directory != library.root { children[Data(directory.utf8)] = directory }
                } catch { failure = error }
            }
        } catch { failure = error }
        let directories = [library.root] + children.values.sorted()
        var lastReconciled: Int?
        for (index, directory) in directories.enumerated() {
            do {
                let reconciled = try writer {
                    if try writeMarkBackup(db, library, directory: directory, asset: asset) { return false }
                    try mergeBackup(library, directory: directory, asset: asset, marksOnly: true)
                    return true
                }
                if reconciled { lastReconciled = index }
            } catch { failure = failure ?? error }
        }
        if let lastReconciled {
            // Copies written before a later import still contain the previous revision.
            for directory in directories.prefix(lastReconciled) {
                do {
                    try writer {
                        guard try writeMarkBackup(db, library, directory: directory, asset: asset) else {
                            throw CatalogError(text: "备份在保存期间发生了变化。")
                        }
                    }
                } catch { failure = failure ?? error }
            }
        }
        let warning = failure.map { "标记已保存在素材库，部分附加备份未更新。\($0.localizedDescription)" }
        return (warning, lastReconciled != nil)
    }
}
