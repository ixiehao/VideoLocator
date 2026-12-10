import Darwin
import Foundation

struct TagArchive: Codable {
    private static let archiveFormat = "videolocator-tags"
    private static let supportedVersion = 1
    let format: String
    let version: Int
    let tags: [String]

    init(tags: [String]) {
        format = Self.archiveFormat
        version = Self.supportedVersion
        self.tags = tags
    }

    var isSupported: Bool { format == Self.archiveFormat && version == Self.supportedVersion && tags.count <= 10_000 }
}

extension NativeCatalog {
    func tags(_ db: CatalogDatabase, _ library: NativeLibrary) throws -> [String] {
        // SQLite compares stored text bytes. Older catalogs may contain
        // several Unicode spellings of the same label.
        var seen = Set<String>()
        return try storedTagNames(db, library).filter { seen.insert($0).inserted }
    }

    private func storedTagNames(_ db: CatalogDatabase, _ library: NativeLibrary) throws -> [String] {
        let labels: [SQLValue] = [.text(ManualMark.coverLabel), .text(ManualMark.favoriteLabel)]
        return try db.rows("""
            SELECT name FROM library_tags WHERE source_id=? AND deleted=0 AND name NOT IN (?,?)
            UNION SELECT label FROM library_marks WHERE source_id=? AND deleted=0 AND label NOT IN (?,?)
            ORDER BY 1 COLLATE NOCASE, 1 COLLATE BINARY
            """, [library.key] + labels + [library.key] + labels)
            .map { $0.string("name") }
    }

    private func normalizedLabel(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !name.isEmpty, name.unicodeScalars.count <= 80,
              !name.unicodeScalars.contains(where: { $0.value < 32 }) else {
            throw CatalogError(text: "请输入 1 至 80 个字符的标签，不能包含换行。")
        }
        return name
    }

    static var timestamp: Int64 { Int64(Date().timeIntervalSince1970 * 1e9) }

    private func insertTag(_ db: CatalogDatabase, _ library: NativeLibrary, _ name: String, at: Int64) throws {
        try db.run("DELETE FROM library_renames WHERE source_id=? AND old_name=?", [library.key, .text(name)])
        try db.run("""
            INSERT INTO library_tags VALUES (?,?,?,0) ON CONFLICT(source_id,name) DO UPDATE SET
            updated_ns=max(library_tags.updated_ns+1,excluded.updated_ns),deleted=0
            """, [library.key, .text(name), .integer(at)])
    }

    func addTag(_ db: CatalogDatabase, _ library: NativeLibrary, _ label: String) throws -> String {
        let name = try normalizedLabel(label)
        var known: [String: String]?
        return try resolveTag(db, library, name, known: &known).name
    }

    private func resolveTag(_ db: CatalogDatabase, _ library: NativeLibrary, _ name: String,
                            known: inout [String: String]?) throws -> (name: String, inserted: Bool) {
        if name == ManualMark.coverLabel { return (name, false) }
        if known == nil {
            known = Dictionary(try tags(db, library).map { (Self.normalize($0), $0) },
                               uniquingKeysWith: { first, _ in first })
        }
        let key = Self.normalize(name)
        if let match = known?[key] { return (match, false) }
        try insertTag(db, library, name, at: Self.timestamp)
        known?[key] = name
        return (name, true)
    }

    private func markTransaction<T>(_ db: CatalogDatabase, _ perform: () throws -> T) throws -> T {
        try writer { try db.transaction(perform) }
    }

    private func addMissingTags(_ db: CatalogDatabase, _ library: NativeLibrary, _ names: [String]) throws -> [String: Any] {
        try markTransaction(db) {
            var known: [String: String]?
            var copied = 0
            for label in names {
                let name = try normalizedLabel(label)
                if try resolveTag(db, library, name, known: &known).inserted {
                    copied += 1
                }
            }
            return ["saved": true, "copied": copied, "skipped": names.count - copied]
        }
    }

