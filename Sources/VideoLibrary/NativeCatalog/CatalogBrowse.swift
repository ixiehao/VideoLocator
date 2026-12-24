import Darwin
import Foundation

extension NativeCatalog {
    static let locationColumns = "device,inode,modified_ns,changed_ns"
    private static let pageSize = 100

    // Changed files appear immediately using pending metadata. Each pending
    // row masks only its own previous location until its digest is committed.
    static let visible = """
        WITH visible AS (
            SELECT l.source_id,l.asset_id,l.relative_path,l.search_path,l.device,l.inode,
                   l.modified_ns,l.changed_ns,a.size_bytes
            FROM locations l JOIN assets a ON a.id=l.asset_id
            WHERE l.last_state='present' AND NOT EXISTS (
                SELECT 1 FROM pending_locations p WHERE p.source_id=l.source_id AND p.relative_path=l.relative_path)
            UNION ALL
            SELECT source_id,-id,relative_path,search_path,device,inode,modified_ns,changed_ns,size_bytes
            FROM pending_locations
        )
        """

    private struct ModelIndex {
        let engine: String
        let embeds: Bool
        let refreshesLongVideos: Bool

        var join: String {
            guard embeds else { return "LEFT JOIN visual_assets v ON v.asset_id=l.asset_id AND v.engine=?" }
            return """
                LEFT JOIN embedding_assets v ON v.asset_id=l.asset_id AND v.engine=coalesce(
                    (SELECT engine FROM embedding_assets newer WHERE newer.asset_id=l.asset_id AND newer.engine=?), ?)
                """
        }

        var bindings: [SQLValue] {
            embeds ? [.text(engine + "-shots-v2"), .text(engine)] : [.text(engine)]
        }
    }

