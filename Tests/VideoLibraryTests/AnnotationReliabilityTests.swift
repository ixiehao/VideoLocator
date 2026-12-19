import Foundation
import XCTest
import os
@testable import VideoLibrary

final class AnnotationReliabilityTests: XCTestCase {
    private var fixture: String!
    private var root: String!
    private var catalog: NativeCatalog!

    override func setUpWithError() throws {
        fixture = "/private/tmp/vl-annotation-" + UUID().uuidString
        root = fixture + "/素材"
        try FileManager.default.createDirectory(atPath: root + "/one", withIntermediateDirectories: true)
        try Data("isolated annotation fixture".utf8).write(to: URL(fileURLWithPath: root + "/one/sample.mp4"))
        catalog = NativeCatalog(testControl: fixture + "/control")
        _ = try run("init")
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: fixture)
    }

    func testPortableUnicodeAliasesListRenameAndDeleteWithoutLosingMarks() throws {
        let (source, asset) = try scanFixture()
        let composed = "Café"
        let decomposed = composed.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
        let first = draft(composed, 1)
        let second = draft(composed, 2)
        _ = try commit([first, second], source: source, asset: asset)
        // A catalog written by another client may use a different normalization.
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        let key = SQLValue.integer(try XCTUnwrap(db.rows("SELECT id FROM sources").first?.integer("id")))
        try db.run("UPDATE library_marks SET label=?,updated_ns=updated_ns+1 WHERE id=?",
                   [.text(decomposed), .text(second.id)])
        try db.run("INSERT INTO library_tags VALUES (?,?,?,0)",
                   [key, .text(decomposed), .integer(NativeCatalog.timestamp)])

        let listed = try run("tag-list", source)
        XCTAssertEqual(listed["tags"] as? [String], [composed])
        XCTAssertEqual(listed["mark_counts"] as? [String: Int], [composed: 2])
        XCTAssertThrowsError(try run("tag-delete", "--", source, composed))
        let renamed = try run("tag-rename", "--", source, composed, "咖啡")
        XCTAssertEqual(renamed["updated_assets"] as? Int, 1)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["咖啡": 2])
        XCTAssertEqual(try run("mark-search", "--source", source, "--exact", "--", "咖啡")["matched_frames"] as? Int, 2)

        for name in [composed, decomposed] {
            try db.run("UPDATE library_tags SET deleted=0,updated_ns=updated_ns+1 WHERE source_id=? AND name=?",
                       [key, .text(name)])
        }
        _ = try run("tag-delete", "--", source, composed)
        XCTAssertEqual(try run("tag-list", source)["tags"] as? [String], ["咖啡"])
    }

    func testBatchReusesCanonicalTagsAndRejectsInvalidDraftAtomically() throws {
        let (source, asset) = try scanFixture()
        _ = try run("tag-add", "--", source, "Straße")

        let batch = (0..<256).map { index in
            draft(index.isMultiple(of: 2) ? "STRASSE" : "straße", Double(index))
        }
        let initial = try commit(batch, source: source, asset: asset)
        let repeated = try commit(batch, source: source, asset: asset)
        for response in [initial, repeated] {
            let marks = try XCTUnwrap(response["marks"] as? [[String: Any]])
            XCTAssertEqual(marks.count, 256)
            XCTAssertEqual(Set(marks.compactMap { $0["label"] as? String }), ["Straße"])
        }
        let first = draft("不应写入", 256)
        XCTAssertThrowsError(try commit([first, draft("\n", 257)], source: source, asset: asset))
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["Straße": 256])
    }

    func testTagArchiveRoundTripsWithoutOverwritingAndRejectsInvalidEntries() throws {
        let (source, _) = try scanFixture()
        _ = try run("tag-add", "--", source, "Straße")
        let file = URL(fileURLWithPath: fixture + "/标签.json")
        let encoder = JSONEncoder()
        try encoder.encode(TagArchive(tags: ["STRASSE", "雪原"])).write(to: file)
        let first = try run("tag-import", source, file.path)
        let again = try run("tag-import", source, file.path)
        XCTAssertEqual(first["copied"] as? Int, 1)
        XCTAssertEqual(first["skipped"] as? Int, 1)
        XCTAssertEqual(again["copied"] as? Int, 0)
        XCTAssertEqual(again["skipped"] as? Int, 2)

        try encoder.encode(TagArchive(tags: ["不应写入", "\n"])).write(to: file)
        XCTAssertThrowsError(try run("tag-import", source, file.path))
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["Straße": 0, "雪原": 0])
    }

    func testAutoTagBatchSkipsManualAndChangedAssetsAndUndoKeepsManualHistory() throws {
        for name in ["second-example", "accept", "stale", "manual-race"] {
            try Data(name.utf8).write(to: URL(fileURLWithPath: root + "/one/" + name + ".mp4"))
        }
        let scan = try run("scan", root)
        let source = String(try XCTUnwrap(scan["source_id"] as? Int))
        let page = try run("browse", "--source", source)
        let rows = try XCTUnwrap(page["videos"] as? [[String: Any]])
        func asset(_ name: String) throws -> Int64 {
            let row = rows.first { $0["relative_path"] as? String == "one/" + name + ".mp4" }
            return try XCTUnwrap(row?["asset_id"] as? Int64)
        }
        func mark(_ name: String, label: String) throws {
            let input = try JSONEncoder().encode([draft(label, 1)])
            _ = try run("mark-commit", "--asset", String(asset(name)), "--", source,
                        "one/" + name + ".mp4", input: input)
        }
        try mark("sample", label: "雪景")
        try mark("second-example", label: "雪景")
        try mark("accept", label: ManualMark.coverLabel)
        try mark("manual-race", label: "手工")
        let history = try run("auto-tag-history", source)
        let library = try XCTUnwrap(history["library_id"] as? String)
        let suggestions = try ["accept", "stale", "manual-race"].map { name in
            AutoTagWrite.Mark(asset: try asset(name), relativePath: "one/" + name + ".mp4", label: "雪景", time: 2.5)
        }
        let data = try JSONEncoder().encode(AutoTagWrite(libraryID: library, marks: suggestions))
        try Data("changed file".utf8).write(to: URL(fileURLWithPath: root + "/one/stale.mp4"))
        let saved = try run("auto-tag-confirm", source, input: data)
        XCTAssertEqual(saved["count"] as? Int, 1)
        XCTAssertEqual(saved["skipped"] as? Int, 2)
        XCTAssertNil(saved["warning"])
        XCTAssertEqual(try run("auto-tag-confirm", source, input: data)["count"] as? Int, 0)
        try mark("accept", label: "手工")

        catalog = NativeCatalog(testControl: fixture + "/control")
        let persisted = try run("auto-tag-history", source)
        let prefix = try XCTUnwrap(persisted["prefix"] as? String)
        XCTAssertEqual(persisted["count"] as? Int, 1)
        XCTAssertEqual(try run("auto-tag-undo", source, prefix, library)["count"] as? Int, 1)
        XCTAssertEqual(try run("auto-tag-history", source)["count"] as? Int, 0)
        let manual = try run("mark-list", source, String(asset("accept")))
        XCTAssertEqual(Set(try XCTUnwrap(manual["marks"] as? [[String: Any]]).compactMap { $0["label"] as? String }),
                       [ManualMark.coverLabel, "手工"])
        for directory in [root!, root + "/one"] {
            let backup = try CatalogDatabase(directory + "/" + NativeCatalog.backupName, readOnly: true)
            XCTAssertEqual(try backup.rows("SELECT deleted FROM library_marks WHERE id GLOB ?",
                                           [.text(prefix + "????????????")]).first?.integer("deleted"), 1)
        }
    }

    func testAutoTagReusesLegacyDiskObservationsAfterMountIdentifierChanges() throws {
        for name in ["second", "target", "changed"] {
            try Data(name.utf8).write(to: URL(fileURLWithPath: root + "/one/" + name + ".mp4"))
        }
        for (index, name) in ["sample", "second", "target", "changed"].enumerated() {
            let file = try FileHandle(forWritingTo: URL(fileURLWithPath: root + "/one/" + name + ".mp4"))
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(65 * 1024 * 1024 + index))
        }
        let device = try VideoFileStamp.read(root + "/one/sample.mp4").device
        let legacy = CatalogVolumeObservation(key: "macfuse:00111111-1111-4111-8111-111111111111", device: device)
        let current = CatalogVolumeObservation(key: "macfuse:volume:00222222-2222-4222-8222-222222222222",
                                               device: device, legacyKey: "macfuse:00333333-3333-4333-8333-333333333333",
                                               hasPhysicalIdentity: true)
        catalog = NativeCatalog(testControl: fixture + "/control", observationVolume: { _ in legacy })
        let (source, first) = try scanFixture()
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        func asset(_ name: String) throws -> Int64 {
            try XCTUnwrap(db.rows("SELECT asset_id FROM locations WHERE relative_path=?", [.text("one/" + name + ".mp4")])
                .first?.integer("asset_id"))
        }
        _ = try commit([draft("样本", 0)], source: source, asset: first)
        _ = try run("mark-commit", "--asset", String(asset("second")), "--", source, "one/second.mp4",
                    input: JSONEncoder().encode([draft("样本", 0)]))
        try db.run("UPDATE locations SET device=device+1,inode=inode+1")
        catalog = NativeCatalog(testControl: fixture + "/control", observationVolume: { _ in current })
        let cancel = OSAllocatedUnfairLock(initialState: false)
        let command = ["auto-tag-history", "--verify-volume", source]
        XCTAssertThrowsError(try catalog.execute(command, input: nil, progress: { event in
            if event == "AUTO_TAG_PROGRESS volume 1 10" { cancel.withLock { $0 = true } }
        }, cancelled: {
            if cancel.withLock({ $0 }) { throw CancellationError() }
        })) { error in
            XCTAssertTrue(error is CancellationError)
        }
        let progress = OSAllocatedUnfairLock(initialState: [String]())
        let response = try catalog.execute(command, input: nil, progress: { event in
            progress.withLock { $0.append(event) }
        }, cancelled: {})
        let prepared = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        XCTAssertEqual(progress.withLock { $0.first }, "AUTO_TAG_PROGRESS volume 1 0")
        XCTAssertEqual(progress.withLock { $0.last }, "AUTO_TAG_PROGRESS volume 2 100")
        let reply = try XCTUnwrap(prepared["volume"] as? [String: Any])
        XCTAssertEqual(reply["keys"] as? [String], [current.key, legacy.key])
        XCTAssertEqual(reply["known"] as? Bool, false)
        let library = try XCTUnwrap(prepared["library_id"] as? String)

        let marks = try ["target", "changed"].map {
            AutoTagWrite.Mark(asset: try asset($0), relativePath: "one/\($0).mp4", label: "样本", time: 1)
        }
        try Data("modified target".utf8).write(to: URL(fileURLWithPath: root + "/one/changed.mp4"))
        let saved = try run("auto-tag-confirm", source,
                            input: JSONEncoder().encode(AutoTagWrite(libraryID: library, marks: marks)))
        XCTAssertEqual(saved["count"] as? Int, 1)
        XCTAssertEqual(saved["skipped"] as? Int, 1)
        XCTAssertEqual(try db.rows("SELECT DISTINCT volume_key FROM file_observations").map { $0.string("volume_key") },
                       [legacy.key])
        let wrongDigest = String(repeating: "d", count: 64)
        try db.run("UPDATE assets SET sha256=? WHERE id=?", [.text(wrongDigest), .integer(asset("second"))])
        try db.run("UPDATE file_observations SET sha256=? WHERE relative_path='one/second.mp4'", [.text(wrongDigest)])
        catalog = NativeCatalog(testControl: fixture + "/control", observationVolume: { _ in current })
        let rejected = try run("auto-tag-history", "--verify-volume", source)
        XCTAssertEqual((rejected["volume"] as? [String: Any])?["keys"] as? [String], current.readableKeys)
    }

    func testNewerChildBackupUpdatesEarlierCopiesAndCommitResponseImmediately() throws {
        try FileManager.default.createDirectory(atPath: root + "/two", withIntermediateDirectories: false)
        try FileManager.default.copyItem(atPath: root + "/one/sample.mp4", toPath: root + "/two/copy.mp4")
        let (source, asset) = try scanFixture()
        let first = draft("旧标签", 1)
        _ = try commit([first], source: source, asset: asset)
        let side = try CatalogDatabase(root + "/two/" + NativeCatalog.backupName)
        try side.run("UPDATE library_marks SET label=?,updated_ns=updated_ns+1 WHERE id=?",
                     [.text("较新标签"), .text(first.id)])

        let saved = try commit([draft("本次标记", 2)], source: source, asset: asset)
        XCTAssertNil(saved["warning"])
        let current = try XCTUnwrap(saved["current_marks"] as? [[String: Any]])
        XCTAssertEqual(current.compactMap { $0["label"] as? String }, ["较新标签", "本次标记"])

        for directory in [root!, root + "/one", root + "/two"] {
            let backup = try CatalogDatabase(directory + "/" + NativeCatalog.backupName, readOnly: true)
            XCTAssertEqual(try backup.rows("SELECT id,label FROM library_marks ORDER BY time").map { $0.string("label") },
                           ["较新标签", "本次标记"])
        }
        let primary = try CatalogDatabase(root + "/" + NativeCatalog.backupName, readOnly: true)
        XCTAssertEqual(try primary.rows("SELECT name FROM library_tags WHERE name=? AND deleted=0", [.text("较新标签")]).count, 1)
    }

    private func run(_ args: String..., input: Data? = nil) throws -> [String: Any] {
        let data = try catalog.execute(args, input: input, progress: nil, cancelled: {})
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func scanFixture() throws -> (source: String, asset: String) {
        let source = try XCTUnwrap(run("scan", root)["source_id"] as? Int64).description
        let videos = try XCTUnwrap(run("browse", "--source", source)["videos"] as? [[String: Any]])
        let asset = try XCTUnwrap(videos.first { $0["relative_path"] as? String == "one/sample.mp4" }?["asset_id"] as? Int64)
        return (source, asset.description)
    }

    private func draft(_ label: String, _ time: Double) -> ManualMark {
        ManualMark(id: UUID().uuidString.lowercased(), time: time, label: label)
    }

    private func commit(_ drafts: [ManualMark], source: String, asset: String) throws -> [String: Any] {
        try run("mark-commit", "--asset", asset, "--", source, "one/sample.mp4", input: JSONEncoder().encode(drafts))
    }
}