    func copyTags(_ args: CatalogArguments) throws -> [String: Any] {
        let source = try args.id(0), target = try args.id(1)
        guard source != target, let origin = try library(source), let destination = try library(target) else {
            throw CatalogError(text: "请选择不同的目标素材库。")
        }
        let requested = Set(args.values.dropFirst(2))
        let names = try tags(CatalogDatabase(origin.path, readOnly: true), origin)
        guard requested.isSubset(of: names) else { throw CatalogError(text: "部分标签已变化，请刷新后重试。") }
        try syncRoot(destination)
        let result = try addMissingTags(CatalogDatabase(destination.path), destination,
                                        requested.isEmpty ? names : names.filter(requested.contains))
        return (result["copied"] as? Int ?? 0) > 0 ? withTagBackup(result, destination) : result
    }

    private func readArchive(_ path: String) throws -> [String] {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let maximum = 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximum,
              let data = try file.read(upToCount: maximum + 1), data.count <= maximum else {
            throw CatalogError(text: "请选择不超过 1 MiB 的普通 JSON 标签文件。")
        }
        let archive = try JSONDecoder().decode(TagArchive.self, from: data)
        guard archive.isSupported else {
            throw CatalogError(text: "标签文件格式或版本不受支持。")
        }
        var unique: Set<String> = []
        return try archive.tags.map(normalizedLabel).filter { unique.insert(Self.normalize($0)).inserted }
    }

    private func withTagBackup(_ result: [String: Any], _ library: NativeLibrary) -> [String: Any] {
        do { try syncRoot(library); return result }
        catch { return result.merging(["warning": "标签已保存在素材库，附加备份未更新。"]) { old, _ in old } }
    }

