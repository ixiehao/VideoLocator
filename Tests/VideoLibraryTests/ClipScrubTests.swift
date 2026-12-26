import AppKit
import AVFoundation
import Combine
import NextFramePlayerKit
import XCTest
@testable import VideoLibrary

final class ClipScrubTests: XCTestCase {
    @MainActor
    func testSharedFilmstripCommitFeedsOriginalTagTransaction() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["VL_SCRUB_TEST_VIDEO"] else {
            throw XCTSkip("Supply a local test video with VL_SCRUB_TEST_VIDEO.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/vl-shared-filmstrip-" + UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = folder.appendingPathComponent("clip.mp4")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: source)
        let bytes = try Data(contentsOf: source)
        let catalog = Catalog(arguments: ["--test-control", root.appendingPathComponent("control").path])
        _ = try catalog.native.execute(["scan", folder.path], input: nil, progress: nil, cancelled: {})
        let store = LibraryStore(catalog: catalog)
        defer { store.previewVisible = false }
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.first?.isPending == false }
        store.selectVideo(try XCTUnwrap(store.results.videos.first))
        try await waitFor { store.canSetCover }
        let session = try XCTUnwrap(store.sharedPlayback)
        XCTAssertTrue(store.player === session.player)

        store.seekPreview(8)
        store.activateSharedFilmstrip()
        session.scrub(to: 4.5, surface: .filmstripDrag)
        XCTAssertFalse(store.canSetCover)
        store.addMark("must-not-stage") {}
        XCTAssertEqual(store.currentDraftCount, 0)
        session.finishScrub(.filmstripDrag)
        try await waitFor { store.canSetCover && abs((store.previewTime ?? 0) - 4.5) < 0.001 }
        store.addMark("QA filmstrip") {}
        XCTAssertEqual(store.currentDraftCount, 1)
        XCTAssertEqual(store.sharedFilmstripMarkers.first { $0.label == "QA filmstrip" }?.time, 4.5)
        store.submitCurrentMarks()
        try await waitFor { store.currentDraftCount == 0 && store.ordinaryMarks.contains { $0.label == "QA filmstrip" } }
        XCTAssertEqual(store.ordinaryMarks.first { $0.label == "QA filmstrip" }?.time, 4.5)
        XCTAssertEqual(try Data(contentsOf: source), bytes)

        // The app's player view consumes video frames while stepping. Keep an
        // output attached throughout playback so this headless test exercises
        // the same transport path on Intel as the visible player.
        let item = try XCTUnwrap(session.player.currentItem)
        let videoOutput = AVPlayerItemVideoOutput()
        item.add(videoOutput)
        defer { item.remove(videoOutput) }
        store.seekPreview(6.0, allowApproximate: false)
        try await waitFor { !store.seekingPreview }
        store.toggleSharedPlayback()
        try await Task.sleep(for: .milliseconds(240))
        store.toggleSharedPlayback()
        let beforeStep = session.player.currentTime().seconds
        store.stepSharedPlayback(1)
        try await waitFor { !store.seekingPreview && !session.isSeeking && session.player.currentTime().seconds > beforeStep }
        let afterStep = session.player.currentTime().seconds
        XCTAssertGreaterThan(afterStep, beforeStep)
        XCTAssertLessThan(afterStep - beforeStep, 0.1)