    private func modelIndex() -> ModelIndex {
        let directory = control + "/Components"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: directory + "/active.json")),
           let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           state["enabled"] as? Bool ?? true,
           let id = state["id"] as? String,
           id.range(of: #"^(siglip2-base|custom-[0-9a-f]{64})$"#, options: .regularExpression) != nil,
           let data = try? Data(contentsOf: URL(fileURLWithPath: directory + "/Models/" + id + "/profile.json")),
           let profile = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let engine = profile["engine"] as? String {
            return ModelIndex(engine: engine, embeds: true, refreshesLongVideos: profile["kind"] as? String == "siglip2")
        }
        return ModelIndex(engine: "apple-vision-scenes-v2", embeds: false, refreshesLongVideos: false)
    }

    func browse(_ args: CatalogArguments, progress: ((String) -> Void)? = nil,
                check: () throws -> Void = {}) throws -> [String: Any] {
        let requested = args.option("--source")
        let registered = try entries()
        let list = requested == nil && progress != nil ? registered.sorted { $0.root < $1.root } : registered
        func publish(_ prefix: String, _ snapshot: Any) {
            guard let progress, let data = try? JSONSerialization.data(withJSONObject: snapshot) else { return }
            progress(prefix + String(decoding: data, as: UTF8.self))
        }
        // Open the selected disk first. Other libraries usually use cached
        // counts and never contend with its active background scan.
        let entry = requested.flatMap { id in list.first { $0.id == id } }
        let selectedOnly = requested != nil && args.flags.contains("--selected-page-only")
        var info = stat()
        let lease = selectedOnly && entry.map({ stat($0.root, &info) == 0 }) == true
            ? diskReads.beginPreview(on: info.st_dev) : nil
        defer { diskReads.endPreview(lease) }
        try check()
        let current = entry.flatMap { try? openLibraryDatabase($0) }
            ?? (requested == nil ? list.lazy.compactMap { try? self.openLibraryDatabase($0) }.first : nil)
        try check()
        var result: [String: Any] = ["total": 0, "page": 0, "page_size": Self.pageSize, "videos": [], "indexed_assets": 0]
        var currentSummary: [String: Any]?
        if let (library, db) = current {
            let page = try queryPage(args, library, db: db, check: check)
            result = page.result
            currentSummary = page.summary
            saveSummary(library.entry.id, page.summary)
            if progress != nil {
                var first = page.result
                first["sources"] = [page.summary]
                publish(CatalogBrowseProgress.firstPage, first)
            }
        }
        if selectedOnly {
            result["sources"] = currentSummary.map { [$0] } ?? []
            return result
        }
        var sources: [[String: Any]] = []
        func append(_ summary: [String: Any]) {
            sources.append(summary)
            if sources.count.isMultiple(of: 4) {
                publish(CatalogBrowseProgress.sources, sources)
            }
        }
        for item in list {
            try check()
            if item.id == current?.0.entry.id, let currentSummary {
                append(currentSummary)
                continue
            }
            if item.id == requested && current == nil { continue }
            if let cached = cachedSummary(item.id) {
                guard Self.canonicalDirectory(item.root) == item.root,
                      Self.exists(item.root + "/" + Self.catalogName) else {
                    forgetSummary(item.id)
                    continue
                }
                append(cached)
                continue
            }
            guard let (library, db) = try? openLibraryDatabase(item) else { continue }
            let summary = try? sourceSummary(library, db: db)
            if let summary { append(summary); saveSummary(item.id, summary) }
        }
        result["sources"] = sources.sorted { ($0["root"] as? String ?? "") < ($1["root"] as? String ?? "") }
        return result
    }

    func sourceSummary(_ library: NativeLibrary, db existing: CatalogDatabase? = nil) throws -> [String: Any] {
        let db = try existing ?? CatalogDatabase(library.path, readOnly: true)
        let model = modelIndex()
        return summary(try counts(in: db, library: library, model: model), for: library)
    }

    private func counts(in db: CatalogDatabase, library: NativeLibrary, model: ModelIndex) throws -> SQLRow {
        let refresh = model.refreshesLongVideos ? "count(CASE WHEN v.engine=? AND v.duration>480 THEN 1 END)" : "0"
        let refreshBinding: [SQLValue] = model.refreshesLongVideos ? [.text(model.engine)] : []
        return try db.rows(Self.visible + """
            SELECT count(*) AS total,count(v.asset_id) AS indexed_count,count(DISTINCT v.asset_id) AS indexed_assets,
                   \(refresh) AS picture_upgrade_count
            FROM visible l \(model.join)
            WHERE l.source_id=?
            """, refreshBinding + model.bindings + [library.key]).first ?? [:]
    }

    private func summary(_ counts: SQLRow, for library: NativeLibrary) -> [String: Any] {
        ["id": library.entry.id, "root": library.root, "count": counts.integer("total"),
         "indexed_count": counts.integer("indexed_count"), "picture_upgrade_count": counts.integer("picture_upgrade_count")]
    }

    private func queryPage(_ args: CatalogArguments, _ library: NativeLibrary,
                           db: CatalogDatabase, check: () throws -> Void) throws -> (result: [String: Any], summary: [String: Any]) {
        try db.registerFileSort()
        let sort = LibraryFileSort(field: args.options["--sort"].flatMap(LibraryFileSort.Field.init(rawValue:)) ?? .name,
                                   descending: args.flags.contains("--descending"))
        let name = "vl_path_component(l.relative_path,0) COLLATE vl_finder"
        let primary: String
        switch sort.field {
        case .name: primary = name
        case .modified: primary = "l.modified_ns"
        case .size: primary = "l.size_bytes"
        case .folder: primary = "vl_path_component(l.relative_path,1) COLLATE vl_finder"
        }
        let direction = sort.descending ? "DESC" : "ASC"
        let secondary = sort.field == .name ? "" : "\(name) ASC,"
        // The byte-exact path breaks ties between identical basenames and
        // localized equivalents, including paths on case-sensitive disks.
        let order = "\(primary) \(direction),\(secondary)l.relative_path COLLATE BINARY ASC"
        return try db.transaction(write: false) {
            let model = modelIndex()
            let needle = Self.normalize(args[0].trimmingCharacters(in: .whitespacesAndNewlines))
            let marks = args.command == "mark-search"
            let favorite = SQLValue.text(ManualMark.favoriteLabel)
            let favoritesOnly = args.flags.contains("--favorites")
            let favoriteFilter = favoritesOnly ? """
                 AND EXISTS (SELECT 1 FROM library_marks f WHERE f.source_id=l.source_id AND f.asset_id=l.asset_id
                    AND f.deleted=0 AND f.label=?)
                """ : ""
            let favoriteBinding = favoritesOnly ? [favorite] : []
            let days = min(36_500, args.option("--days") ?? 0)
            let cutoff = days > 0 ? Int64(Date().timeIntervalSince1970 * 1e9) - days * 86_400_000_000_000 : 0
            let hasFilters = marks || !needle.isEmpty || cutoff > 0 || args.flags.contains("--indexed") || favoritesOnly
            let markMatch = args.flags.contains("--exact") ? "vl_fold(m.label)=?" : "instr(vl_fold(m.label),?)>0"
            let filter = marks
                ? """
                AND EXISTS (SELECT 1 FROM library_marks m WHERE m.source_id=l.source_id
                    AND m.asset_id=l.asset_id AND m.deleted=0 AND m.label!=? AND \(markMatch))
                """
                : (needle.isEmpty ? "" : "AND instr(l.search_path,?)>0")
                    + (cutoff > 0 ? " AND l.modified_ns>=?" : "")
                    + (args.flags.contains("--indexed") ? " AND v.asset_id IS NOT NULL" : "")
            let from = """
                FROM visible l \(model.join)
                WHERE l.source_id=? \(filter) \(favoriteFilter)
                """
            let filters: [SQLValue] = model.bindings + [library.key]
                + (marks ? [favorite, .text(needle)]
                    : (needle.isEmpty ? [] : [.text(needle)]) + (cutoff > 0 ? [.integer(cutoff)] : []))
                + favoriteBinding
            let libraryCounts = try counts(in: db, library: library, model: model)
            try check()
            let count = hasFilters
                ? try db.rows(Self.visible + " SELECT count(*) AS count " + from, filters).first?.integer("count") ?? 0
                : libraryCounts.integer("total")
            let page = max(0, min(args.option("--page") ?? 0, (count - 1) / Int64(Self.pageSize)))
            let rows = try db.rows(Self.visible + """
                SELECT l.*, v.asset_id IS NOT NULL AS is_indexed,v.duration
                \(from) ORDER BY \(order) LIMIT ? OFFSET ?
                """, filters + [.integer(Int64(Self.pageSize)), .integer(page * Int64(Self.pageSize))])
            try check()
            let volume = try hasFileObservations(db) ? observationVolume(library.root) : nil
            let observations = try volume.map {
                try fileObservations(db, library: library, volume: $0,
                                     paths: rows.filter { $0.integer("asset_id") > 0 }.map { $0.string("relative_path") })
            } ?? [:]
            let assetIDs = Array(Set(rows.map { $0.integer("asset_id") }.filter { $0 > 0 }))
            let marksByAsset: [Int64: [SQLRow]]
            if assetIDs.isEmpty { marksByAsset = [:] }
            else {
                let slots = assetIDs.map { _ in "?" }.joined(separator: ",")
                let records = try db.rows("""
                    SELECT asset_id,id,time,label,updated_ns FROM library_marks WHERE source_id=? AND deleted=0
                    AND asset_id IN (\(slots)) ORDER BY time,id
                    """, [library.key] + assetIDs.map(SQLValue.integer))
                marksByAsset = Dictionary(grouping: records, by: { $0.integer("asset_id") })
            }
            var result: [String: Any] = ["total": count, "page": page, "page_size": Self.pageSize]
            result["videos"] = rows.map { row -> [String: Any] in
                let file = observations[Data(row.string("relative_path").utf8)].flatMap { observation in
                    volume.map { $0.present(observation.stamp, in: row) }
                } ?? row
                var video = videoJSON(file, library)
                let annotations = marksByAsset[row.integer("asset_id")] ?? []
                let tagged = annotations.filter { $0.string("label") != ManualMark.favoriteLabel }
                if tagged.count < annotations.count { video["favorite"] = true }
                video["manual_marks"] = tagged.map(\.json)
                if marks {
                    let exact = args.flags.contains("--exact")
                    let times = Set(tagged.filter {
                        let label = Self.normalize($0.string("label"))
                        return exact ? label == needle : label.contains(needle)
                    }.compactMap { $0["time"]?.json as? Double }).sorted()
                    video["hit_times"] = times
                    video["hit_time"] = times.first
                }
                return video
            }
            result["indexed_assets"] = libraryCounts.integer("indexed_assets")
            if marks {
                result["matched_frames"] = try db.rows(Self.visible + """
                    SELECT count(*) AS count FROM visible l JOIN library_marks m ON m.asset_id=l.asset_id AND m.source_id=l.source_id
                    WHERE l.source_id=? AND m.deleted=0 AND m.label!=? AND \(markMatch) \(favoriteFilter)
                    """, [library.key, favorite, .text(needle)] + favoriteBinding).first?.integer("count") ?? 0
            }
            return (result, summary(libraryCounts, for: library))
        }
    }

    func videoJSON(_ row: SQLRow, _ library: NativeLibrary) -> [String: Any] {
        var value = row.json
        value["source_id"] = library.entry.id
        value["folder"] = library.root
        value["inode"] = UInt64(bitPattern: row.integer("inode"))
        value["is_indexed"] = row.integer("is_indexed") != 0
        return value
    }

    func indexedVideo(_ db: CatalogDatabase, _ library: NativeLibrary, relative: String, asset: Int64? = nil) throws -> SQLRow {
        let match = asset == nil ? "" : "AND l.asset_id=?"
        guard let row = try db.rows(Self.visible + """
            SELECT l.*,a.sha256 FROM visible l LEFT JOIN assets a ON a.id=l.asset_id
            WHERE l.source_id=? AND l.relative_path=? \(match)
            """, [library.key, .text(relative)] + (asset.map { [.integer($0)] } ?? [])).first else {
            throw CatalogError(text: "视频索引已变更，请重新选择。")
        }
        return row
    }
}
