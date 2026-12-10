import Foundation

struct AutoTagWrite: Codable {
    struct Mark: Codable {
        let asset: Int64
        let relativePath: String
        let label: String
        let time: Double
    }

    let libraryID: String
    let marks: [Mark]
}

struct AutoTagBatch: Decodable {
    let prefix: String?
    let count: Int
    let skipped: Int?
    let warning: String?
    let libraryId: String?
    let volume: AutoTagVolume?

    // UUIDv8 reserves an application marker and sorts batches by their original
    // timestamp. The ID survives the existing portable backups and mark moves.
    static let pattern = "????????-????-8a17-bade-????????????"
    static let namespace = "-8a17-bade-"
    static let prefixLength = 24

    static func newPrefix(after previous: String?) -> String {
        let last = previous.flatMap { UInt64($0.prefix(13).filter { $0 != "-" }, radix: 16) } ?? 0
        let milliseconds = max(UInt64(NativeCatalog.timestamp / 1_000_000), last + 1)
        let digits = String(format: "%012llx", milliseconds)
        return digits.prefix(8) + "-" + digits.suffix(4) + namespace
    }
}

struct AutoTagVolume: Codable {
    let libraryId: String
    let root: String
    let device: Int64
    let keys: [String]
    let known: Bool
}

struct AutoTagVolumeBridge {
    let root: String
    let physicalKey: String
    let device: Int64
    let legacyKey: String
}

