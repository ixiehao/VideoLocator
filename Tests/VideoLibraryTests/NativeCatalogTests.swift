import Foundation
import CryptoKit
import XCTest
import os
@testable import VideoLibrary

final class NativeCatalogTests: XCTestCase {
    private var path: String!
    private var mediaPath: String?
    private var catalog: NativeCatalog!

    override func setUpWithError() throws {
        let name = "vl-native-" + UUID().uuidString
        path = "/private/tmp/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        mediaPath = ProcessInfo.processInfo.environment["VL_NATIVE_TEST_ROOT"].map { $0 + "/" + name }
        catalog = NativeCatalog(testControl: path + "/control")
        _ = try run("init")
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: path)
        if let mediaPath, FileManager.default.fileExists(atPath: mediaPath) {
            try FileManager.default.removeItem(atPath: mediaPath)
        }
    }

    func testEmptyLibraryPageDecodesBeforeTheFirstScan() throws {
        let data = try catalog.execute(["browse"], input: nil, progress: nil, cancelled: {})
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let page = try decoder.decode(CatalogPage.self, from: data)
        XCTAssertEqual(page.pageSize, 100)
        XCTAssertTrue(page.sources.isEmpty)
        XCTAssertTrue(page.videos.isEmpty)
    }

    func testFileSortingAppliesToTheWholeFilteredLibraryBeforePagination() throws {
        let duplicate = "目录10/片段2.mp4"
        let root = try folder("排序素材", video: duplicate)
        let numbered = URL(fileURLWithPath: root + "/目录2", isDirectory: true)
        try FileManager.default.createDirectory(at: numbered, withIntermediateDirectories: false)
        for index in 1...103 {
            let clip = numbered.appendingPathComponent("片段\(index).mp4")
            try Data(repeating: UInt8(index), count: 32 + index).write(to: clip)
            let date = Date(timeIntervalSince1970: 1_700_000_000 - Double(index))
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: clip.path)
        }
        let source = try scan(root)
        _ = try tag(source, "选中", file: duplicate)
        _ = try tag(source, "选中", file: "目录2/片段10.mp4")
        func paths(_ result: [String: Any]) throws -> [String] {
            try XCTUnwrap(result["videos"] as? [[String: Any]]).compactMap { $0["relative_path"] as? String }
        }
        let first = try paths(run("browse", "--source", source, "--", "片段"))
        let second = try paths(run("browse", "--source", source, "--page", "1", "--", "片段"))
        XCTAssertEqual(first.count, 100)
        XCTAssertEqual(first.prefix(4), ["目录2/片段1.mp4", duplicate, "目录2/片段2.mp4", "目录2/片段3.mp4"])
        XCTAssertEqual(second, (100...103).map { "目录2/片段\($0).mp4" })
        XCTAssertEqual(Set(first + second).count, 104)
        XCTAssertEqual(try paths(run("browse", "--source", source, "--sort", "name", "--descending")).first,
                       "目录2/片段103.mp4")
        XCTAssertEqual(try paths(run("browse", "--source", source, "--sort", "modified", "--descending")).first,
                       duplicate)
        XCTAssertEqual(try paths(run("browse", "--source", source, "--sort", "size", "--descending")).first,
                       "目录2/片段103.mp4")
        XCTAssertEqual(try paths(run("browse", "--source", source, "--sort", "folder", "--page", "1")),
                       ["目录2/片段101.mp4", "目录2/片段102.mp4", "目录2/片段103.mp4", duplicate])
        XCTAssertEqual(try paths(run("mark-search", "--source", source, "--exact", "--", "选中")),
                       [duplicate, "目录2/片段10.mp4"])
        XCTAssertEqual(try paths(run("mark-search", "--source", source, "--sort", "name", "--descending", "--exact", "--", "选中")),
                       ["目录2/片段10.mp4", duplicate])
    }

    @MainActor
    func testFileSortingRemembersTheSelectionAndKeepsTheSelectedVideo() async throws {
        let root = try folder("排序偏好", video: "片段2.mp4")
        try Data(repeating: 1, count: 40).write(to: URL(fileURLWithPath: root + "/片段10.mp4"))
        _ = try scan(root)
        let suite = "VideoLibrary.FileSort." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appCatalog = Catalog(arguments: ["--test-control", path + "/control"])
        let store = LibraryStore(catalog: appCatalog, fileSortDefaults: defaults)
        store.previewVisible = false
        store.start()
        func waitFor(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(predicate())
        }
        try await waitFor { store.isReady && !store.isLoadingResults && store.results.videos.count == 2 }
        let video = try XCTUnwrap(store.results.videos.first)
        XCTAssertEqual(video.name, "片段2.mp4")
        store.selectVideo(video)

        let sort = LibraryFileSort(field: .size)
        store.setFileSort(sort)
        try await waitFor { !store.isLoadingResults && store.results.videos.first?.name == "片段10.mp4" }
        XCTAssertEqual(store.selectedVideo, video.id)
        XCTAssertEqual(LibraryStore(catalog: appCatalog, fileSortDefaults: defaults).fileSort, sort)
    }

    func testSelectedPageReadsOnlyTheRequestedLibraryAndKeepsMarkResults() throws {
        let first = try scan(folder("A"))
        let second = try scan(folder("B"))
        let mark = try tag(second, "样片")
        let scoped = try run("mark-search", "--selected-page-only", "--source", second, "--exact", "--", mark.label)
        let full = try run("mark-search", "--source", second, "--exact", "--", mark.label)
        let firstID = try XCTUnwrap(Int64(first))
        let secondID = try XCTUnwrap(Int64(second))
        XCTAssertEqual((scoped["sources"] as? [[String: Any]])?.compactMap { $0["id"] as? Int64 },
                       [secondID])
        XCTAssertEqual((full["sources"] as? [[String: Any]])?.compactMap { $0["id"] as? Int64 },
                       [firstID, secondID])
        XCTAssertEqual(scoped["matched_frames"] as? Int, 1)
        XCTAssertEqual(scoped["videos"] as? NSArray, full["videos"] as? NSArray)
        let missing = try run("browse", "--selected-page-only", "--source", "0")
        XCTAssertEqual((missing["sources"] as? [[String: Any]])?.count, 0)
    }

    @MainActor
    func testColdLibrarySwitchKeepsRowsAndFastClicksCommitOnlyTheLastLibrary() async throws {
        let first = try XCTUnwrap(Int(scan(folder("A", video: "a.mp4"))))
        let second = try XCTUnwrap(Int(scan(folder("B", video: "b.mp4"))))
        let third = try XCTUnwrap(Int(scan(folder("C", video: "c.mp4"))))
        let store = LibraryStore(catalog: Catalog(arguments: ["--test-control", path + "/control"]))
        store.previewVisible = false
        store.start()
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !condition() {
                if ProcessInfo.processInfo.systemUptime > deadline {
                    XCTFail("Timed out waiting for the fixture page.")
                    throw CocoaError(.fileReadUnknown)
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func waitForPage(_ source: Int) async throws {
            try await waitUntil { store.results.displayedFolder == source && !store.isLoadingResults }
        }
        try await waitForPage(first)
        let previous = try XCTUnwrap(store.results.videos.first)
        store.selectVideo(previous)

        let descriptor = open(path + "/control/storage.lock", O_RDWR)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)
        store.selectFolder(second)
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertTrue(store.isSwitchingLibrary)
        XCTAssertEqual(store.results.displayedFolder, first)
        XCTAssertEqual(store.results.videos.map(\.id), [previous.id])
        store.selectFolder(third)
        XCTAssertEqual(store.results.displayedFolder, first)
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        try await waitForPage(third)
        XCTAssertEqual(store.results.sources.map(\.id), [first, second, third])
        XCTAssertEqual(store.results.videos.map(\.sourceId), [third])
        XCTAssertNil(store.video)

        store.selectFolder(first)
        XCTAssertEqual(store.results.displayedFolder, first, "A visited page is presented in the same turn.")
        XCTAssertEqual(store.results.videos.map(\.id), [previous.id])
        try await waitForPage(first)

        store.searchMode = .filename
        store.query = "b.mp4"
        store.selectFolder(third)
        XCTAssertEqual(store.results.displayedFolder, first, "A filtered request must bypass the unfiltered snapshot.")
        try await waitForPage(third)
        XCTAssertTrue(store.results.videos.isEmpty)
        store.selectFolder(second)
        try await waitForPage(second)
        XCTAssertEqual(store.results.videos.map(\.sourceId), [second])

        store.query = ""
        try await waitForPage(second)
        let writer = open(path + "/control/catalog-write.lock", O_RDWR)
        XCTAssertGreaterThanOrEqual(writer, 0)
        guard writer >= 0 else { return }
        defer { close(writer) }
        XCTAssertEqual(flock(writer, LOCK_EX), 0)
        let added = try folder("D", video: "d.mp4")
        store.scan(URL(fileURLWithPath: added))
        try await waitUntil { store.scanning }
        XCTAssertEqual(store.selectedFolder, second, "A background scan must leave the active library selected.")
        store.selectFolder(third)
        try await waitForPage(third)
        XCTAssertTrue(store.scanning)
        XCTAssertEqual(store.results.videos.map(\.sourceId), [third])
        XCTAssertEqual(flock(writer, LOCK_UN), 0)
        try await waitUntil { !store.scanning && store.results.sources.contains { $0.root == added } }
        XCTAssertEqual(store.results.displayedFolder, third)

        let vanished = try XCTUnwrap(store.results.sources.first { $0.id == second })
        try FileManager.default.moveItem(atPath: vanished.root, toPath: path + "/moved-away")
        store.selectFolder(second)
        try await waitUntil { !store.isLoadingResults && !store.results.sources.contains { $0.id == second } }
        XCTAssertEqual(store.selectedFolder, third, "An unavailable target should leave a still-online current library selected.")
        XCTAssertEqual(store.results.videos.map(\.sourceId), [third])
    }

    func testLongPreviewCannotKeepScanWaitingIndefinitely() throws {
        let priority = DiskReadPriority(previewBudget: 0.05)
        let device: Int32 = 5
        let lease = priority.beginPreview(on: device)
        XCTAssertFalse(priority.allowsBackgroundWork(on: device))
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        try priority.wait(on: device) {
            if ProcessInfo.processInfo.systemUptime > deadline { throw CancellationError() }
        }
        XCTAssertTrue(priority.allowsBackgroundWork(on: device))

        priority.begin(on: device)
        priority.endPreview(lease)
        XCTAssertFalse(priority.allowsBackgroundWork(on: device))
        priority.end(on: device)
        XCTAssertTrue(priority.allowsBackgroundWork(on: device))
    }

    func testDiscoveryBlocksOnlyIndexingOnTheSameDeviceAndReleasesOnError() throws {
        let priority = DiskReadPriority()
        let device: Int32 = 5
        XCTAssertThrowsError(try priority.discovering(on: device) {
            try priority.wait(on: device + 1, yieldToDiscovery: true, checking: {})
            try priority.wait(on: device, checking: {})
            var attempts = 0
            try priority.wait(on: device, yieldToDiscovery: true) {
                attempts += 1
                if attempts > 1 { throw CancellationError() }
            }
        })
        try priority.wait(on: device, yieldToDiscovery: true, checking: {})
    }

    func testAdaptiveFingerprintPreservesDigestAndReportsReadBytes() throws {
        var bytes = Data(repeating: 0xc7, count: 4 * 1_024 * 1_024)
        bytes.append(Data(repeating: 0x35, count: 1_024 * 1_024 + 23))
        let file = path + "/test.mp4"
        try bytes.write(to: URL(fileURLWithPath: file))
        let stamp = try VideoFileStamp.read(file)
        var observedBytes: [Int64] = []
        let digest = try NativeCatalog.fingerprint(file, stamp: stamp, check: {}, priority: DiskReadPriority(),
                                                  adaptiveReads: true, onRead: { observedBytes.append($0) })
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, expected)
        XCTAssertEqual(observedBytes.last, stamp.size)
        XCTAssertTrue(zip(observedBytes, observedBytes.dropFirst()).allSatisfy { $0.0 < $0.1 })
        XCTAssertEqual(LibraryLanguage.japanese.received("正在读取视频 4/12 · 当前文件 50%"),
                       "動画を読み取り中 4/12 · 現在のファイル 50%")
    }

    private func run(_ args: String..., input: Data? = nil) throws -> [String: Any] {
        let data = try catalog.execute(args, input: input, progress: nil, cancelled: {})
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func folder(_ name: String, video: String = "下层/样片.mp4") throws -> String {
        let root = (mediaPath ?? path) + "/" + name
        let file = root + "/" + video
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("合成文件内容".utf8).write(to: URL(fileURLWithPath: file))
        return root
    }

    private func scan(_ root: String) throws -> String { try XCTUnwrap(run("scan", root)["source_id"] as? Int64).description }

    private func item(_ source: String, file: String = "下层/样片.mp4") throws -> [String: Any] {
        let videos = try XCTUnwrap(run("browse", "--source", source, "--", "")["videos"] as? [[String: Any]])
        return try XCTUnwrap(videos.first { $0["relative_path"] as? String == file })
    }

    private func tag(_ source: String, _ text: String, file: String = "下层/样片.mp4", time: Double = 2) throws -> ManualMark {
        let video = try item(source, file: file)
        let asset = try XCTUnwrap(video["asset_id"] as? Int64)
        let draft = ManualMark(id: UUID().uuidString.lowercased(), time: time, label: text)
        let input = try JSONEncoder().encode([draft])
        let first = try run("mark-commit", "--asset", asset.description, "--", source, file, input: input)
        XCTAssertNil(first["warning"])
        let retry = try run("mark-commit", "--asset", asset.description, "--", source, file, input: input)
        XCTAssertEqual((retry["marks"] as? [[String: Any]])?.count, 1)
        return draft
    }

    func testCoverFollowsTimelineOrderAndSearchHit() throws {
        let source = try scan(folder("封面"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func cover(_ result: [String: Any]) throws -> Double? {
            let data = try JSONSerialization.data(withJSONObject: result)
            return try decoder.decode(CatalogPage.self, from: data).videos.first?.coverTime
        }
        XCTAssertNil(try cover(run("browse", "--source", source)))
        _ = try tag(source, "后面的画面", time: 7)
        let first = try tag(source, "第一处画面", time: 2)
        XCTAssertEqual(try cover(run("browse", "--source", source)), 2)
        XCTAssertEqual(try cover(run("mark-search", "--exact", "--source", source, "--", "后面的画面")), 7)
        let asset = try XCTUnwrap(item(source)["asset_id"] as? Int64)
        _ = try run("mark-delete", "--asset", asset.description, "--", source, "下层/样片.mp4", first.id)
        XCTAssertEqual(try cover(run("browse", "--source", source)), 7)
    }

    func testDefaultCoverTakesPriorityAndReplacementSurvivesIndexRecovery() throws {
        let root = try folder("自选封面")
        let source = try scan(root)
        let label = ManualMark.coverLabel
        XCTAssertEqual(try run("tag-list", source)["tags"] as? [String], [])
        XCTAssertEqual(try run("tag-search-list", "--source", source)["tags"] as? [String], [])
        XCTAssertThrowsError(try run("tag-add", "--", source, label))
        XCTAssertThrowsError(try run("tag-delete", "--", source, label))
        XCTAssertThrowsError(try run("tag-rename", "--", source, label, "自选"))

        let ordinary = try tag(source, "海边", time: 2)
        let oldCover = try tag(source, label, time: 9)
        let newCover = try tag(source, label, time: 5)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["海边": 1])
        XCTAssertEqual(try run("tag-search-list", "--source", source)["tags"] as? [String], ["海边"])
        let archive = URL(fileURLWithPath: root + "/旧标签.json")
        let document: [String: Any] = ["format": "videolocator-tags", "version": 1, "tags": [label]]
        try JSONSerialization.data(withJSONObject: document).write(to: archive)
        XCTAssertEqual(try run("tag-import", source, archive.path)["skipped"] as? Int, 1)
        let asset = try XCTUnwrap(item(source)["asset_id"] as? Int64)
        let retried = try run("mark-commit", "--asset", asset.description, "--", source, "下层/样片.mp4",
                              input: JSONEncoder().encode([oldCover]))
        let current = try XCTUnwrap(retried["current_marks"] as? [[String: Any]])
        XCTAssertEqual(Set(current.compactMap { $0["id"] as? String }), [ordinary.id, newCover.id])

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func firstVideo(_ result: [String: Any]) throws -> Video {
            let data = try JSONSerialization.data(withJSONObject: result)
            return try XCTUnwrap(decoder.decode(CatalogPage.self, from: data).videos.first)
        }
        let search = try firstVideo(run("mark-search", "--exact", "--source", source, "--", "海边"))
        XCTAssertEqual(search.hitTime, 2)
        XCTAssertEqual(search.coverTime, 5)

        _ = try run("remove-source", source, "--", root)
        try FileManager.default.removeItem(atPath: root + "/" + NativeCatalog.catalogName)
        let rebuilt = try scan(root)
        let restored = try firstVideo(run("browse", "--source", rebuilt))
        XCTAssertEqual(restored.coverTime, 5)
        XCTAssertEqual(restored.manualMarks?.map(\.id), [ordinary.id, newCover.id])
        _ = try run("mark-delete", "--asset", String(restored.assetId), "--", rebuilt, "下层/样片.mp4", newCover.id)
        XCTAssertEqual(try firstVideo(run("browse", "--source", rebuilt)).coverTime, 2)
    }

    func testTimelineDragClampsAndFineAdjustmentDoesNotJump() {
        let start = ClipTimelineDrag(start: 89, width: 200, duration: 1_200)
        XCTAssertEqual(start.seconds, 534, accuracy: 0.001)
        let fine = start.moving(to: 90, width: 200, duration: 1_200, fine: true)
        XCTAssertEqual(fine.seconds, 534.6, accuracy: 0.001)
        XCTAssertEqual(fine.moving(to: 91, width: 200, duration: 1_200, fine: false).seconds, 540.6, accuracy: 0.001)
        let end = start.moving(to: 220, width: 200, duration: 1_200, fine: false)
        XCTAssertEqual(end.seconds, 1_200, accuracy: 0.001)
        XCTAssertEqual(end.moving(to: 199, width: 200, duration: 1_200, fine: false).seconds, 1_194, accuracy: 0.001)
    }

    func testMarkBackupWritesAllCopiesAndReconcilesANewerSubfolderEdit() throws {
        let root = try folder("标记备份")
        let secondPath = root + "/另一份/副本.mp4"
        try FileManager.default.createDirectory(atPath: root + "/另一份", withIntermediateDirectories: false)
        try FileManager.default.copyItem(atPath: root + "/下层/样片.mp4", toPath: secondPath)
        let source = try scan(root)
        let mark = try tag(source, "原标签")
        let directories = [root, root + "/下层", root + "/另一份"]
        for directory in directories {
            let side = try CatalogDatabase(directory + "/" + NativeCatalog.backupName, readOnly: true)
            XCTAssertEqual(try side.rows("SELECT id,label FROM library_marks").first?.string("label"), "原标签")
        }

        do {
            let side = try CatalogDatabase(directories[1] + "/" + NativeCatalog.backupName)
            try side.run("UPDATE library_marks SET label='较新标签',updated_ns=updated_ns+1 WHERE id=?", [.text(mark.id)])
        }
        let second = try tag(source, "另一标记", time: 5)
        let asset = try XCTUnwrap(item(source)["asset_id"] as? Int64)
        let active = try run("mark-list", source, asset.description)["marks"] as? [[String: Any]]
        XCTAssertEqual(active?.compactMap { $0["label"] as? String }, ["较新标签", "另一标记"])

        _ = try run("mark-delete", "--asset", asset.description, "--", source, "下层/样片.mp4", second.id)
        for directory in directories {
            let side = try CatalogDatabase(directory + "/" + NativeCatalog.backupName, readOnly: true)
            let rows = try side.rows("SELECT label,deleted FROM library_marks ORDER BY time")
            XCTAssertEqual(rows.map { $0.string("label") }, ["较新标签", ""])
            XCTAssertEqual(rows.map { $0.integer("deleted") }, [0, 1])
        }
    }

    func testTagsSearchCopyRenameAndPortableRecovery() throws {
        let root = try folder("一")
        let other = try folder("二")
        let a = try scan(root), b = try scan(other)
        let first = try tag(a, "海岸")
        _ = try tag(a, "海岸远景", time: 5)
        _ = try tag(b, "海岸")
        _ = try run("tag-add", "--", a, "Straße")
        _ = try run("tag-add", "--", b, "STRASSE")
        let result = try run("mark-search", "--exact", "--source", a, "--", "海岸")
        XCTAssertEqual(result["total"] as? Int, 1)
        XCTAssertEqual(result["matched_frames"] as? Int, 1)
        XCTAssertEqual((result["videos"] as? [[String: Any]])?.first?["hit_times"] as? [Double], [2])
        let copied = try run("tag-copy", a, b)
        XCTAssertEqual(copied["copied"] as? Int, 1)
        XCTAssertEqual(copied["skipped"] as? Int, 2)
        XCTAssertEqual(try run("tag-list", b)["mark_counts"] as? [String: Int], ["海岸": 1, "海岸远景": 0, "STRASSE": 0])
        _ = try run("tag-rename", "--", a, "海岸", "岸边")
        XCTAssertEqual(try run("tag-list", a)["mark_counts"] as? [String: Int], ["岸边": 1, "海岸远景": 1, "Straße": 0])
        _ = try run("remove-source", a, "--", root)
        try FileManager.default.removeItem(atPath: root + "/" + NativeCatalog.catalogName)
        let recovered = try scan(root)
        XCTAssertEqual(try run("tag-list", recovered)["mark_counts"] as? [String: Int], ["岸边": 1, "海岸远景": 1, "Straße": 0])
        let asset = try XCTUnwrap(item(recovered)["asset_id"] as? Int64)
        _ = try run("mark-delete", "--asset", asset.description, "--", recovered, "下层/样片.mp4", first.id)
        XCTAssertEqual(try run("tag-list", recovered)["mark_counts"] as? [String: Int], ["岸边": 0, "海岸远景": 1, "Straße": 0])
    }

    func testRemountRevalidationAndFastRescan() throws {
        let root = try folder("remount")
        let source = try scan(root)
        let video = try item(source)
        let asset = try XCTUnwrap(video["asset_id"] as? Int64)
        _ = try tag(source, "保留")
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        try db.run("UPDATE locations SET device=device-1")
        let repaired = try run("revalidate-video", "--", source, asset.description, "下层/样片.mp4")
        XCTAssertNil(repaired["write_warning"])
        XCTAssertEqual((repaired["video"] as? [String: Any])?["device"] as? Int64, video["device"] as? Int64)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["保留": 1])
        try db.run("UPDATE locations SET device=device-1")
        let repeatScan = try run("scan", root)
        if NativeCatalog.volumeUUID(root) != nil { XCTAssertEqual(repeatScan["indexed"] as? Int, 0) }
        XCTAssertEqual(try item(source)["device"] as? Int64, video["device"] as? Int64)
        let file = URL(fileURLWithPath: root + "/下层/样片.mp4")
        let size = try Data(contentsOf: file).count
        try Data(repeating: 82, count: size).write(to: file)
        XCTAssertThrowsError(try run("revalidate-video", "--", source, asset.description, "下层/样片.mp4"))
    }

    func testAddingMovedContentsRecoversExistingLibraryWhileOldFolderRemains() throws {
        let old = try folder("旧素材库")
        let destination = path + "/新素材库"
        let source = try scan(old)
        let entry = try XCTUnwrap(catalog.entries().first)
        let original = try item(source)
        let mark = try tag(source, "搬移前的标记")
        let files = FileManager.default
        try files.createDirectory(atPath: destination, withIntermediateDirectories: false)
        try files.copyItem(atPath: old, toPath: path + "/副本")
        XCTAssertThrowsError(try run("scan", path + "/副本"))
        for file in try files.contentsOfDirectory(atPath: old) {
            try files.moveItem(atPath: old + "/" + file, toPath: destination + "/" + file)
        }
        XCTAssertEqual(try scan(destination), source)
        XCTAssertEqual(try catalog.entries().map(\.libraryID), [entry.libraryID])
        XCTAssertEqual(try catalog.entries().map(\.root), [destination])
        let reopened = try item(source)
        XCTAssertEqual(reopened["asset_id"] as? Int64, original["asset_id"] as? Int64)
        XCTAssertEqual((reopened["manual_marks"] as? [[String: Any]])?.first?["id"] as? String, mark.id)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["搬移前的标记": 1])
        XCTAssertTrue(try files.contentsOfDirectory(atPath: old).isEmpty)
    }

    func testBrowseKeepsLegacyVisualIndexUntilLongVideoUpgradeFinishes() throws {
        let root = try folder("旧画面索引")
        let source = try scan(root)
        let video = try item(source)
        let asset = try XCTUnwrap(video["asset_id"] as? Int64)
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        let engine = "test-siglip2"
        try db.run("INSERT INTO embedding_assets VALUES (?,?,?)", [.text(engine), .integer(asset), .real(540)])
        let control = path + "/control/Components"
        let model = URL(fileURLWithPath: control + "/Models/siglip2-base", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data(#"{"id":"siglip2-base","enabled":true}"#.utf8).write(to: URL(fileURLWithPath: control + "/active.json"))
        try Data(#"{"kind":"siglip2","engine":"test-siglip2"}"#.utf8).write(to: model.appendingPathComponent("profile.json"))

        func summary() throws -> [String: Any] {
            let page = try run("browse", "--source", source, "--indexed")
            XCTAssertEqual(page["indexed_assets"] as? Int64, 1)
            XCTAssertEqual(page["total"] as? Int64, 1)
            return try XCTUnwrap((page["sources"] as? [[String: Any]])?.first)
        }
        XCTAssertEqual(try summary()["picture_upgrade_count"] as? Int64, 1)
        try db.run("INSERT INTO embedding_assets VALUES (?,?,?)", [.text(engine + "-shots-v2"), .integer(asset), .real(540)])
        XCTAssertEqual(try summary()["indexed_count"] as? Int64, 1)
        XCTAssertEqual(try summary()["picture_upgrade_count"] as? Int64, 0)
    }

    func testRepeatedRescanSkipsVerifiedBackupAndRestoresAReplacement() throws {
        let root = try folder("快速复扫")
        let source = try scan(root)
        let mark = try tag(source, "原标签")
        func rescan(_ backend: NativeCatalog) throws -> Int {
            let merges = OSAllocatedUnfairLock(initialState: 0)
            let result = try backend.execute(["scan", root], input: nil, progress: { message in
                if message == "正在核对素材库标签备份…" { merges.withLock { $0 += 1 } }
            }, cancelled: {})
            let summary = try JSONDecoder().decode([String: Int64].self, from: result)
            XCTAssertEqual(summary["indexed"], 0)
            XCTAssertEqual(summary["reused"], 1)
            return merges.withLock { $0 }
        }

        XCTAssertEqual(try rescan(catalog), 1)
        XCTAssertEqual(try rescan(catalog), 0)
        let reopened = NativeCatalog(testControl: path + "/control")
        XCTAssertEqual(try rescan(reopened), 1)
        XCTAssertEqual(try rescan(reopened), 0)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["原标签": 1])

        let backup = root + "/" + NativeCatalog.backupName
        let replacement = root + "/replacement.sqlite3"
        try FileManager.default.copyItem(atPath: backup, toPath: replacement)
        do {
            let copy = try CatalogDatabase(replacement)
            try copy.run("UPDATE library_marks SET label=?,time=?,updated_ns=updated_ns+1 WHERE id=?",
                         [.text("恢复的标签"), .real(7.5), .text(mark.id)])
        }
        try FileManager.default.moveItem(atPath: backup, toPath: root + "/original.sqlite3")
        try FileManager.default.moveItem(atPath: replacement, toPath: backup)
        XCTAssertGreaterThanOrEqual(try rescan(reopened), 1)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["原标签": 0, "恢复的标签": 1])
        let restored = try XCTUnwrap((try item(source)["manual_marks"] as? [[String: Any]])?.first)
        XCTAssertEqual(restored["id"] as? String, mark.id)
        XCTAssertEqual(restored["time"] as? Double, 7.5)
        let portable = try CatalogDatabase(backup, readOnly: true)
        XCTAssertEqual(try portable.rows("SELECT name FROM library_tags WHERE name='恢复的标签'").first?.string("name"), "恢复的标签")
    }

    func testScanFindsNestedVideosAndOnlyReconcilesRootBackupOnce() throws {
        let root = try folder("目录扫描", video: "已有.MP4")
        let source = try scan(root)
        _ = try tag(source, "要保留", file: "已有.MP4")
        let manager = FileManager.default
        try manager.createDirectory(atPath: root + "/目录.webm/更深一层", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: root + "/.VideoLocator.move-test", withIntermediateDirectories: true)
        try manager.createSymbolicLink(atPath: root + "/链接.MP4", withDestinationPath: root + "/已有.MP4")
        try Data([0, 5, 22, 7, 0, 2, 0, 0]).write(to: URL(fileURLWithPath: root + "/._已有.MP4"))
        try Data("新增内容".utf8).write(to: URL(fileURLWithPath: root + "/新增.MOV"))
        try Data("待移出文件".utf8).write(to: URL(fileURLWithPath: root + "/.VideoLocator.move-test/跳过.mp4"))
        try Data("子文件".utf8).write(to: URL(fileURLWithPath: root + "/目录.webm/更深一层/子文件.mkv"))
        try Data().write(to: URL(fileURLWithPath: root + "/空文件.mp4"))

        let merges = OSAllocatedUnfairLock(initialState: 0)
        let result = try catalog.execute(["scan", root], input: nil, progress: { message in
            if message == "正在核对素材库标签备份…" { merges.withLock { $0 += 1 } }
        }, cancelled: {})
        let summary = try JSONDecoder().decode([String: Int64].self, from: result)
        XCTAssertEqual(summary["indexed"], 2)
        XCTAssertEqual(summary["reused"], 1)
        XCTAssertEqual(summary["unreadable"], 1)
        XCTAssertEqual(merges.withLock { $0 }, 1)
        let videos = try XCTUnwrap(run("browse", "--source", source)["videos"] as? [[String: Any]])
        XCTAssertEqual(Set(videos.compactMap { $0["relative_path"] as? String }),
                       ["新增.MOV", "已有.MP4", "目录.webm/更深一层/子文件.mkv"])
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["要保留": 1])
        XCTAssertFalse(manager.fileExists(atPath: root + "/目录.webm/更深一层/" + NativeCatalog.backupName))
    }

    func testFirstScanPublishesRealPagesAndResumesIncompleteEnumeration() throws {
        let root = try folder("流式扫描")
        for index in 0..<130 {
            try Data("sample \(index)".utf8).write(to: URL(fileURLWithPath: root + "/下层/\(index).mp4"))
        }
        let backend = try XCTUnwrap(catalog)
        let id = OSAllocatedUnfairLock(initialState: Int64(0))
        let count = OSAllocatedUnfairLock(initialState: 0)
        let published = DispatchSemaphore(value: 0)
        let indexed = DispatchSemaphore(value: 0)
        let continueDiscovery = DispatchSemaphore(value: 0)
        let complete = expectation(description: "pause first scan")
        DispatchQueue.global(qos: .utility).async {
            defer { complete.fulfill() }
            do {
                let data = try backend.execute(["scan", root], input: nil, progress: { message in
                    if message.hasPrefix(ScanRegistration.prefix) {
                        let bytes = Data(message.dropFirst(ScanRegistration.prefix.count).utf8)
                        let result = try? JSONDecoder().decode([String: Int64].self, from: bytes)
                        id.withLock { $0 = result?["source_id"] ?? 0 }
                        XCTAssertTrue(FileManager.default.fileExists(atPath: backend.enumerationMarker(root)))
                    }
                    let fields = message.split(separator: " ", maxSplits: 2)
                    if fields.first == "已发现", fields.count == 3, let discovered = Int(fields[1]), (33..<131).contains(discovered) {
                        count.withLock { $0 = discovered }
                        published.signal()
                        _ = continueDiscovery.wait(timeout: .now() + 10)
                    }
                    if message.hasPrefix("已索引 "), !message.hasPrefix("已索引 0 ") { indexed.signal() }
                }, cancelled: {})
                let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                XCTAssertEqual(result?["paused"] as? Bool, true)
            } catch { XCTFail(error.localizedDescription) }
        }
        defer { continueDiscovery.signal() }
        XCTAssertEqual(published.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(indexed.wait(timeout: .now() + 5), .success)
        let source = id.withLock { $0.description }
        let page = try run("browse", "--source", source)
        XCTAssertEqual(page["total"] as? Int, count.withLock { $0 })
        XCTAssertEqual(try run("pause-scan", root)["paused"] as? Bool, true)
        continueDiscovery.signal()
        wait(for: [complete], timeout: 6)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backend.enumerationMarker(root)))
        let partial = try CatalogDatabase(root + "/" + NativeCatalog.catalogName, readOnly: true)
        let committed = try XCTUnwrap(partial.rows("SELECT count(*) AS count FROM locations").first).integer("count")
        XCTAssertGreaterThan(committed, 0)
        catalog = NativeCatalog(testControl: path + "/control")
        XCTAssertEqual(try run("scan", root, "--resume-pending")["skipped"] as? Bool, true)
        let resumed = try run("scan", root)
        XCTAssertEqual(resumed["reused"] as? Int64, committed)
        XCTAssertEqual(resumed["indexed"] as? Int64, 131 - committed)
        XCTAssertEqual(try run("browse", "--source", source)["total"] as? Int, 131)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backend.enumerationMarker(root)))
    }

    func testRescanKeepsByteDistinctPathsFromAWindowsCatalogSeparate() throws {
        let composed = "caf\u{00e9}.mp4"
        let decomposed = "cafe\u{0301}.mp4"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
        let root = try folder("Unicode", video: composed)
        let stamp = try VideoFileStamp.read(root + "/" + composed)
        let volume = CatalogVolumeObservation(key: "test-volume", device: stamp.device)
        catalog = NativeCatalog(testControl: path + "/control", observationVolume: { _ in volume })
        let source = try scan(root)
        let initial = try item(source, file: composed)
        let actual = try XCTUnwrap(initial["relative_path"] as? String)
        let alternate = Data(actual.utf8) == Data(composed.utf8) ? decomposed : composed
        let main = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        let originalAsset = try XCTUnwrap(initial["asset_id"] as? Int64)
        let otherDigest = String(repeating: "7", count: 64)
        try main.transaction {
            try main.run("INSERT INTO assets(id,sha256,size_bytes) VALUES (?,?,?)",
                         [.integer(originalAsset + 1), .text(otherDigest), .integer(stamp.size)])
            try main.run("""
                INSERT INTO locations
                SELECT source_id,?,search_path,?,device,inode,modified_ns,changed_ns,last_state
                FROM locations WHERE relative_path=?
                """, [.text(alternate), .integer(originalAsset + 1), .text(actual)])
            try main.run("""
                INSERT INTO file_observations
                SELECT source_id,?,platform,volume_key,?,size_bytes,device,inode,modified_ns,changed_ns
                FROM file_observations WHERE relative_path=?
                """, [.text(alternate), .text(otherDigest), .text(actual)])
            try main.run("""
                INSERT INTO library_marks VALUES (1,'separate-mark',?,3.5,'区分',1,0)
                """, [.integer(originalAsset + 1)])
            try main.run("""
                INSERT INTO pending_locations(source_id,relative_path,search_path,size_bytes,device,inode,modified_ns,changed_ns)
                SELECT 1,relative_path,relative_path,size_bytes,device,inode,modified_ns,changed_ns FROM file_observations
                """)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let page = try decoder.decode(CatalogPage.self, from: catalog.execute(
            ["browse", "--source", source], input: nil, progress: nil, cancelled: {}))
        XCTAssertEqual(page.videos.count, 2)
        XCTAssertEqual(Set(page.videos.map(\.id)).count, 2)
        let scanned = try run("scan", root)
        XCTAssertEqual(scanned["indexed"] as? Int, 0)
        XCTAssertEqual(scanned["reused"] as? Int, 1)
        XCTAssertEqual(scanned["missing"] as? Int, 1)
        XCTAssertEqual(try main.rows("SELECT last_state FROM locations WHERE relative_path=?", [.text(actual)])
            .first?.string("last_state"), "present")
        XCTAssertEqual(try main.rows("SELECT last_state FROM locations WHERE relative_path=?", [.text(alternate)])
            .first?.string("last_state"), "missing")
        XCTAssertEqual(try main.rows("SELECT asset_id FROM library_marks WHERE id='separate-mark'")
            .first?.integer("asset_id"), originalAsset + 1)
        XCTAssertTrue(try main.rows("SELECT 1 FROM pending_locations").isEmpty)
    }

    func testUnavailableJournalPreservesVerifiedRevisionAndAllowsRetry() throws {
        let root = try folder("journal")
        let source = try scan(root)
        let original = try item(source)
        let revision = try XCTUnwrap(original["modified_ns"] as? Int64)
        let asset = try XCTUnwrap(original["asset_id"] as? Int64)
        _ = try tag(source, "已保存")
        let path = root + "/" + NativeCatalog.catalogName
        let db = try CatalogDatabase(path)
        try db.run("UPDATE locations SET modified_ns=modified_ns-1000000000")
        let journal = path + "-journal"
        defer { try? FileManager.default.removeItem(atPath: journal) }
        let args = ["revalidate-video", "--", source, asset.description, "下层/样片.mp4"]
        var checks = 0
        let bytes = try catalog.execute(args, input: nil, progress: nil, cancelled: {
            checks += 1
            // This one-chunk fixture checks once in each fingerprint stage, then before
            // and after opening the write connection. Fail the journal creation itself.
            if checks == 5 {
                try FileManager.default.createSymbolicLink(atPath: journal, withDestinationPath: root + "/missing/journal")
            }
        })
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertTrue((result["write_warning"] as? String)?.contains("SQLite 14") == true, "\(result)")
        XCTAssertEqual((result["video"] as? [String: Any])?["modified_ns"] as? Int64, revision)
        XCTAssertEqual(try db.rows("SELECT modified_ns FROM locations").first?.integer("modified_ns"), revision - 1_000_000_000)
        try FileManager.default.removeItem(atPath: journal)
        let retried = try run("revalidate-video", "--", source, asset.description, "下层/样片.mp4")
        XCTAssertNil(retried["write_warning"])
        XCTAssertEqual(try db.rows("SELECT modified_ns FROM locations").first?.integer("modified_ns"), revision)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["已保存": 1])
    }

    func testTrashRetryAndPutBackPreserveMarks() throws {
        let root = try folder("影片")
        let source = try scan(root)
        _ = try tag(source, "待恢复")
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName, readOnly: true)
        let row = try XCTUnwrap(db.rows("SELECT l.*,a.size_bytes FROM locations l JOIN assets a ON a.id=l.asset_id").first)
        let asset = row.integer("asset_id").description
        let relative = row.string("relative_path")
        let revision = VideoFileStamp(row).revision
        XCTAssertThrowsError(try run("record-video-trash", source, "--asset", asset, "--revision", revision, "--", relative))
        let original = root + "/" + relative
        let parked = path + "/parked.mp4"
        try FileManager.default.moveItem(atPath: original, toPath: parked)
        for _ in 1...2 {
            XCTAssertEqual(try run("record-video-trash", source, "--asset", asset, "--revision", revision, "--", relative)["recorded"] as? Bool, true)
        }
        XCTAssertEqual(try run("browse", "--source", source)["total"] as? Int, 0)
        try FileManager.default.moveItem(atPath: parked, toPath: original)
        XCTAssertEqual(try scan(root), source)
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["待恢复": 1])
        XCTAssertEqual(try run("mark-search", "--source", source, "--", "待恢复")["total"] as? Int, 1)
    }

    func testFavoriteFiltersAndRestoresWithoutChangingManualTags() throws {
        let root = try folder("精品测试")
        let relative = "下层/样片.mp4"
        try Data("另一部视频".utf8).write(to: URL(fileURLWithPath: root + "/对照.mp4"))
        let source = try scan(root)
        let mark = try tag(source, "精品")
        _ = try tag(source, "精品", file: "对照.mp4")
        let asset = try XCTUnwrap(try item(source)["asset_id"] as? Int64)

        XCTAssertEqual(try run("set-favorite", "--favorite", "--", source, asset.description, relative)["favorite"] as? Bool, true)
        XCTAssertEqual(try run("set-favorite", "--favorite", "--", source, asset.description, relative)["favorite"] as? Bool, true)
        XCTAssertEqual(try run("browse", "--source", source, "--favorites", "--", "")["total"] as? Int, 1)
        XCTAssertEqual(try run("browse", "--source", source, "--favorites", "--", "对照")["total"] as? Int, 0)
        let matches = try run("mark-search", "--source", source, "--favorites", "--exact", "--", "精品")
        XCTAssertEqual(matches["total"] as? Int, 1)
        XCTAssertEqual(matches["matched_frames"] as? Int, 1)
        XCTAssertEqual(try run("mark-search", "--source", source, "--", "videolocator")["total"] as? Int, 0)
        let marked = try XCTUnwrap(try item(source)["manual_marks"] as? [[String: Any]])
        XCTAssertEqual(marked.compactMap { $0["id"] as? String }, [mark.id])
        XCTAssertEqual(try run("tag-list", source)["mark_counts"] as? [String: Int], ["精品": 2])

        let renamed = "下层/改名.mp4"
        try FileManager.default.moveItem(atPath: root + "/" + relative, toPath: root + "/" + renamed)
        _ = try scan(root)
        XCTAssertEqual(try item(source, file: renamed)["favorite"] as? Bool, true)
        try FileManager.default.removeItem(atPath: root + "/" + NativeCatalog.catalogName)
        let restored = try scan(root)
        let recovered = try item(restored, file: renamed)
        XCTAssertEqual(recovered["favorite"] as? Bool, true)
        let restoredAsset = try XCTUnwrap(recovered["asset_id"] as? Int64)
        let target = path + "/精品目标"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        let destination = try scan(target)
        let moved = try run("move-video", restored, restoredAsset.description, destination, "--", renamed)
        XCTAssertNil(moved["warning"])
        let movedFile = "改名.mp4"
        let movedVideo = try item(destination, file: movedFile)
        XCTAssertEqual(movedVideo["favorite"] as? Bool, true)
        let movedAsset = try XCTUnwrap(movedVideo["asset_id"] as? Int64)
        XCTAssertEqual(try run("set-favorite", "--", destination, movedAsset.description, movedFile)["favorite"] as? Bool, false)
        XCTAssertEqual(try run("browse", "--source", destination, "--favorites", "--", "")["total"] as? Int, 0)
        try FileManager.default.removeItem(atPath: target + "/" + NativeCatalog.catalogName)
        XCTAssertEqual(try run("browse", "--source", try scan(target), "--favorites", "--", "")["total"] as? Int, 0)
    }

    func testSwitchAndSaveWhileAnotherLibraryScans() throws {
        let target = try scan(folder("标签工作"))
        let pending = try folder("后台扫描")
        let discovered = DispatchSemaphore(value: 0)
        let continueScan = DispatchSemaphore(value: 0)
        let complete = expectation(description: "resumed scan")
        let backend = try XCTUnwrap(catalog)
        DispatchQueue.global(qos: .utility).async {
            defer { complete.fulfill() }
            do {
                _ = try backend.execute(["scan", pending], input: nil, progress: { message in
                    if message.contains("正在后台创建索引") {
                        discovered.signal()
                        _ = continueScan.wait(timeout: .now() + 10)
                    }
                }, cancelled: {})
            } catch { XCTFail(error.localizedDescription) }
        }
        XCTAssertEqual(discovered.wait(timeout: .now() + 5), .success)
        let start = Date()
        defer { continueScan.signal() }
        XCTAssertEqual(try run("browse", "--source", target)["total"] as? Int, 1)
        _ = try tag(target, "扫描期间保存")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let paused = try run("pause-scan", pending)
        XCTAssertEqual(paused["paused"] as? Bool, true)
        continueScan.signal()
        wait(for: [complete], timeout: 6)
        XCTAssertEqual(try run("pending-scans")["pausedFolders"] as? [String], [pending])
        let scan = try run("scan", pending)
        XCTAssertEqual((scan["indexed"] as? Int ?? 0) + (scan["reused"] as? Int ?? 0), 1)
    }

    func testMovingWithinLibraryWritesDestinationBackupAndRecoversFromIt() throws {
        let root = try folder("库内移动")
        let source = try scan(root)
        let mark = try tag(source, "海边", time: 3.25)
        let cover = try tag(source, ManualMark.coverLabel, time: 5.5)
        let asset = try XCTUnwrap(item(source)["asset_id"] as? Int64)
        _ = try run("set-favorite", "--favorite", "--", source, asset.description, "下层/样片.mp4")
        let target = root + "/新 目录/深层"
        let relative = "新 目录/深层/改名.mp4"
        let destinationBackup = target + "/" + NativeCatalog.backupName
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: root + "/下层/样片.mp4", toPath: root + "/" + relative)

        // A conflicting file must survive the scan. The committed location
        // and its pending backup remain available even if the backup fails.
        let conflict = Data("同名文件".utf8)
        try conflict.write(to: URL(fileURLWithPath: destinationBackup))
        XCTAssertThrowsError(try run("scan", root))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: destinationBackup)), conflict)
        XCTAssertEqual(try item(source, file: relative)["asset_id"] as? Int64, asset)
        try FileManager.default.removeItem(atPath: destinationBackup)
        let resumed = try run("scan", "--resume-pending", root)
        XCTAssertEqual(resumed["indexed"] as? Int, 0)
        let side = try CatalogDatabase(destinationBackup, readOnly: true)
        let marks = try side.rows("SELECT id,time FROM library_marks WHERE id IN (?,?) ORDER BY time",
                                  [.text(mark.id), .text(cover.id)])
        XCTAssertEqual(marks.map { $0.string("id") }, [mark.id, cover.id])
        XCTAssertEqual(marks.compactMap { $0["time"]?.json as? Double }, [3.25, 5.5])
        XCTAssertEqual(try item(source, file: relative)["favorite"] as? Bool, true)
        XCTAssertTrue(NativeCatalog.exists(root + "/下层/" + NativeCatalog.backupName))

        let primary = root + "/" + NativeCatalog.catalogName
        let rootCopy = try CatalogDatabase(root + "/" + NativeCatalog.backupName)
        try rootCopy.run("DELETE FROM library_marks")
        try FileManager.default.removeItem(atPath: primary)
        let rebuilt = try scan(root)
        let restored = try item(rebuilt, file: relative)
        XCTAssertEqual(restored["favorite"] as? Bool, true)
        let restoredMarks = try XCTUnwrap(restored["manual_marks"] as? [[String: Any]])
        XCTAssertEqual(Set(restoredMarks.compactMap { $0["id"] as? String }), [mark.id, cover.id])
        XCTAssertEqual(try run("tag-list", rebuilt)["mark_counts"] as? [String: Int], ["海边": 1])
    }

    func testRescanRepairsOlderMoveWhoseDestinationWasAlreadyIndexed() throws {
        let root = try folder("旧版已完成移动")
        let source = try scan(root)
        let mark = try tag(source, "旧版标记")
        let target = root + "/目标"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        try FileManager.default.moveItem(atPath: root + "/下层/样片.mp4", toPath: target + "/样片.mp4")
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        let stamp = try VideoFileStamp.read(target + "/样片.mp4")
        try db.run("""
            UPDATE locations SET relative_path='目标/样片.mp4', device=?,inode=?,modified_ns=?,changed_ns=?
            """, stamp.values)
        let result = try run("scan", root)
        XCTAssertEqual(result["indexed"] as? Int, 0)
        XCTAssertEqual(result["reused"] as? Int, 1)
        let side = try CatalogDatabase(target + "/" + NativeCatalog.backupName, readOnly: true)
        XCTAssertEqual(try side.rows("SELECT id FROM library_marks").map { $0.string("id") }, [mark.id])
        XCTAssertTrue(try db.rows("SELECT 1 FROM pending_scan_mark_backups").isEmpty)
    }

    func testFinderMoveAndDragPreserveMark() throws {
        let origin = try folder("来源")
        let destination = try folder("目标", video: "对照.mov")
        let a = try scan(origin), b = try scan(destination)
        _ = try tag(a, "场景")
        try FileManager.default.moveItem(atPath: origin + "/下层/样片.mp4", toPath: destination + "/样片.mp4")
        XCTAssertEqual(try run("scan", destination)["relinked"] as? Int, 1)
        XCTAssertEqual(try run("tag-list", b)["mark_counts"] as? [String: Int], ["场景": 1])
        let asset = try XCTUnwrap(item(b, file: "样片.mp4")["asset_id"] as? Int64)
        let move = try run("move-video", b, asset.description, a, "--", "样片.mp4")
        XCTAssertEqual(move["relative_path"] as? String, "样片.mp4")
        XCTAssertNil(move["warning"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: origin + "/样片.mp4"))
        XCTAssertEqual(try run("tag-list", a)["mark_counts"] as? [String: Int], ["场景": 1])
    }

    func testWindowsSavedLibraryReappearsWithoutRescanning() throws {
        let root = try folder("随盘素材")
        let relative = "下层/样片.mp4"
        let source = try scan(root)
        let mark = try tag(source, "随盘标记")
        let cover = try tag(source, ManualMark.coverLabel, time: 5)
        let asset = try XCTUnwrap(item(source)["asset_id"] as? Int64)
        _ = try run("set-favorite", "--favorite", "--", source, asset.description, relative)

        let diskPath = root + "/" + NativeCatalog.catalogName
        let windowsRoot = #"E:\素材\随盘素材"#
        let windowsDevice: Int64 = -8_000_000_000_000_012_345
        let windowsInode: Int64 = (1 << 55) + 37
        let db = try CatalogDatabase(diskPath)
        try db.run("UPDATE sources SET root=?", [.text(windowsRoot)])
        try db.run("UPDATE locations SET device=?,inode=?", [.integer(windowsDevice), .integer(windowsInode)])
        let unmounted = path + "/临时离线"
        try FileManager.default.moveItem(atPath: root, toPath: unmounted)
        catalog.resetSummaries()
        XCTAssertEqual(try run("browse", "--source", source)["total"] as? Int, 0)
        try FileManager.default.moveItem(atPath: unmounted, toPath: root)
        catalog.resetSummaries()
        _ = try run("init")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = try catalog.execute(["browse", "--source", source], input: nil, progress: nil, cancelled: {})
        let restored = try XCTUnwrap(decoder.decode(CatalogPage.self, from: data).videos.first)
        XCTAssertEqual(restored.url.path, root + "/" + relative)
        XCTAssertEqual(restored.device, windowsDevice)
        XCTAssertEqual(restored.inode, UInt64(windowsInode))
        XCTAssertEqual(restored.coverTime, 5)
        XCTAssertEqual(restored.favorite, true)
        XCTAssertEqual(Set((restored.manualMarks ?? []).map(\.id)), [mark.id, cover.id])
        XCTAssertEqual(try run("tag-list", source)["tags"] as? [String], ["随盘标记"])
        XCTAssertEqual(try run("pending-scans")["folders"] as? [String], [])
        XCTAssertEqual(try db.rows("SELECT root FROM sources").first?.string("root"), windowsRoot)
        XCTAssertEqual(try db.rows("SELECT device FROM locations").first?.integer("device"), windowsDevice)

        let checked = try catalog.execute(["revalidate-video", "--", source, asset.description, relative],
                                          input: nil, progress: nil, cancelled: {})
        let preview = try decoder.decode(PreviewIndexResult.self, from: checked)
        XCTAssertEqual(preview.video.device, try VideoFileStamp.read(restored.url.path).device)
        let refreshed = try catalog.execute(["browse", "--source", source], input: nil, progress: nil, cancelled: {})
        XCTAssertEqual(try decoder.decode(CatalogPage.self, from: refreshed).videos.first?.coverTime, 5)

        // A conflicting native path or an unrelated on-disk catalog is still rejected.
        func assertUnavailable() throws {
            catalog.resetSummaries()
            XCTAssertEqual(try run("browse", "--source", source)["total"] as? Int, 0)
        }
        let otherRoot = try folder("其他素材")
        try CatalogDatabase(diskPath).run("UPDATE sources SET root=?", [.text(otherRoot)])
        try assertUnavailable()
        try CatalogDatabase(diskPath).run("UPDATE sources SET root=?", [.text(windowsRoot)])
        try CatalogDatabase(diskPath).run("UPDATE catalog_identity SET library_id=?", [.text(UUID().uuidString)])
        try assertUnavailable()
    }

    func testMountPathChangeRestoresIndexesAndOnlySchedulesUnfinishedScans() throws {
        let manager = FileManager.default
        let volumes = path + "/Volumes"
        let oldMount = volumes + "/TEST MEDIA DRIVE"
        let currentMount = volumes + "/ezNTFS-E69394EA"
        let mounts = OSAllocatedUnfairLock(initialState: [oldMount])
        func backend() -> NativeCatalog {
            NativeCatalog(testControl: path + "/control", volumeDirectory: volumes,
                          mountedPaths: { mounts.withLock { $0 } })
        }
        catalog = backend()
        let completed = try folder("Volumes/TEST MEDIA DRIVE/素材/已完成")
        let waiting = try folder("Volumes/TEST MEDIA DRIVE/素材/待续扫")
        let paused = try folder("Volumes/TEST MEDIA DRIVE/素材/已暂停")
        let doneID = try scan(completed), waitingID = try scan(waiting), pausedID = try scan(paused)
        let mark = try tag(doneID, "随盘标签")
        let cover = try tag(doneID, ManualMark.coverLabel, time: 9)
        let original = try item(doneID)
        let mainName = NativeCatalog.catalogName
        let backupName = NativeCatalog.backupName
        let completedDB = try CatalogDatabase(completed + "/" + mainName)
        let windows = #"E:\素材\已完成"#
        try completedDB.run("UPDATE sources SET root=?", [.text(windows)])
        let mainBytes = try Data(contentsOf: URL(fileURLWithPath: completed + "/" + mainName))
        let backupBytes = try Data(contentsOf: URL(fileURLWithPath: completed + "/" + backupName))

        let extra = waiting + "/新增.mp4"
        try Data("待继续的合成内容".utf8).write(to: URL(fileURLWithPath: extra))
        let stamp = try VideoFileStamp.read(extra)
        let waitingDB = try CatalogDatabase(waiting + "/" + mainName)
        // Windows can have recorded a different device and timestamps. Those
        // differences must not add an already indexed file to this worklist.
        try waitingDB.run("UPDATE locations SET device=device+1, changed_ns=changed_ns+1")
        try Data("扫描中新增，留到下次手动扫描".utf8)
            .write(to: URL(fileURLWithPath: waiting + "/稍后.mp4"))
        try waitingDB.run("""
            INSERT INTO pending_locations(source_id,relative_path,search_path,size_bytes,device,inode,modified_ns,changed_ns)
            SELECT id,?,?,?,?,?,?,? FROM sources
            """, [.text("新增.mp4"), .text("新增.mp4"), .integer(stamp.size)] + stamp.values)
        try catalog.setMarker(catalog.pendingMarker(try XCTUnwrap(Int64(waitingID))))
        try catalog.setMarker(catalog.scanMarker(waiting))
        try catalog.setMarker(catalog.scanMarker(paused))
        try catalog.setMarker(catalog.pauseMarker(paused))

        let shelf = path + "/disk-offline"
        try manager.moveItem(atPath: oldMount, toPath: shelf)
        mounts.withLock { $0 = [] }
        XCTAssertEqual(try run("reconnect-mounted-libraries")["reconnected"] as? [Int64], [])
        XCTAssertEqual(try run("pending-scans")["folders"] as? [String], [])
        XCTAssertEqual(try run("browse")["total"] as? Int, 0)
        try manager.moveItem(atPath: shelf, toPath: currentMount)
        mounts.withLock { $0 = [currentMount] }
        // Startup must recover persisted registrations as well as live mount events.
        catalog = backend()
        _ = try run("init")
        let newDone = currentMount + "/素材/已完成"
        let newWaiting = currentMount + "/素材/待续扫"
        let newPaused = currentMount + "/素材/已暂停"
        let recovered = try item(doneID)
        XCTAssertEqual(recovered["folder"] as? String, newDone)
        XCTAssertEqual(recovered["asset_id"] as? Int64, original["asset_id"] as? Int64)
        let records = try XCTUnwrap(recovered["manual_marks"] as? [[String: Any]])
        XCTAssertEqual(Set(records.compactMap { $0["id"] as? String }), [mark.id, cover.id])
        XCTAssertEqual(try run("tag-list", doneID)["tags"] as? [String], ["随盘标签"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: newDone + "/" + mainName)), mainBytes)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: newDone + "/" + backupName)), backupBytes)
        XCTAssertEqual(Set(try catalog.entries().map(\.root)), [newDone, newWaiting, newPaused])
        XCTAssertEqual(try run("pending-scans")["folders"] as? [String], [newWaiting])
        XCTAssertEqual(try run("pending-scans")["pausedFolders"] as? [String], [newPaused])
        XCTAssertEqual(try run("scan", newDone, "--resume-pending")["skipped"] as? Bool, true)
        XCTAssertEqual(try run("scan", newPaused, "--resume-pending")["paused"] as? Bool, true)
        XCTAssertEqual(try run("scan", newWaiting, "--resume-pending")["indexed"] as? Int, 1)
        XCTAssertEqual(try item(waitingID, file: "新增.mp4")["folder"] as? String, newWaiting)
        XCTAssertEqual(try run("browse", "--source", waitingID)["total"] as? Int, 2)
        XCTAssertEqual(try item(pausedID)["folder"] as? String, newPaused)
        XCTAssertEqual(try run("pending-scans")["folders"] as? [String], [])
        XCTAssertEqual(try run("pending-scans")["pausedFolders"] as? [String], [newPaused])
    }

    func testCleanMacDiscoversWindowsLibrariesAndKeepsTheExistingIndexes() throws {
        let volumes = path + "/Volumes"
        let mount = volumes + "/TEST MEDIA DRIVE"
        let main = NativeCatalog.catalogName
        let complete = try folder("Volumes/TEST MEDIA DRIVE/分类/项目/素材/已完成")
        let unfinished = try folder("Volumes/TEST MEDIA DRIVE/待续扫")
        let paused = try folder("Volumes/TEST MEDIA DRIVE/已暂停")
        let invalid = try folder("Volumes/TEST MEDIA DRIVE/身份冲突")
        let duplicate = try folder("Volumes/TEST MEDIA DRIVE/双份")
        let completeID = try scan(complete)
        let mark = try tag(completeID, "随盘标记")
        let cover = try tag(completeID, ManualMark.coverLabel, time: 9)
        for (root, recordedPath) in [(complete, #"E:\分类\项目\素材\已完成"#),
                                     (unfinished, "F:/待续扫"), (paused, #"\\server\share\已暂停"#),
                                     (duplicate, "F:/双份"), (invalid, "F:/身份冲突")] {
            if root != complete { _ = try scan(root) }
            try CatalogDatabase(root + "/" + main).run("UPDATE sources SET root=?", [.text(recordedPath)])
        }
        try CatalogDatabase(invalid + "/" + main)
            .run("UPDATE catalog_identity SET library_id=?", [.text(UUID().uuidString)])
        let manager = FileManager.default
        try manager.copyItem(atPath: duplicate, toPath: mount + "/双份副本")
        try manager.createSymbolicLink(atPath: mount + "/链接", withDestinationPath: complete)
        try catalog.setMarker(catalog.scanMarker(unfinished))
        try catalog.setMarker(catalog.scanMarker(paused))
        try catalog.setMarker(catalog.pauseMarker(paused))
        let before = try Data(contentsOf: URL(fileURLWithPath: complete + "/" + main))

        catalog = NativeCatalog(testControl: path + "/new-computer", volumeDirectory: volumes, mountedPaths: { [mount] })
        _ = try run("init")
        XCTAssertTrue(try catalog.entries().isEmpty)
        XCTAssertEqual((try run("discover-mounted-libraries")["discovered"] as? [Int64])?.count, 3)
        let entries = try catalog.entries()
        XCTAssertEqual(Set(entries.map(\.root)), Set([complete, unfinished, paused]))
        let imported = try XCTUnwrap(entries.first { $0.root == complete }).id.description
        let marks = try XCTUnwrap(item(imported)["manual_marks"] as? [[String: Any]])
        XCTAssertEqual(Set(marks.compactMap { $0["id"] as? String }), Set([mark.id, cover.id]))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: complete + "/" + main)), before)
        XCTAssertEqual(try run("pending-scans")["folders"] as? [String], [unfinished])
        XCTAssertEqual(try run("pending-scans")["pausedFolders"] as? [String], [paused])
        XCTAssertEqual(try run("discover-mounted-libraries")["discovered"] as? [Int64], [])

        _ = try run("remove-source", imported, complete)
        XCTAssertEqual(try run("discover-mounted-libraries")["discovered"] as? [Int64], [])
        XCTAssertFalse(try catalog.entries().contains { $0.root == complete })
        let readded = try scan(complete)
        XCTAssertEqual(try run("tag-list", readded)["tags"] as? [String], ["随盘标记"])
    }

    func testDeferredSidecarCleanupKeepsRegularVideosAndRemovesAppleDoubleRows() throws {
        let root = try folder("侧车恢复", video: "clips/._metadata.mp4")
        let normal = URL(fileURLWithPath: root + "/clips/normal.mp4")
        let legitimate = URL(fileURLWithPath: root + "/clips/._legitimate.mp4")
        try Data("regular video".utf8).write(to: normal)
        try Data("legitimate video".utf8).write(to: legitimate)
        let source = try scan(root)
        try Data([0, 5, 22, 7, 0, 2, 0, 0]).write(to: URL(fileURLWithPath: root + "/clips/._metadata.mp4"))

        _ = try run("init", "--defer-sidecar-cleanup")
        XCTAssertEqual(try run("browse", "--source", source)["total"] as? Int, 3)
        XCTAssertEqual(try run("clean-sidecar-rows")["removed"] as? Int, 1)
        XCTAssertEqual(try run("browse", "--source", source)["total"] as? Int, 2)
        XCTAssertEqual(try run("clean-sidecar-rows")["removed"] as? Int, 0)
    }

    func testMountDirectoryCacheRechecksDeepChangesOnReconnect() throws {
        let volumes = path + "/Volumes"
        let mount = volumes + "/Drive"
        let original = try folder("Volumes/Drive/Media/Existing")
        let next = try folder("Volumes/Drive/Media/Deep/Project/New")
        let currentMounts = OSAllocatedUnfairLock(initialState: [mount])
        _ = try scan(original)
        catalog = NativeCatalog(testControl: path + "/new-computer", observationVolume: { _ in
            CatalogVolumeObservation(key: "portable-drive", device: 0)
        }, volumeDirectory: volumes, mountedPaths: { currentMounts.withLock { $0 } })
        XCTAssertEqual((try run("discover-mounted-libraries")["discovered"] as? [Int64])?.count, 1)
        XCTAssertNil(try catalog.entries().first { $0.root == next })
        XCTAssertFalse(catalog.directoryListings(for: "portable-drive").isEmpty)

        currentMounts.withLock { $0 = [] }
        XCTAssertTrue((try run("discover-mounted-libraries")["discovered"] as? [Int64])?.isEmpty == true)
        _ = try catalog.createLibrary(root: next)
        currentMounts.withLock { $0 = [mount] }
        XCTAssertEqual((try run("discover-mounted-libraries")["discovered"] as? [Int64])?.count, 1)
        XCTAssertEqual(Set(try catalog.entries().map(\.root)), Set([original, next]))
    }

    func testRemountSkipsAnUnrelatedLibraryAndAmbiguousCopies() throws {
        let manager = FileManager.default
        let volumes = path + "/Volumes"
        let oldMount = volumes + "/Old"
        let newMount = volumes + "/New"
        let cloneMount = volumes + "/Copy"
        let otherMount = volumes + "/Other"
        let mounts = OSAllocatedUnfairLock(initialState: [oldMount])
        catalog = NativeCatalog(testControl: path + "/control", volumeDirectory: volumes,
                                mountedPaths: { mounts.withLock { $0 } })
        let root = try folder("Volumes/Old/素材")
        let id = try XCTUnwrap(Int64(scan(root)))
        let other = try folder("Volumes/Other/素材")
        _ = try catalog.createLibrary(root: other)
        try manager.moveItem(atPath: oldMount, toPath: newMount)
        try manager.copyItem(atPath: newMount, toPath: cloneMount)
        mounts.withLock { $0 = [newMount, cloneMount, otherMount] }
        XCTAssertEqual(try run("reconnect-mounted-libraries")["reconnected"] as? [Int64], [])
        XCTAssertEqual(try catalog.entries().first?.root, root)
        mounts.withLock { $0 = [otherMount] }
        XCTAssertEqual(try run("reconnect-mounted-libraries")["reconnected"] as? [Int64], [])
        mounts.withLock { $0 = [newMount, otherMount] }
        XCTAssertEqual(try run("reconnect-mounted-libraries")["reconnected"] as? [Int64], [id])
        XCTAssertEqual(try catalog.entries().first?.root, newMount + "/素材")
    }

    func testMountedDiscoveryRelocatesOnlyAUniqueMovedCatalogOnTheOriginalVolume() throws {
        let volumes = path + "/Volumes"
        let mount = volumes + "/Drive"
        let files = FileManager.default
        let old = try folder("Volumes/Drive/Old")
        let moved = mount + "/Archive/New"
        let duplicate = mount + "/Duplicate"
        catalog = NativeCatalog(testControl: path + "/control", volumeDirectory: volumes, mountedPaths: { [mount] })
        let source = try scan(old)
        let mark = try tag(source, "盘上标记")
        try files.createDirectory(atPath: mount + "/Archive", withIntermediateDirectories: false)
        try files.moveItem(atPath: old, toPath: moved)
        try files.createDirectory(atPath: old, withIntermediateDirectories: false)
        try files.copyItem(atPath: moved, toPath: duplicate)
        XCTAssertEqual(try run("discover-mounted-libraries")["discovered"] as? [Int64], [])
        XCTAssertEqual(try catalog.entries().first?.root, old)
        try files.removeItem(atPath: duplicate)

        XCTAssertEqual(try run("discover-mounted-libraries")["discovered"] as? [Int64], [Int64(source)!])
        XCTAssertEqual(try catalog.entries().map(\.root), [moved])
        XCTAssertEqual(try run("pending-scans")["folders"] as? [String], [])
        XCTAssertEqual((try item(source)["manual_marks"] as? [[String: Any]])?.first?["id"] as? String, mark.id)
    }

    func testWindowsPendingFileCanPreviewWhileItsScanStaysPaused() throws {
        let root = try folder("暂停的随盘素材")
        let relative = "下层/待索引.mp4"
        let source = try scan(root)
        let url = URL(fileURLWithPath: root + "/" + relative)
        try Data("合成待索引文件".utf8).write(to: url)
        let stamp = try VideoFileStamp.read(url.path)
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        let localID = try XCTUnwrap(db.rows("SELECT id FROM sources").first?.integer("id"))
        try db.run("UPDATE sources SET root=?", [.text("E:/素材/待索引")])
        try db.run("""
            INSERT INTO pending_locations(source_id,relative_path,search_path,size_bytes,device,inode,modified_ns,changed_ns)
            VALUES (?,?,?,?,0,0,?,0)
            """, [.integer(localID), .text(relative), .text(relative), .integer(stamp.size), .integer(stamp.modified)])
        try catalog.setMarker(catalog.scanMarker(root))
        try catalog.setMarker(catalog.pauseMarker(root))

        let pending = try XCTUnwrap(item(source, file: relative)["asset_id"] as? Int64)
        XCTAssertLessThan(pending, 0)
        let result = try run("revalidate-video", "--", source, pending.description, relative)
        let preview = try XCTUnwrap(result["video"] as? [String: Any])
        XCTAssertEqual(preview["asset_id"] as? Int64, pending)
        XCTAssertEqual(preview["device"] as? Int64, stamp.device)
        XCTAssertEqual(try db.rows("SELECT device FROM pending_locations").first?.integer("device"), 0)
        XCTAssertEqual(try run("pending-scans")["pausedFolders"] as? [String], [root])

        try db.run("UPDATE pending_locations SET modified_ns=modified_ns-1")
        XCTAssertThrowsError(try run("revalidate-video", "--", source, pending.description, relative))
    }

    func testAlternatePlatformsReuseTheirOwnVerifiedFileStamp() throws {
        let root = try folder("双系统素材")
        let relative = "下层/样片.mp4"
        let media = root + "/" + relative
        let stamp = try VideoFileStamp.read(media)
        let volume = CatalogVolumeObservation(key: "fixture:volume", device: stamp.device)
        catalog = NativeCatalog(testControl: path + "/control", observationVolume: { _ in volume })
        let source = try scan(root)
        let mark = try tag(source, "原视频标记")
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        let windowsDevice: Int64 = 4_000_000_000_000
        let windowsRoot = #"E:\资料"#
        try db.run("UPDATE sources SET root=?", [.text(windowsRoot)])
        try db.run("UPDATE locations SET device=?, inode=9,changed_ns=0", [.integer(windowsDevice)])

        let reused = try run("scan", root)
        XCTAssertEqual(reused["indexed"] as? Int, 0)
        XCTAssertEqual(reused["reused"] as? Int, 1)
        XCTAssertEqual(try db.rows("SELECT root FROM sources").first?.string("root"), windowsRoot)
        XCTAssertEqual(try db.rows("SELECT device FROM locations").first?.integer("device"), windowsDevice)
        XCTAssertEqual(try item(source)["device"] as? Int64, stamp.device)
        XCTAssertEqual((try item(source)["manual_marks"] as? [[String: Any]])?.first?["id"] as? String, mark.id)
        _ = try run("set-favorite", "--favorite", "--", source,
                    try XCTUnwrap(item(source)["asset_id"] as? Int64).description, relative)

        // A different volume or changed file identity cannot borrow this device's observation.
        let other = CatalogVolumeObservation(key: "fixture:other", device: stamp.device)
        catalog = NativeCatalog(testControl: path + "/control", observationVolume: { _ in other })
        XCTAssertEqual(try run("scan", root)["indexed"] as? Int, 1)
        catalog = NativeCatalog(testControl: path + "/control", observationVolume: { _ in volume })
        try Data(repeating: 42, count: Int(stamp.size)).write(to: URL(fileURLWithPath: media), options: .atomic)
        XCTAssertEqual(try run("scan", root)["indexed"] as? Int, 1)
        let replacement = try item(source)
        XCTAssertEqual((replacement["manual_marks"] as? [[String: Any]])?.count, 0)
        XCTAssertNil(replacement["favorite"])
    }

    func testBrowsePublishesVerifiedFirstPageAndProgressiveSources() throws {
        for index in (1...5).reversed() { _ = try scan(folder("分批素材-\(index)")) }
        let messages = OSAllocatedUnfairLock(initialState: [String]())
        let data = try catalog.execute(["browse"], input: nil, progress: { message in
            messages.withLock { $0.append(message) }
        }, cancelled: {})
        let snapshots = messages.withLock { $0 }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let first = try XCTUnwrap(snapshots.first)
        XCTAssertTrue(first.hasPrefix(CatalogBrowseProgress.firstPage))
        let preview = try decoder.decode(CatalogPage.self, from: Data(first.dropFirst(CatalogBrowseProgress.firstPage.count).utf8))
        XCTAssertEqual(preview.sources.map(\.name), ["分批素材-1"])
        XCTAssertEqual(preview.videos.count, 1)
        let sample = try XCTUnwrap(snapshots.first { $0.hasPrefix(CatalogBrowseProgress.sources) })
        let partial = try decoder.decode([SourceFolder].self, from: Data(sample.dropFirst(CatalogBrowseProgress.sources.count).utf8))
        XCTAssertEqual(partial.count, 4)
        let final = try decoder.decode(CatalogPage.self, from: data)
        XCTAssertEqual(final.sources.count, 5)
        XCTAssertEqual(final.videos.first?.sourceId, preview.videos.first?.sourceId)
    }

    func testSessionObservationsPromoteToPhysicalVolumeAndSurviveReconnect() throws {
        let root = try folder("稳定卷标识")
        let relative = "下层/样片.mp4"
        let first = root + "/" + relative
        let second = root + "/other.mp4"
        try Data("another fixture".utf8).write(to: URL(fileURLWithPath: second))
        let stamp = try VideoFileStamp.read(first)
        let firstMount = "fixture-initial-mount"
        let driver = "portable-driver"
        let stable = "fixture-physical-volume"
        func mounted(_ uuid: String?, physical: String?) throws -> CatalogVolumeObservation {
            try XCTUnwrap(CatalogVolumeObservation.identified(driver: driver, device: stamp.device,
                                                               mountUUID: uuid, physicalUUID: physical))
        }
        let promotedVolume = try mounted(firstMount, physical: stable)
        let physicalKey = promotedVolume.key
        let volume = OSAllocatedUnfairLock(initialState: try mounted(firstMount, physical: nil))
        catalog = NativeCatalog(testControl: path + "/control", observationVolume: { _ in volume.withLock { $0 } })
        let source = try scan(root)
        let mark = try tag(source, "原标记")
        let asset = try XCTUnwrap(item(source)["asset_id"] as? Int64)
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        try db.run("UPDATE locations SET device=device+1,changed_ns=changed_ns+1")

        volume.withLock { $0 = promotedVolume }
        _ = try run("revalidate-video", "--", source, asset.description, relative)
        XCTAssertEqual(try db.rows("SELECT volume_key FROM file_observations WHERE relative_path=? AND volume_key=?",
                                   [.text(relative), .text(physicalKey)]).count, 1)
        let promoted = try run("scan", root)
        XCTAssertEqual(promoted["indexed"] as? Int, 0)
        XCTAssertEqual(promoted["reused"] as? Int, 2)
        XCTAssertEqual(try db.rows("SELECT uuid FROM native_volume_binding").first?.string("uuid"), physicalKey)

        let reconnected = try mounted("fixture-reconnected-mount", physical: stable)
        XCTAssertEqual(reconnected.key, physicalKey)
        XCTAssertNotEqual(CatalogVolumeObservation.identified(driver: "another-driver", device: stamp.device,
                                                               mountUUID: nil, physicalUUID: stable)?.key,
                          physicalKey)
        XCTAssertNil(CatalogVolumeObservation.identified(driver: driver, device: stamp.device,
                                                         mountUUID: nil, physicalUUID: nil))
        volume.withLock { $0 = reconnected }
        let remounted = try run("scan", root)
        XCTAssertEqual(remounted["indexed"] as? Int, 0)
        XCTAssertEqual(remounted["reused"] as? Int, 2)
        XCTAssertEqual((try item(source)["manual_marks"] as? [[String: Any]])?.first?["id"] as? String, mark.id)

        try Data(repeating: 9, count: Int(stamp.size)).write(to: URL(fileURLWithPath: first), options: .atomic)
        let changed = try run("scan", root)
        XCTAssertEqual(changed["indexed"] as? Int, 1)
        XCTAssertEqual(changed["reused"] as? Int, 1)
    }

    func testRescanReusesMacStampsAfterLegacyMountUUIDChangesPartwayThroughScanning() throws {
        let root = try folder("旧挂载指纹")
        for index in 1...4 {
            try Data(repeating: UInt8(index), count: 1024 * index).write(to: URL(fileURLWithPath: root + "/样片\(index).mp4"))
        }
        let device = try VideoFileStamp.read(root + "/下层/样片.mp4").device
        let legacy = try XCTUnwrap(CatalogVolumeObservation.identified(driver: "macfuse", device: device,
                                                                       mountUUID: UUID().uuidString, physicalUUID: nil))
        let physical = try XCTUnwrap(CatalogVolumeObservation.identified(driver: "macfuse", device: device,
                                                                         mountUUID: UUID().uuidString, physicalUUID: UUID().uuidString))
        let volume = OSAllocatedUnfairLock(initialState: legacy)
        catalog = NativeCatalog(testControl: path + "/control", observationVolume: { _ in volume.withLock { $0 } })
        _ = try run("init")
        let source = try scan(root)
        let mark = try tag(source, "随盘标签")
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        try db.run("""
            INSERT INTO file_observations
            SELECT source_id,relative_path,platform,?,sha256,size_bytes,device,inode,modified_ns,changed_ns
            FROM file_observations WHERE relative_path='样片4.mp4'
            """, [.text(physical.key)])
        try db.run("UPDATE locations SET device=-1,inode=-1")
        try db.run("UPDATE file_observations SET device=device-9 WHERE volume_key=?", [.text(legacy.key)])
        volume.withLock { $0 = physical }

        let progress = OSAllocatedUnfairLock(initialState: [String]())
        let data = try catalog.execute(["scan", root], input: nil,
                                       progress: { message in progress.withLock { $0.append(message) } }, cancelled: {})
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(result["indexed"] as? Int, 0)
        XCTAssertEqual(result["reused"] as? Int, 5)
        XCTAssertEqual(progress.withLock { $0.filter { $0.hasPrefix("正在读取视频") }.count }, 2)
        XCTAssertEqual(try db.rows("SELECT relative_path FROM file_observations WHERE volume_key=?",
                                   [.text(physical.key)]).count, 5)
        XCTAssertEqual((try item(source)["manual_marks"] as? [[String: Any]])?.first?["id"] as? String, mark.id)
        let repeated = try run("scan", root)
        XCTAssertEqual(repeated["indexed"] as? Int, 0)
        XCTAssertEqual(repeated["reused"] as? Int, 5)
    }

    func testResumeAcceptsEmptyNTFSMarkersWithMultipleLinks() throws {
        let root = try folder("外置素材")
        let source = try scan(root)
        let sample = path + "/空标记"
        try Data().write(to: URL(fileURLWithPath: sample))
        try FileManager.default.linkItem(atPath: sample, toPath: catalog.scanMarker(root))
        try FileManager.default.linkItem(atPath: sample, toPath: catalog.pauseMarker(root))
        XCTAssertEqual(try run("pending-scans")["pausedFolders"] as? [String], [root])
        XCTAssertEqual(try scan(root), source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sample))
        XCTAssertFalse(FileManager.default.fileExists(atPath: catalog.pauseMarker(root)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: catalog.scanMarker(root)))

        try Data("other data".utf8).write(to: URL(fileURLWithPath: catalog.pauseMarker(root)))
        XCTAssertThrowsError(try catalog.clearMarker(catalog.pauseMarker(root)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: catalog.pauseMarker(root)))
    }
}