        store.previewVisible = false
        XCTAssertNil(store.sharedPlayback)
        XCTAssertNil(session.player.currentItem)
    }
    @MainActor
    func testChosenCoverUpdatesTheThumbnailAndPersistsAfterSubmitting() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["VL_COVER_TEST_VIDEO"] else {
            throw XCTSkip("Supply a 30-second colour fixture that changes from blue to green at 5 s and to red at 10 s.")
        }
        let root = "/private/tmp/vl-chosen-cover-" + UUID().uuidString
        let media = root + "/media"
        try FileManager.default.createDirectory(atPath: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let localVideo = URL(fileURLWithPath: media + "/clip.mp4")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: localVideo)
        let originalBytes = try Data(contentsOf: localVideo)
        let catalog = Catalog(arguments: ["--test-control", root + "/control"])
        let registration = try catalog.native.execute(["scan", media], input: nil, progress: nil, cancelled: {})
        let sourceInfo = try XCTUnwrap(JSONSerialization.jsonObject(with: registration) as? [String: Any])
        let source = try XCTUnwrap(sourceInfo["source_id"] as? Int)
        for label in ["Apple", "动物"] {
            _ = try catalog.native.execute(["tag-add", "--", String(source), label], input: nil, progress: nil, cancelled: {})
        }
        let store = LibraryStore(catalog: catalog)
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.count == 1 }
        let video = try XCTUnwrap(store.results.videos.first)
        store.selectVideo(video)
        try await waitFor { store.canSetCover && store.tags.count == 2 && store.searchTags.count == 2 }
        let expectedTags = ["Apple", "动物"]
        XCTAssertEqual(store.tags, expectedTags)
        XCTAssertEqual(store.searchTags, expectedTags)
        XCTAssertEqual(store.markSuggestions, expectedTags)

        var savedCover: Double?
        for (time, component) in [(5.0, "green"), (10.0, "red")] {
            store.seekPreview(time)
            try await waitFor { store.canSetCover && abs((store.player?.currentTime().seconds ?? 0) - time) < 0.001 }
            store.addMark(ManualMark.coverLabel) {}
            XCTAssertEqual(store.currentDraftCount, 1)
            XCTAssertEqual(store.marks.first?.time, time)
            XCTAssertEqual(store.coverMark?.time, time)
            XCTAssertTrue(store.ordinaryMarks.isEmpty)
            XCTAssertEqual(store.markSuggestions, expectedTags)
            XCTAssertEqual(store.results.videos.first?.customCoverTime, savedCover)
            XCTAssertNil(ThumbnailCache.cachedSelectedCover(video, at: time))
            store.submitCurrentMarks()
            try await waitFor { store.currentDraftCount == 0 && store.results.videos.first?.customCoverTime == time }
            XCTAssertEqual(store.tags, expectedTags)
            XCTAssertEqual(store.searchTags, expectedTags)
            savedCover = time
            let displayed = try XCTUnwrap(store.results.videos.first)
            async let listing = ThumbnailCache.load(displayed, at: displayed.coverTime, cover: true)
            async let gallery = ThumbnailCache.load(displayed, at: displayed.coverTime, cover: true)
            let (thumbnail, sharedFrame) = await (listing, gallery)
            XCTAssertNotNil(sharedFrame)
            XCTAssertTrue(thumbnail === sharedFrame)
            let cgImage = try XCTUnwrap(thumbnail?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            let pixel = try XCTUnwrap(bitmap.colorAt(x: 50, y: 50)?.usingColorSpace(.deviceRGB))
            if component == "green" { XCTAssertGreaterThan(pixel.greenComponent, 0.75) }
            else { XCTAssertGreaterThan(pixel.redComponent, 0.75) }
            XCTAssertLessThan(pixel.blueComponent, 0.25)
        }
        XCTAssertEqual(store.marks.map(\.label), [ManualMark.coverLabel])
        store.deleteMark(try XCTUnwrap(store.coverMark))
        try await waitFor { store.coverMark == nil && store.results.videos.first?.customCoverTime == nil }
        XCTAssertEqual(try Data(contentsOf: localVideo), originalBytes)
        store.previewVisible = false
    }

    @MainActor
    func testMarkingAndSwitchingDoNotActivateTheResultsLoadingState() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["VL_SCRUB_TEST_VIDEO"] else {
            throw XCTSkip("Supply a local test video with VL_SCRUB_TEST_VIDEO.")
        }
        let root = "/private/tmp/vl-mark-switch-" + UUID().uuidString
        let folder = root + "/media"
        let files = ["first.mp4", "second.mp4"]
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        for name in files {
            try FileManager.default.copyItem(atPath: fixture, toPath: folder + "/" + name)
        }
        let secondFile = try FileHandle(forWritingTo: URL(fileURLWithPath: folder + "/" + files[1]))
        try secondFile.seekToEnd()
        try secondFile.write(contentsOf: Data([0, 0, 0, 8, 102, 114, 101, 101]))
        try secondFile.close()

        let catalog = Catalog(arguments: ["--test-control", root + "/control"])
        let scanData = try catalog.native.execute(["scan", folder], input: nil, progress: nil, cancelled: {})
        let registration = try XCTUnwrap(JSONSerialization.jsonObject(with: scanData) as? [String: Any])
        let source = try XCTUnwrap(registration["source_id"] as? Int)
        let db = try CatalogDatabase(folder + "/" + NativeCatalog.catalogName)
        let label = "工作标签"
        for row in try db.rows("SELECT asset_id,relative_path FROM locations") {
            let mark = ManualMark(id: UUID().uuidString.lowercased(), time: 2, label: label)
            let data = try JSONEncoder().encode([mark])
            _ = try catalog.native.execute(["mark-commit", "--asset", String(row.integer("asset_id")), "--", String(source),
                                           row.string("relative_path")], input: data, progress: nil, cancelled: {})
        }

        let store = LibraryStore(catalog: catalog)
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.count == 2 }
        store.query = label
        try await waitFor { !store.isLoadingResults && store.results.matchedFrames == 2 }
        let first = try XCTUnwrap(store.results.videos.first { $0.name == files[0] })
        let second = try XCTUnwrap(store.results.videos.first { $0.name == files[1] })
        store.selectVideo(first)
        try await waitFor { store.canBrowseFrames }
        let firstPlayer = try XCTUnwrap(store.player)

        var sawLoading = false
        let updates = store.$isLoadingResults.sink { if $0 { sawLoading = true } }
        defer { updates.cancel() }
        for _ in 0..<6 { store.addMark(label) {} }
        store.addMark(ManualMark.coverLabel) {}
        XCTAssertEqual(store.currentDraftCount, 7)
        let latest = try XCTUnwrap(store.latestOrdinaryDraft)
        XCTAssertEqual(latest.label, label)
        XCTAssertTrue(store.ordinaryMarks.contains { $0.id == latest.id })
        XCTAssertTrue(store.currentDraftIDs.contains(latest.id))
        XCTAssertEqual(first.manualMarks?.filter { $0.label == label }.count, 1)
        XCTAssertNil(store.results.videos.first { $0.id == first.id }?.customCoverTime)
        XCTAssertTrue(store.player === firstPlayer)
        XCTAssertFalse(store.isSubmittingMarks)

        store.selectVideo(second)
        XCTAssertEqual(store.selectedVideo, second.id)
        XCTAssertTrue(store.loadingPreview)
        try await waitFor { store.canBrowseFrames && store.selectedVideo == second.id }
        let secondPlayer = try XCTUnwrap(store.player)
        try await waitFor { !store.isSubmittingMarks && store.results.matchedFrames == 8 }
        XCTAssertEqual(store.results.videos.count, 2)
        XCTAssertEqual(store.results.videos.first { $0.id == first.id }?.customCoverTime, 2)
        XCTAssertEqual(store.selectedVideo, second.id)
        XCTAssertTrue(store.player === secondPlayer)
        XCTAssertFalse(sawLoading)
        store.previewVisible = false
    }

    func testBackgroundReadWaitsForItsVolumeAndCanBeCancelled() async throws {
        let priority = DiskReadPriority()
        priority.begin(on: 1)
        let entered = expectation(description: "Same-volume reader reached the checkpoint")
        let otherVolume = expectation(description: "An independent volume can continue")
        let finished = DispatchSemaphore(value: 0)
        let sameVolume = Task.detached {
            defer { finished.signal() }
            var firstCheck = true
            try priority.wait(on: 1) {
                if firstCheck { entered.fulfill(); firstCheck = false }
                try Task.checkCancellation()
            }
        }
        let independent = Task.detached {
            try priority.wait(on: 2, checking: {})
            otherVolume.fulfill()
        }
        await fulfillment(of: [entered, otherVolume], timeout: 2)
        XCTAssertEqual(finished.wait(timeout: .now()), .timedOut)
        sameVolume.cancel()
        do {
            try await sameVolume.value
            XCTFail("A cancelled reader should leave the queue before the player finishes.")
        } catch is CancellationError {}
        priority.end(on: 1)
        try await independent.value
        try priority.wait(on: 1, checking: {})
    }

    func testCompatibleOpeningCacheUsesFileRevisionAndExactTime() {
        var file = Video(assetId: 1, sourceId: 1, folder: "/private/tmp", relativePath: UUID().uuidString + ".mkv",
                         sizeBytes: 12, modifiedNs: 1, changedNs: 1, inode: 1, device: 1, frameId: nil,
                         hitTime: nil, hitTimes: nil, reviewTimes: nil, actionUncertain: nil, duration: nil,
                         isIndexed: false, manualMarks: nil)
        let image = NSImage(size: NSSize(width: 32, height: 18))
        CompatibleOpeningFrames.store(image, duration: 10, for: file, at: 1.0001)
        XCTAssertTrue(CompatibleOpeningFrames.image(for: file, at: 1.0001)?.image === image)
        XCTAssertNil(CompatibleOpeningFrames.image(for: file, at: 1.0002))
        file.modifiedNs += 1
        XCTAssertNil(CompatibleOpeningFrames.image(for: file, at: 1.0001))
    }

    func testOrdinaryTagsKeepTheirAlphabeticalOrder() {
        let labels = ["香蕉", "Zebra", "苹果", "海边", "Apple", "桌面", "A组", "ápple"]
        let expected = ["Apple", "ápple", "A组", "海边", "苹果", "香蕉", "Zebra", "桌面"]
        XCTAssertEqual(TagOrder.sorted(labels), expected)
        XCTAssertEqual(TagOrder.sorted(labels.reversed()), expected)
    }

    @MainActor
    func testFirstPreviewDoesNotWaitForFileIdentityAndRestoresMarksAfterChecking() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["VL_SCRUB_TEST_VIDEO"] else {
            throw XCTSkip("Supply a local test video with VL_SCRUB_TEST_VIDEO.")
        }
        let root = "/private/tmp/vl-open-" + UUID().uuidString
        let folder = root + "/media"
        let file = URL(fileURLWithPath: folder + "/sample.mp4")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: file)

        let catalog = Catalog(arguments: ["--test-control", root + "/control"])
        let scanData = try catalog.native.execute(["scan", folder], input: nil, progress: nil, cancelled: {})
        let registration = try XCTUnwrap(JSONSerialization.jsonObject(with: scanData) as? [String: Any])
        let source = try XCTUnwrap(registration["source_id"] as? Int)
        let db = try CatalogDatabase(folder + "/" + NativeCatalog.catalogName)
        let asset = try XCTUnwrap(db.rows("SELECT asset_id FROM locations").first).integer("asset_id")
        let mark = ManualMark(id: UUID().uuidString.lowercased(), time: 2, label: "原有标签")
        let data = try JSONEncoder().encode([mark])
        _ = try catalog.native.execute(["mark-commit", "--asset", String(asset), "--", String(source), "sample.mp4"],
                                       input: data, progress: nil, cancelled: {})
        try db.run("UPDATE locations SET modified_ns=modified_ns-1000000000")

        let store = LibraryStore(catalog: catalog)
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.count == 1 }
        store.selectVideo(try XCTUnwrap(store.results.videos.first))
        try await waitFor { store.canBrowseFrames }
        XCTAssertTrue(store.checkingPreviewIndex)
        XCTAssertTrue(store.marks.isEmpty)
        store.addMark("未确认的标签") { XCTFail("Do not edit marks until the file is verified.") }
        try await waitFor { !store.checkingPreviewIndex && store.marks.map(\.id) == [mark.id] }
        XCTAssertNil(store.previewError)
        store.previewVisible = false

        // Change one byte near the end, leaving the file size and first frame readable.
        let handle = try FileHandle(forUpdating: file)
        let end = try handle.seekToEnd()
        try handle.seek(toOffset: end - 1)
        let byte = try XCTUnwrap(try handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: end - 1)
        try handle.write(contentsOf: Data([byte ^ 1]))
        try handle.close()
        store.previewVisible = true
        try await waitFor { store.previewError != nil }
        XCTAssertNil(store.player)
        XCTAssertTrue(store.marks.isEmpty)
        XCTAssertNil(store.stillPreview)
        store.previewVisible = false
    }

    @MainActor
    func testFailedMetadataWriteKeepsPlayerAndExistingMarksUntilRetry() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["VL_SCRUB_TEST_VIDEO"] else {
            throw XCTSkip("Supply a local test video with VL_SCRUB_TEST_VIDEO.")
        }
        let root = "/private/tmp/vl-preview-write-" + UUID().uuidString
        let folder = root + "/media"
        let fm = FileManager.default
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            try? fm.removeItem(atPath: root)
        }
        try fm.copyItem(atPath: fixture, toPath: folder + "/sample.mp4")
        let catalog = Catalog(arguments: ["--test-control", root + "/control"])
        func execute(_ arguments: [String], input: Data? = nil) throws -> Data {
            try catalog.native.execute(arguments, input: input, progress: nil, cancelled: {})
        }
        let summary = try JSONDecoder().decode([String: Int64].self, from: execute(["scan", folder]))
        let source = try XCTUnwrap(summary["source_id"])
        let db = try CatalogDatabase(folder + "/" + NativeCatalog.catalogName)
        let asset = try XCTUnwrap(db.rows("SELECT asset_id FROM locations").first).integer("asset_id")
        let mark = ManualMark(id: UUID().uuidString.lowercased(), time: 2, label: "原有标签")
        _ = try execute(["mark-commit", "--asset", asset.description, "--", source.description, "sample.mp4"],
                        input: JSONEncoder().encode([mark]))
        try db.run("UPDATE locations SET modified_ns=modified_ns-1000000000")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)

        let store = LibraryStore(catalog: catalog)
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.count == 1 }
        store.selectVideo(try XCTUnwrap(store.results.videos.first))
        try await waitFor { !store.checkingPreviewIndex && store.previewIndexWriteWarning != nil }
        let player = try XCTUnwrap(store.player)
        XCTAssertNil(store.previewError)
        XCTAssertEqual(store.ordinaryMarks.map(\.id), [mark.id])
        XCTAssertNotEqual(store.video?.fileRevision, store.previewVideo?.fileRevision)
        XCTAssertFalse(store.canSetCover)
        store.seekPreview(12.5, allowApproximate: false)
        try await waitFor { !store.seekingPreview && abs(player.currentTime().seconds - 12.5) < 0.06 }
        store.load(page: 0, reason: .refreshResults)
        try await waitFor { !store.isLoadingResults }
        XCTAssertTrue(store.player === player)

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        store.retryPreviewIndex()
        try await waitFor { store.previewIndexWriteWarning == nil && store.canSetCover }
        XCTAssertTrue(store.player === player)
        XCTAssertEqual(player.currentTime().seconds, 12.5, accuracy: 0.06)
        XCTAssertEqual(store.ordinaryMarks.map(\.id), [mark.id])
        store.addMark("恢复写入") {}
        store.submitCurrentMarks()
        try await waitFor { store.draftCount == 0 && store.ordinaryMarks.count == 2 }
        store.previewVisible = false
    }

    func testCompatibleScrubSlotsRoundAndStayInsideTheClip() {
        XCTAssertEqual(CompatiblePreview.scrubSlot(at: 0.08, duration: 2), 0)
        XCTAssertEqual(CompatiblePreview.scrubSlot(at: 0.12, duration: 2), 1)
        XCTAssertEqual(CompatiblePreview.scrubSlot(at: 1.99, duration: 2), 9)
        XCTAssertEqual(CompatiblePreview.scrubSlot(at: 0.07, duration: 0.075), 0)
        XCTAssertEqual(CompatiblePreview.scrubSlot(at: .nan, duration: 2), 0)
        XCTAssertEqual(CompatiblePreview.scrubSlot(at: 3, duration: .infinity), 0)
    }

    @MainActor
    func testCompatibleTimelineReturnsTheLastDecodableFrame() async throws {
        guard let path = ProcessInfo.processInfo.environment["VL_COMPATIBLE_SCRUB_TEST_VIDEO"],
              CompatiblePreview.isAvailable else {
            throw XCTSkip("Supply a local 24 fps fixture with distinct final frames using VL_COMPATIBLE_SCRUB_TEST_VIDEO and install FFmpeg.")
        }
        let url = URL(fileURLWithPath: path)
        let duration = await CompatiblePreview.duration(for: url)
        let length = try XCTUnwrap(duration)
        let expected = await CompatiblePreview.timelineFrame(for: url, at: length - 0.06, duration: length)
        let preceding = await CompatiblePreview.timelineFrame(for: url, at: length - 0.10, duration: length)
        let actual = await CompatiblePreview.timelineFrame(for: url, at: length - 0.01, duration: length)
        let finalImage = try XCTUnwrap(expected?.tiffRepresentation)
        XCTAssertNotEqual(finalImage, preceding?.tiffRepresentation)
        XCTAssertEqual(actual?.tiffRepresentation, finalImage)
    }

    @MainActor
    func testWheelScrubbingSettlesOnTheExactCompatibleStill() async throws {
        guard let path = ProcessInfo.processInfo.environment["VL_COMPATIBLE_SCRUB_TEST_VIDEO"],
              CompatiblePreview.isAvailable else {
            throw XCTSkip("Supply a WebM fixture with VL_COMPATIBLE_SCRUB_TEST_VIDEO and install FFmpeg.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/vl-wheel-" + UUID().uuidString, isDirectory: true)
        let media = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: path)
        try FileManager.default.copyItem(at: source, to: media.appendingPathComponent("clip.webm"))
        let catalog = Catalog(arguments: ["--test-control", root.appendingPathComponent("control").path])
        _ = try catalog.native.execute(["scan", media.path], input: nil, progress: nil, cancelled: {})
        let store = LibraryStore(catalog: catalog)
        defer { store.previewVisible = false }
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.count == 1 }
        store.selectVideo(try XCTUnwrap(store.results.videos.first))
        try await waitFor { store.canBrowseFrames && store.duration != nil }
        XCTAssertNil(store.player)
        let duration = try XCTUnwrap(store.duration)
        let target = duration * 0.425
        store.movePreviewWithWheel(by: duration * 0.875)
        store.movePreviewWithWheel(by: -duration * 0.45)
        XCTAssertTrue(store.isWheelScrubbing)
        XCTAssertEqual(try XCTUnwrap(store.previewTime), target, accuracy: 0.001)
        store.finishPreviewWheel()
        try await waitFor { !store.seekingPreview }
        XCTAssertFalse(store.isScrubbing)
        XCTAssertFalse(store.previewSeekFailed)
        let expected = await CompatiblePreview.timelineFrame(for: source, at: target, duration: duration)
        XCTAssertEqual(try XCTUnwrap(store.stillPreview?.tiffRepresentation), try XCTUnwrap(expected?.tiffRepresentation))
    }

    @MainActor
    func testCompatiblePreviewClampsSeeksToTheVideoTrackWhenAudioRunsLonger() async throws {
        guard let folder = ProcessInfo.processInfo.environment["VL_RELIABILITY_FIXTURES"],
              CompatiblePreview.isAvailable else { throw XCTSkip("Supply a WebM fixture with a longer audio track.") }
        let input = URL(fileURLWithPath: folder + "/audio-tail.webm")
        guard FileManager.default.fileExists(atPath: input.path) else { throw XCTSkip("Missing audio-tail.webm.") }
        let root = "/private/tmp/vl-audio-tail-" + UUID().uuidString
        let media = root + "/media"
        let path = media + "/clip.webm"
        try FileManager.default.createDirectory(atPath: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.copyItem(at: input, to: URL(fileURLWithPath: path))
        let catalog = Catalog(arguments: ["--test-control", root + "/control"])
        _ = try catalog.native.execute(["scan", media], input: nil, progress: nil, cancelled: {})
        let store = LibraryStore(catalog: catalog)
        defer { store.previewVisible = false }
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.count == 1 }
        store.selectVideo(try XCTUnwrap(store.results.videos.first))
        try await waitFor { store.canBrowseFrames && store.duration != nil }
        XCTAssertNil(store.player)

        store.seekPreview(18)
        try await waitFor { !store.seekingPreview }
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(try XCTUnwrap(store.duration), 3, accuracy: 0.02)
        let actual = try XCTUnwrap(store.stillPreview?.tiffRepresentation)
        let expected = await CompatiblePreview.timelineFrame(for: input, at: 2.94, duration: 3)
        XCTAssertEqual(actual, try XCTUnwrap(expected?.tiffRepresentation))
        XCTAssertFalse(store.previewSeekFailed)

        let displayedTime = store.previewTime
        try FileManager.default.moveItem(atPath: path, toPath: path + ".away")
        store.seekPreview(1)
        try await waitFor { !store.seekingPreview }
        XCTAssertTrue(store.previewSeekFailed)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.previewTime, displayedTime)
        XCTAssertEqual(store.stillPreview?.tiffRepresentation, actual)
    }

    @MainActor
    func testAQueuedPreviewUsesOnlyTheLatestPosition() async {
        let decoder = ClipScrubRequests()
        let started = expectation(description: "First frame begins decoding")
        let displayed = expectation(description: "Latest frame finishes decoding")
        let (pause, gate) = AsyncStream<Void>.makeStream()
        var rendered: [Double] = []
        let render: @MainActor (Double) async -> Void = { time in
            rendered.append(time)
            if time == 1 {
                started.fulfill()
                for await _ in pause {}
            }
            if time == 3 { displayed.fulfill() }
        }

        decoder.offer(1, interval: .zero, render: render)
        await fulfillment(of: [started], timeout: 2)
        decoder.offer(2, interval: .zero, render: render)
        decoder.offer(3, interval: .zero, render: render)
        gate.finish()
        await fulfillment(of: [displayed], timeout: 2)
        XCTAssertEqual(rendered, [1, 3])
        decoder.cancel()
    }

    @MainActor
    func testCancelDropsThePendingFrameAndAllowsAnotherDrag() async {
        let decoder = ClipScrubRequests()
        let started = expectation(description: "Initial frame is in flight")
        let displayed = expectation(description: "New gesture can decode")
        let (pause, gate) = AsyncStream<Void>.makeStream()
        var rendered: [Double] = []
        let render: @MainActor (Double) async -> Void = { time in
            rendered.append(time)
            if time == 1 {
                started.fulfill()
                for await _ in pause {}
            }
            if time == 3 { displayed.fulfill() }
        }

        decoder.offer(1, interval: .zero, render: render)
        await fulfillment(of: [started], timeout: 2)
        decoder.offer(2, interval: .zero, render: render)
        decoder.cancel()
        decoder.offer(3, interval: .zero, render: render)
        gate.finish()
        await fulfillment(of: [displayed], timeout: 2)
        XCTAssertEqual(rendered, [1, 3])
        decoder.cancel()
    }

    @MainActor
    func testLocalVideoMovesBeforeReleaseThenSeeksToTheExactTime() async throws {
        guard let path = ProcessInfo.processInfo.environment["VL_SCRUB_TEST_VIDEO"] else {
            throw XCTSkip("Supply a local video fixture of at least 20 seconds with VL_SCRUB_TEST_VIDEO.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/vl-scrub-" + UUID().uuidString, isDirectory: true)
        let media = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let videoURL = URL(fileURLWithPath: path)
        try FileManager.default.copyItem(at: videoURL, to: media.appendingPathComponent(videoURL.lastPathComponent))

        let catalog = Catalog(arguments: ["--test-control", root.appendingPathComponent("control").path])
        _ = try catalog.native.execute(["scan", media.path], input: nil, progress: nil, cancelled: {})
        let store = LibraryStore(catalog: catalog)
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.first?.isPending == false }
        store.selectVideo(try XCTUnwrap(store.results.videos.first))
        try await waitFor { store.player != nil && (store.duration ?? 0) >= 20 }
        let player = try XCTUnwrap(store.player)
        let output = AVPlayerItemVideoOutput()
        try XCTUnwrap(player.currentItem).add(output)

        store.handleTimeline(.preview(5.125))
        try await waitFor { abs(player.currentTime().seconds - 5.125) < 0.18 }
        try await waitFor { output.hasNewPixelBuffer(forItemTime: player.currentTime()) }
        XCTAssertNotNil(output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil))
        XCTAssertTrue(store.isScrubbing)
        store.handleTimeline(.preview(18.25))
        try await waitFor { abs(player.currentTime().seconds - 18.25) < 0.18 }
        try await waitFor { output.hasNewPixelBuffer(forItemTime: player.currentTime()) }
        XCTAssertNotNil(output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil))
        XCTAssertTrue(store.isScrubbing)

        store.handleTimeline(.preview(17))
        store.handleTimeline(.preview(11))
        store.handleTimeline(.release(12.375))
        try await waitFor { !store.seekingPreview && abs(player.currentTime().seconds - 12.375) < 0.001 }
        XCTAssertFalse(store.isScrubbing)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.previewSeekFailed)

        for time in [19.2, 2.125, 17.875, 7.375] {
            store.seekPreview(time, allowApproximate: false)
        }
        try await waitFor { !store.seekingPreview && abs(player.currentTime().seconds - 7.375) < 0.001 }
        XCTAssertFalse(store.previewSeekFailed)
        XCTAssertNil(store.errorMessage)

        player.play()
        try await waitFor { player.rate > 0 }
        store.handleTimeline(.preview(8))
        try await waitFor { player.rate == 0 && abs(player.currentTime().seconds - 8) < 0.18 }
        store.handleTimeline(.release(10.5))
        try await waitFor { !store.seekingPreview && player.rate > 0 }
        XCTAssertFalse(store.isScrubbing)
        store.previewVisible = false
    }

    @MainActor
    func testNativeWheelScrubbingAccumulatesAndRestoresPlayback() async throws {
        guard let path = ProcessInfo.processInfo.environment["VL_SCRUB_TEST_VIDEO"] else {
            throw XCTSkip("Supply a local MP4 fixture of at least 20 seconds with VL_SCRUB_TEST_VIDEO.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/vl-native-wheel-" + UUID().uuidString, isDirectory: true)
        let media = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: media.appendingPathComponent("clip.mp4"))
        let catalog = Catalog(arguments: ["--test-control", root.appendingPathComponent("control").path])
        _ = try catalog.native.execute(["scan", media.path], input: nil, progress: nil, cancelled: {})
        let store = LibraryStore(catalog: catalog)
        defer { store.previewVisible = false }
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.first?.isPending == false }
        store.selectVideo(try XCTUnwrap(store.results.videos.first))
        try await waitFor { store.player != nil && (store.duration ?? 0) >= 20 }
        let player = try XCTUnwrap(store.player)
        store.seekPreview(7.375, allowApproximate: false)
        try await waitFor { !store.seekingPreview && abs(player.currentTime().seconds - 7.375) < 0.001 }

        store.movePreviewWithWheel(by: 3.5)
        store.movePreviewWithWheel(by: -0.625)
        XCTAssertTrue(store.isWheelScrubbing)
        XCTAssertEqual(try XCTUnwrap(store.previewTime), 10.25, accuracy: 0.001)
        try await waitFor { abs(player.currentTime().seconds - 10.25) < 0.18 }
        store.finishPreviewWheel()
        try await waitFor { !store.seekingPreview && abs(player.currentTime().seconds - 10.25) < 0.001 }
        XCTAssertFalse(store.isScrubbing)

        // A drag on the timeline takes over from an unfinished wheel gesture.
        store.movePreviewWithWheel(by: -100)
        XCTAssertEqual(store.previewTime, 0)
        store.handleTimeline(.preview(3.5))
        store.finishPreviewWheel()
        XCTAssertTrue(store.isScrubbing)
        XCTAssertFalse(store.isWheelScrubbing)
        store.handleTimeline(.release(4.25))
        try await waitFor { !store.seekingPreview && abs(player.currentTime().seconds - 4.25) < 0.001 }

        player.play()
        try await waitFor { player.rate > 0 }
        let playbackTime = player.currentTime().seconds
        store.movePreviewWithWheel(by: 6)
        XCTAssertTrue(store.isWheelScrubbing)
        XCTAssertEqual(try XCTUnwrap(store.previewTime), playbackTime + 6, accuracy: 0.05)
        XCTAssertEqual(player.rate, 0)
        store.finishPreviewWheel()
        try await waitFor { !store.seekingPreview && player.rate > 0 }
        XCTAssertFalse(store.isScrubbing)
    }

    @MainActor
    func testLongVideosOpenBrowseAndSeekOnTheSameVolume() async throws {
        guard let folder = ProcessInfo.processInfo.environment["VL_LONG_PREVIEW_FIXTURES"],
              CompatiblePreview.isAvailable else {
            throw XCTSkip("Supply long synthetic MP4, MKV and WebM fixtures to run this disk test.")
        }
        let control = "/private/tmp/vl-long-preview-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: control) }
        let catalog = Catalog(arguments: ["--test-control", control])
        _ = try catalog.native.execute(["scan", folder], input: nil, progress: nil, cancelled: {})
        let store = LibraryStore(catalog: catalog)
        defer { store.previewVisible = false }
        store.start()
        try await waitFor { store.isReady && !store.busy && store.results.videos.count >= 3 }
        let clock = ContinuousClock()

        for name in ["long-h264.mp4", "long-h264.mkv", "long-vp9.webm"] {
            let video = try XCTUnwrap(store.results.videos.first { $0.relativePath == name })
            let opening = clock.now
            store.selectVideo(video)
            try await waitFor { store.canBrowseFrames }
            let ready = opening.duration(to: clock.now)
            try await waitFor { (store.duration ?? 0) > 1_100 }
            let duration = try XCTUnwrap(store.duration)
            let file = try XCTUnwrap(store.quickBrowseFile)
            let times = (0..<6).map { duration * (Double($0) + 0.5) / 12 }
            var first: Duration?
            var displayed: Set<Double> = []
            await ThumbnailCache.loadStrip(file, at: times, nativeAsset: store.player?.currentItem?.asset, allowDiskReads: true) { time, _ in
                if first == nil { first = opening.duration(to: clock.now) }
                displayed.insert(time)
            }
            XCTAssertEqual(displayed, Set(times), name)
            let sixFrames = opening.duration(to: clock.now)
            let dragging = clock.now
            let previous = store.stillPreview
            store.handleTimeline(.preview(25))
            store.handleTimeline(.preview(660))
            store.handleTimeline(.preview(95))
            if let player = store.player {
                try await waitFor { abs(player.currentTime().seconds - 95) < 0.18 }
            } else {
                try await waitFor { store.stillPreview !== previous }
            }
            let drag = dragging.duration(to: clock.now)
            let releasing = clock.now
            store.handleTimeline(.release(640.375))
            try await waitFor { !store.seekingPreview }
            let release = releasing.duration(to: clock.now)
            if let player = store.player {
                XCTAssertEqual(player.currentTime().seconds, 640.375, accuracy: 0.001)
            } else {
                let exact = await CompatiblePreview.timelineFrame(for: file.url, at: 640.375, duration: duration)
                XCTAssertEqual(try XCTUnwrap(store.stillPreview?.tiffRepresentation), try XCTUnwrap(exact?.tiffRepresentation))
            }
            XCTAssertFalse(store.isScrubbing)
            XCTAssertNil(store.errorMessage)
            print("LONG_PREVIEW \(name) ready=\(ready) first=\(try XCTUnwrap(first)) six=\(sixFrames) drag=\(drag) release=\(release)")
        }
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(6))
        while !condition() && clock.now < deadline {
            try await clock.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "The preview state did not catch up.", file: file, line: line)
        if !condition() { throw CancellationError() }
    }
}