extension NativeCatalog {
    func routeAutoTags(_ args: CatalogArguments, _ library: NativeLibrary, input: Data?,
                       progress: (@Sendable (String) -> Void)?,
                       cancelled: () throws -> Void) throws -> [String: Any] {
        if args.command == "auto-tag-history" {
            let db = try CatalogDatabase(library.path, readOnly: true)
            let prefix = try latestAutoTagPrefix(db, library, active: true)
            var result: [String: Any] = ["count": 0, "library_id": library.entry.libraryID]
            if let prefix {
                result["prefix"] = prefix
                result["count"] = try db.rows("""
                    SELECT count(*) AS count FROM library_marks WHERE source_id=? AND deleted=0 AND id GLOB ?
                    """, [library.key, .text(prefix + "????????????")]).first?.integer("count") ?? 0
            }
            if args.flags.contains("--verify-volume"),
               let volume = try autoTagVolume(library, db: db, verifyLegacy: true, progress: progress,
                                              cancelled: cancelled) {
                // Use the same disk identity and known-volume policy as preview
                // and mark confirmation. Python rechecks the file metadata.
                result["volume"] = [
                    "library_id": library.entry.libraryID, "root": library.root,
                    "device": volume.device, "keys": volume.readableKeys,
                    "known": try knownVolume(db, library.root, observation: volume)
                ] as [String: Any]
            }
            return result
        }
        let db = try CatalogDatabase(library.path, reuseStatements: true)
        var changedAssets = Set<Int64>()
        var result: [String: Any] = [:]
        if args.command == "auto-tag-confirm" {
            guard let input else { throw CatalogError(text: "请选择要添加的标签。") }
            let request = try JSONDecoder().decode(AutoTagWrite.self, from: input)
            guard request.libraryID == library.entry.libraryID else { throw Self.unavailable }
            guard !request.marks.isEmpty, request.marks.count <= 10_000 else {
                throw CatalogError(text: "请分批确认，每次最多添加 10,000 条标签建议。")
            }
            let volume = try autoTagVolume(library, db: db, verifyLegacy: false, cancelled: cancelled)
            result = try writer {
                try db.transaction {
                    let learned = try db.rows("""
                        SELECT label FROM library_marks m WHERE source_id=? AND deleted=0
                        AND label NOT IN (?,?) AND id NOT GLOB ?
                        AND EXISTS (SELECT 1 FROM locations l WHERE l.source_id=m.source_id
                            AND l.asset_id=m.asset_id AND l.last_state='present')
                        GROUP BY label HAVING count(DISTINCT asset_id)>=2
                        """, [library.key, .text(ManualMark.coverLabel), .text(ManualMark.favoriteLabel),
                              .text(AutoTagBatch.pattern)])
                    let names = Set(learned.map { $0.string("label") })
                    let prefix = AutoTagBatch.newPrefix(after: try latestAutoTagPrefix(db, library, active: false))
                    var added = 0
                    for group in Dictionary(grouping: request.marks, by: \.asset).values {
                        guard let sample = group.first, sample.asset > 0,
                              try !hasOrdinaryMark(db, library, asset: sample.asset) else { continue }
                        let asset = sample.asset
                        let recognized: Bool
                        do {
                            let row = try indexedVideo(db, library, relative: sample.relativePath, asset: asset)
                            try validateIndexedFile(row, library, in: db, verifiedVolume: volume)
                            recognized = true
                        } catch is CatalogError { recognized = false }
                        catch is CocoaError { recognized = false }
                        catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
                            recognized = false
                        }
                        guard recognized else { continue }

                        var addedLabels = Set<String>()
                        for mark in group where mark.relativePath == sample.relativePath && names.contains(mark.label)
                            && mark.time.isFinite && (0...1e12).contains(mark.time) {
                            guard addedLabels.insert(mark.label).inserted else { continue }
                            let suffix = UUID().uuidString.suffix(12).lowercased()
                            try db.run("INSERT INTO library_marks VALUES (?,?,?,?,?,?,0)",
                                       [library.key, .text(prefix + suffix), .integer(asset),
                                        .real(mark.time), .text(mark.label), .integer(Self.timestamp)])
                            added += 1
                            changedAssets.insert(asset)
                        }
                    }
                    var response: [String: Any] = ["count": added, "skipped": request.marks.count - added]
                    if added > 0 { response["prefix"] = prefix }
                    return response
                }
            }
        } else {
            guard args[2] == library.entry.libraryID else { throw Self.unavailable }
            let prefix = args[1]
            result = try writer {
                try db.transaction {
                    guard try latestAutoTagPrefix(db, library, active: true) == prefix else {
                        throw CatalogError(text: "最近一批标签已变化，请刷新后重试。")
                    }
                    let filter = "source_id=? AND deleted=0 AND id GLOB ?"
                    let values: [SQLValue] = [library.key, .text(prefix + "????????????")]
                    changedAssets = Set(try db.rows("SELECT DISTINCT asset_id FROM library_marks WHERE " + filter, values)
                        .map { $0.integer("asset_id") })
                    let deleted = try db.run("""
                        UPDATE library_marks SET deleted=1,label='',updated_ns=max(updated_ns+1,?) WHERE
                        """ + " " + filter, [.integer(Self.timestamp)] + values)
                    return ["count": deleted]
                }
            }
        }