    func routeMarks(_ args: CatalogArguments, _ library: NativeLibrary, input: Data?) throws -> [String: Any] {
        let read = ["tag-list", "mark-list"].contains(args.command)
        let db = try CatalogDatabase(library.path, readOnly: read)
        switch args.command {
        case "tag-list":
            let names = try tags(db, library)
            let counts = try db.rows("""
                SELECT label,count(*) AS total FROM library_marks WHERE source_id=? AND deleted=0 GROUP BY label
                """, [library.key])
            let values = Dictionary(counts.map { ($0.string("label"), $0.integer("total")) }, uniquingKeysWith: +)
            return ["tags": names, "mark_counts": Dictionary(uniqueKeysWithValues: names.map { ($0, values[$0] ?? 0) })]
        case "mark-list":
            let asset = try args.id(1)
            return ["marks": try marks(for: asset, in: db, library: library)]
        case "set-favorite":
            let asset = try args.id(1)
            guard asset > 0 else { throw CatalogError(text: "请等待视频完成文件索引。") }
            let keep = args.flags.contains("--favorite")
            let device = prioritizeMarkWrite(in: library)
            defer { if let device { diskReads.end(on: device) } }
            try markTransaction(db) {
                let row = try indexedVideo(db, library, relative: args[2], asset: asset)
                try validateIndexedFile(row, library, in: db)
                let id = "videolocator-favorite-" + row.string("sha256")
                try db.run("""
                    INSERT INTO library_marks VALUES (?,?,?,0,?,?,?)
                    ON CONFLICT(source_id,id) DO UPDATE SET deleted=excluded.deleted,label=excluded.label,
                    updated_ns=max(library_marks.updated_ns+1,excluded.updated_ns)
                    WHERE library_marks.asset_id=excluded.asset_id
                      AND (library_marks.deleted!=excluded.deleted OR library_marks.label!=excluded.label)
                    """, [library.key, .text(id), .integer(asset), .text(ManualMark.favoriteLabel),
                          .integer(Self.timestamp), .integer(keep ? 0 : 1)])
            }
            var result: [String: Any] = ["favorite": keep]
            let backup = backupMarks(db, library, asset: asset)
            if backup.reconciled,
               let state = try? db.rows("SELECT 1 FROM library_marks WHERE source_id=? AND asset_id=? AND deleted=0 AND label=? LIMIT 1",
                                        [library.key, .integer(asset), .text(ManualMark.favoriteLabel)]) {
                result["favorite"] = !state.isEmpty
            }
            result["warning"] = backup.warning
            return result
        case "tag-add":
            let label = try normalizedLabel(args[1])
            guard label != ManualMark.coverLabel else { throw CatalogError(text: "请在手动标记区设置封面。") }
            var known: [String: String]?
            let name = try markTransaction(db) { try resolveTag(db, library, label, known: &known).name }
            return withTagBackup(["saved": true, "name": name], library)
        case "tag-delete":
            let name = try normalizedLabel(args[1])
            guard name != ManualMark.coverLabel else { throw CatalogError(text: "「封面」是素材库的内置标签。") }
            try markTransaction(db) {
                let aliases = try storedTagNames(db, library).filter { $0 == name }
                guard !aliases.isEmpty else { throw CatalogError(text: "标签已不存在，请刷新后重试。") }
                for alias in aliases {
                    if try !db.rows("SELECT 1 FROM library_marks WHERE source_id=? AND label=? AND deleted=0 LIMIT 1",
                                    [library.key, .text(alias)]).isEmpty {
                        throw CatalogError(text: "该标签仍被当前素材库的标记使用。")
                    }
                    try db.run("""
                        UPDATE library_tags SET deleted=1,updated_ns=max(updated_ns+1,?) WHERE source_id=? AND name=? AND deleted=0
                        """, [.integer(Self.timestamp), library.key, .text(alias)])
                }
            }
            return withTagBackup(["saved": true], library)
        case "tag-rename":
            let old = try normalizedLabel(args[1]), new = try normalizedLabel(args[2])
            guard old != new else { return ["saved": true] }
            guard old != ManualMark.coverLabel, new != ManualMark.coverLabel else {
                throw CatalogError(text: "「封面」是素材库的内置标签。")
            }
            let assets = try markTransaction(db) { () throws -> Set<Int64> in
                let names = try storedTagNames(db, library)
                let aliases = names.filter { $0 == old }
                guard !aliases.isEmpty, !names.contains(where: { $0 != old && Self.normalize($0) == Self.normalize(new) }) else {
                    throw CatalogError(text: "标签已变化，或新名称已存在。")
                }
                var found = Set<Int64>()
                let time = SQLValue.integer(Self.timestamp)
                try insertTag(db, library, new, at: time.int)
                for alias in aliases {
                    found.formUnion(try db.rows("SELECT DISTINCT asset_id FROM library_marks WHERE source_id=? AND label=? AND deleted=0",
                                                [library.key, .text(alias)]).map { $0.integer("asset_id") })
                    try db.run("UPDATE library_renames SET new_name=?,updated_ns=? WHERE source_id=? AND new_name=?",
                               [.text(new), time, library.key, .text(alias)])
                    try db.run("INSERT OR REPLACE INTO library_renames VALUES (?,?,?,?)", [library.key, .text(alias), .text(new), time])
                    try db.run("UPDATE library_tags SET deleted=1,updated_ns=max(updated_ns+1,?) WHERE source_id=? AND name=?",
                               [time, library.key, .text(alias)])
                    try db.run("UPDATE library_marks SET label=?,updated_ns=max(updated_ns+1,?) WHERE source_id=? AND label=? AND deleted=0",
                               [.text(new), time, library.key, .text(alias)])
                }
                return found
            }
            // The root holds both rename history and current marks. Subfolder
            // copies reconcile that history when the content is rediscovered.
            return withTagBackup(["saved": true, "updated_assets": assets.count], library)
        case "tag-import":
            let names = try readArchive(args[1])
            try syncRoot(library)
            let result = try addMissingTags(db, library, names)
            return (result["copied"] as? Int ?? 0) > 0 ? withTagBackup(result, library) : result
        case "mark-commit":
            guard let input, let asset = args.option("--asset"), asset > 0 else {
                throw CatalogError(text: "影片需先完成文件索引。")
            }
            let drafts = try JSONDecoder().decode([ManualMark].self, from: input)
            let ids = drafts.compactMap { UUID(uuidString: $0.id)?.uuidString.lowercased() }
            guard (1...256).contains(drafts.count), ids.count == drafts.count, Set(ids).count == drafts.count else {
                throw CatalogError(text: "标记编号无效或重复。")
            }
            let device = prioritizeMarkWrite(in: library)
            defer { if let device { diskReads.end(on: device) } }
            var result = try markTransaction(db) { () throws -> [String: Any] in
                let row = try indexedVideo(db, library, relative: args[1], asset: asset)
                try validateIndexedFile(row, library, in: db)
                var known: [String: String]?
                for (draft, id) in zip(drafts, ids) {
                    guard draft.time.isFinite, (0...1e12).contains(draft.time) else {
                        throw CatalogError(text: "标记时间无效。")
                    }
                    if let prior = try db.rows("SELECT asset_id,time FROM library_marks WHERE source_id=? AND id=?", [library.key, .text(id)]).first {
                        guard prior.integer("asset_id") == asset, prior["time"]?.json as? Double == draft.time else {
                            throw CatalogError(text: "标记编号与已有记录不一致。")
                        }
                    } else {
                        let label = try resolveTag(db, library, normalizedLabel(draft.label), known: &known).name
                        let time = Self.timestamp
                        if label == ManualMark.coverLabel {
                            try db.run("""
                                UPDATE library_marks SET deleted=1,label='',updated_ns=max(updated_ns+1,?)
                                WHERE source_id=? AND asset_id=? AND label=? AND deleted=0
                                """, [.integer(time), library.key, .integer(asset), .text(label)])
                        }
                        try db.run("INSERT INTO library_marks VALUES (?,?,?,?,?,?,0)",
                                   [library.key, .text(id), .integer(asset), .real(draft.time), .text(label), .integer(time)])
                    }
                }
                let slots = ids.map { _ in "?" }.joined(separator: ",")
                let committed = try db.rows("""
                    SELECT id,time,label,updated_ns FROM library_marks WHERE source_id=? AND asset_id=? AND deleted=0
                    AND id IN (\(slots)) ORDER BY time,id
                    """, [library.key, .integer(asset)] + ids.map(SQLValue.text))
                var result: [String: Any] = ["marks": committed.map(\.json)]
                if drafts.contains(where: { $0.label.trimmingCharacters(in: .whitespacesAndNewlines) == ManualMark.coverLabel }) {
                    result["current_marks"] = try marks(for: asset, in: db, library: library)
                }
                return result
            }
            let backup = backupMarks(db, library, asset: asset)
            if backup.reconciled, let current = try? marks(for: asset, in: db, library: library) {
                result["current_marks"] = current
            }
            result["warning"] = backup.warning
            return result
        case "mark-delete":
            guard let asset = args.option("--asset"), asset > 0 else { throw Self.unavailable }
            let device = prioritizeMarkWrite(in: library)
            defer { if let device { diskReads.end(on: device) } }
            try markTransaction(db) {
                let row = try indexedVideo(db, library, relative: args[1], asset: asset)
                try validateIndexedFile(row, library, in: db)
                let updated = try db.run("""
                    UPDATE library_marks SET deleted=1,label='',updated_ns=max(updated_ns+1,?)
                    WHERE source_id=? AND asset_id=? AND id=? AND deleted=0
                    """, [.integer(Self.timestamp), library.key, .integer(asset), .text(args[2])])
                guard updated > 0 else { throw CatalogError(text: "标记已不存在，请刷新后重试。") }
            }
            var result: [String: Any] = ["deleted": true]
            result["warning"] = backupMarks(db, library, asset: asset).warning
            return result
        default: throw CatalogError(text: "不支持的素材库操作。")
        }
    }

    private func prioritizeMarkWrite(in library: NativeLibrary) -> Int32? {
        var info = stat()
        guard library.root.hasPrefix("/Volumes/"), lstat(library.root, &info) == 0 else { return nil }
        diskReads.begin(on: info.st_dev)
        return info.st_dev
    }

    private func marks(for asset: Int64, in db: CatalogDatabase, library: NativeLibrary) throws -> [[String: Any]] {
        try db.rows("""
            SELECT id,time,label,updated_ns FROM library_marks
            WHERE source_id=? AND asset_id=? AND deleted=0 AND label!=? ORDER BY time,id
            """, [library.key, .integer(asset), .text(ManualMark.favoriteLabel)]).map(\.json)
    }
}