        for asset in changedAssets.sorted() {
            if let warning = backupMarks(db, library, asset: asset).warning {
                result["warning"] = result["warning"] ?? warning
            }
        }
        return result
    }

    private func autoTagVolume(_ library: NativeLibrary, db: CatalogDatabase, verifyLegacy: Bool,
                               progress: (@Sendable (String) -> Void)? = nil,
                               cancelled: () throws -> Void) throws -> CatalogVolumeObservation? {
        guard var current = observationVolume(library.root) else { return nil }
        if let prior = autoTagVolumeBridge(for: library),
           prior.root == library.root, prior.physicalKey == current.key, prior.device == current.device {
            current.legacyKey = prior.legacyKey
            return current
        }
        guard verifyLegacy, current.hasPhysicalIdentity, try !knownVolume(db, library.root, observation: current),
              try hasFileObservations(db), try fileObservations(db, library: library, volume: current).isEmpty,
              let driver = current.key.split(separator: ":").first else { return current }
        let compatible = try db.rows("""
            SELECT DISTINCT volume_key FROM file_observations WHERE source_id=? AND platform='macos'
            """, [library.key]).map { $0.string("volume_key") }.filter { key in
                let parts = key.split(separator: ":")
                return parts.count == 2 && parts[0] == driver && UUID(uuidString: String(parts[1])) != nil
            }
        guard compatible.count == 1, let legacy = compatible.first,
              try verifyAutoTagVolume(library, db: db, volume: current, legacy: legacy,
                                      progress: progress, cancelled: cancelled)
        else { return current }
        saveAutoTagVolumeBridge(.init(root: library.root, physicalKey: current.key, device: current.device,
                                      legacyKey: legacy), for: library)
        current.legacyKey = legacy
        return current
    }

    private func verifyAutoTagVolume(_ library: NativeLibrary, db: CatalogDatabase, volume: CatalogVolumeObservation,
                                     legacy: String, progress: (@Sendable (String) -> Void)?,
                                     cancelled: () throws -> Void) throws -> Bool {
        // Legacy FUSE mount UUIDs can change. Bind the old observations only
        // after two distinct complete fingerprints agree on the current disk.
        // Each file used later still has to match its observed stamp.
        let candidates = try db.rows("""
            SELECT o.relative_path,o.sha256,o.size_bytes,o.device,o.inode,o.modified_ns,o.changed_ns
            FROM file_observations o JOIN locations l ON l.source_id=o.source_id AND l.relative_path=o.relative_path
            JOIN assets a ON a.id=l.asset_id AND a.sha256=o.sha256 AND a.size_bytes=o.size_bytes
            WHERE o.source_id=? AND o.platform='macos' AND o.volume_key=? AND l.last_state='present'
            ORDER BY o.size_bytes,o.relative_path
            """, [library.key, .text(legacy)])
        var witnesses: [(path: String, stamp: VideoFileStamp, digest: String)] = []
        var digests = Set<String>()
        for row in candidates {
            try cancelled()
            let digest = row.string("sha256")
            guard !digests.contains(digest),
                  let path = try? Self.safePath(library.root, row.string("relative_path")),
                  let stamp = try? VideoFileStamp.read(path),
                  volume.matches(VideoFileStamp(row), stamp) else { continue }
            digests.insert(digest)
            witnesses.append((path, stamp, digest))
            if witnesses.count == 2 { break }
        }
        guard witnesses.count == 2 else { return false }

        for (index, witness) in witnesses.enumerated() {
            let number = index + 1
            progress?("AUTO_TAG_PROGRESS volume \(number) 0")
            var lastPercent = 0
            let onRead = progress.map { send in
                { (bytes: Int64) in
                    let percent = 10 * Int(10 * Double(bytes) / Double(witness.stamp.size))
                    if percent > lastPercent {
                        lastPercent = percent
                        send("AUTO_TAG_PROGRESS volume \(number) \(percent)")
                    }
                }
            }
            do {
                guard try Self.fingerprint(witness.path, stamp: witness.stamp, check: cancelled, onRead: onRead) == witness.digest
                else { return false }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return false
            }
        }
        try cancelled()
        // Detect a second remount while reading the verification files.
        let present = observationVolume(library.root)
        return present?.key == volume.key && present?.device == volume.device && present?.legacyKey == volume.legacyKey
    }

    private func latestAutoTagPrefix(_ db: CatalogDatabase, _ library: NativeLibrary, active: Bool) throws -> String? {
        let latest = try db.rows("""
            SELECT id FROM library_marks WHERE source_id=? AND id GLOB ? \(active ? "AND deleted=0" : "")
            ORDER BY id DESC LIMIT 1
            """, [library.key, .text(AutoTagBatch.pattern)]).first
        return latest.map { String($0.string("id").prefix(AutoTagBatch.prefixLength)) }
    }

    private func hasOrdinaryMark(_ db: CatalogDatabase, _ library: NativeLibrary, asset: Int64) throws -> Bool {
        try !db.rows("""
            SELECT 1 FROM library_marks WHERE source_id=? AND asset_id=? AND deleted=0 AND label NOT IN (?,?) LIMIT 1
            """, [library.key, .integer(asset), .text(ManualMark.coverLabel), .text(ManualMark.favoriteLabel)]).isEmpty
    }
}
