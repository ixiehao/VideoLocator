import Foundation
import XCTest
import os
@testable import VideoLibrary

final class ScanRecoveryTests: XCTestCase {
    private var directory: String!

    override func setUpWithError() throws {
        directory = "/private/tmp/vl-scan-recovery-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: directory)
    }

    func testFileStampRejectsSymlinksAnywhereInPathWhenRequested() throws {
        let folder = directory + "/原目录/子目录"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let file = folder + "/样片.mp4"
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: file))
        let directoryLink = directory + "/目录链接"
        let fileLink = directory + "/文件链接.mp4"
        try FileManager.default.createSymbolicLink(atPath: directoryLink, withDestinationPath: directory + "/原目录")
        try FileManager.default.createSymbolicLink(atPath: fileLink, withDestinationPath: file)

        let stamp = try VideoFileStamp.read(file)
        XCTAssertEqual(try VideoFileStamp.read(file, rejectPathSymlinks: true), stamp)
        let fileThroughDirectoryLink = directoryLink + "/子目录/样片.mp4"
        XCTAssertEqual(try VideoFileStamp.read(fileThroughDirectoryLink), stamp)
        XCTAssertThrowsError(try VideoFileStamp.read(fileThroughDirectoryLink, rejectPathSymlinks: true))
        XCTAssertThrowsError(try VideoFileStamp.read(fileLink, rejectPathSymlinks: true))
    }

    func testFirstScanFindsNewPendingRowsAfterLeadingCommitEmptiesWorklist() throws {
        let root = directory + "/素材"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        for index in 0..<4 {
            try Data([UInt8(index)]).write(to: URL(fileURLWithPath: root + "/\(index).mp4"))
        }
        let catalog = NativeCatalog(testControl: directory + "/control")
        let firstCommitted = DispatchSemaphore(value: 0)
        let remainingPublished = DispatchSemaphore(value: 0)
        let marker = catalog.enumerationMarker(root)
        let result = try catalog.execute(["scan", root], input: nil, progress: { message in
            if message.hasPrefix("已发现 1 个视频") {
                XCTAssertEqual(firstCommitted.wait(timeout: .now() + 3), .success)
            }
            if message.hasPrefix("已发现 4 个视频") { remainingPublished.signal() }
            if message.hasPrefix("已索引 1 个视频") {
                firstCommitted.signal()
                XCTAssertEqual(remainingPublished.wait(timeout: .now() + 3), .success)
                let deadline = Date().addingTimeInterval(3)
                while NativeCatalog.exists(marker) && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
                XCTAssertFalse(NativeCatalog.exists(marker))
            }
        }, cancelled: {})
        let status = try JSONDecoder().decode(ScanResult.self, from: result)
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName, readOnly: true)
        XCTAssertEqual(status.indexed, 4)
        XCTAssertEqual(try db.rows("SELECT count(*) AS total FROM pending_locations").first?.integer("total"), 0)
    }

    func testFirstScanDoesNotReadBufferedRowsAgainWhileWaitingForDiscovery() throws {
        let root = directory + "/素材"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        for index in 0..<4 {
            try Data([UInt8(index)]).write(to: URL(fileURLWithPath: root + "/\(index).mp4"))
        }
        let catalog = NativeCatalog(testControl: directory + "/control")
        let firstCommitted = DispatchSemaphore(value: 0)
        let heldSecondFile = OSAllocatedUnfairLock(initialState: false)
        let result = try catalog.execute(["scan", root], input: nil, progress: { message in
            if message.hasPrefix("已索引 1 个视频") { firstCommitted.signal() }
            if message.hasPrefix("已发现 1 个视频") {
                XCTAssertEqual(firstCommitted.wait(timeout: .now() + 3), .success)
                // Make the next discovery exceed the 250 ms local publish window.
                Thread.sleep(forTimeInterval: 0.3)
            }
            if message.hasPrefix("已发现 2 个视频") {
                heldSecondFile.withLock { $0 = true }
                // Leave the consumer waiting through several discovery polls.
                Thread.sleep(forTimeInterval: 0.45)
            }
        }, cancelled: {})
        XCTAssertTrue(heldSecondFile.withLock { $0 })
        XCTAssertEqual(try JSONDecoder().decode(ScanResult.self, from: result).indexed, 4)
        let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName, readOnly: true)
        XCTAssertEqual(try db.rows("SELECT count(*) AS total FROM pending_locations").first?.integer("total"), 0)
    }

    func testResumeSkipsDamagedEntriesAndProcessesRemainingWork() throws {
        let catalog = NativeCatalog(testControl: directory + "/control")
        let root = directory + "/素材"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        let original = root + "/原片.mp4"
        try Data([0]).write(to: URL(fileURLWithPath: original))
        let registration: ScanResult = try execute(catalog, ["scan", root])
        let source = try XCTUnwrap(registration.sourceId)
        let paths = ["01-截断.mp4", "02-链接.mp4", "03-离开.mp4", "04-正常.mp4"]

        do {
            let db = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
            for (index, relative) in paths.enumerated() {
                let file = root + "/" + relative
                try Data([UInt8(index + 1)]).write(to: URL(fileURLWithPath: file))
                let stamp = try VideoFileStamp.read(file)
                try db.run("""
                    INSERT INTO pending_locations(source_id,relative_path,search_path,size_bytes,device,inode,modified_ns,changed_ns)
                    SELECT id,?,?,?,?,?,?,? FROM sources
                    """, [.text(relative), .text(relative), .integer(stamp.size)] + stamp.values)
            }
        }
        try Data().write(to: URL(fileURLWithPath: root + "/" + paths[0]))
        try FileManager.default.removeItem(atPath: root + "/" + paths[1])
        try FileManager.default.createSymbolicLink(atPath: root + "/" + paths[1], withDestinationPath: original)
        try FileManager.default.removeItem(atPath: root + "/" + paths[2])
        try catalog.setMarker(catalog.scanMarker(root))

        let result: ScanResult = try execute(catalog, ["scan", root, "--resume-pending"])
        XCTAssertEqual(result.indexed, 1)
        XCTAssertEqual(result.unreadable, 2)
        XCTAssertFalse(NativeCatalog.exists(catalog.scanMarker(root)))
        let page: CatalogPage = try execute(catalog, ["browse", "--source", String(source)])
        XCTAssertEqual(Set(page.videos.map(\.relativePath)), ["原片.mp4", paths[3]])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: original)), Data([0]))
    }

    func testFirstScanRestoresChildBackupWithCaseVariantFilename() throws {
        let root = directory + "/素材"
        let child = root + "/子目录"
        try FileManager.default.createDirectory(atPath: child, withIntermediateDirectories: true)
        let catalog = NativeCatalog(testControl: directory + "/control")
        let _: ScanResult = try execute(catalog, ["scan", root])
        let entry = try XCTUnwrap(catalog.entries().first)
        let video = child + "/样片.mp4"
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: video))
        let digest = try NativeCatalog.fingerprint(video, stamp: VideoFileStamp.read(video), check: {})
        let backup = try CatalogDatabase(":memory:")
        try backup.script(CatalogSchema.portable)
        try backup.run("""
            INSERT INTO library_marks(library_id,id,sha256,time,label,updated_ns,deleted) VALUES(?,?,?,?,?,?,0)
            """, [.text(entry.libraryID), .text(UUID().uuidString.lowercased()), .text(digest), .integer(1),
                   .text("子目录备份标签"), .integer(1)])
        try backup.publish(to: child + "/" + NativeCatalog.backupName.uppercased())
        guard NativeCatalog.exists(child + "/" + NativeCatalog.backupName) else {
            throw XCTSkip("This volume does not resolve case variants of backup filenames.")
        }
        try FileManager.default.removeItem(atPath: root + "/" + NativeCatalog.catalogName)
        let recovered: ScanResult = try execute(catalog, ["scan", root])
        XCTAssertEqual(recovered.indexed, 1)
        let main = try CatalogDatabase(root + "/" + NativeCatalog.catalogName, readOnly: true)
        XCTAssertEqual(try main.rows("SELECT label FROM library_marks").map { $0.string("label") }, ["子目录备份标签"])
    }

    func testScanDoesNotRecreateChildBackupRemovedAfterEnumeration() throws {
        let root = directory + "/素材"
        let child = root + "/子目录"
        try FileManager.default.createDirectory(atPath: child, withIntermediateDirectories: true)
        for index in 0..<4 {
            try Data([UInt8(index)]).write(to: URL(fileURLWithPath: child + "/\(index).mp4"))
        }
        let backup = try CatalogDatabase(":memory:")
        try backup.script(CatalogSchema.portable)
        let backupPath = child + "/" + NativeCatalog.backupName
        try backup.publish(to: backupPath)

        let catalog = NativeCatalog(testControl: directory + "/control")
        let removed = OSAllocatedUnfairLock(initialState: false)
        _ = try catalog.execute(["scan", root], input: nil, progress: { message in
            guard message.hasPrefix("已索引 4 个视频") else { return }
            let marker = catalog.enumerationMarker(root)
            let deadline = Date().addingTimeInterval(3)
            while NativeCatalog.exists(marker) && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
            XCTAssertFalse(NativeCatalog.exists(marker))
            do {
                try FileManager.default.removeItem(atPath: backupPath)
                removed.withLock { $0 = true }
            } catch { XCTFail(error.localizedDescription) }
        }, cancelled: {})
        XCTAssertTrue(removed.withLock { $0 })
        XCTAssertFalse(NativeCatalog.exists(backupPath))
    }

    func testDiscoveryDiscardsCandidatesFromAVolumeReplacedDuringDiscovery() throws {
        let volumes = directory + "/Volumes"
        let mount = volumes + "/Shared Disk"
        let root = mount + "/便携素材"
        let ejected = directory + "/ejected"
        let unrelated = directory + "/replacement"
        let manager = FileManager.default
        try manager.createDirectory(atPath: root, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: unrelated + "/便携素材", withIntermediateDirectories: true)
        let author = NativeCatalog(testControl: directory + "/author")
        let _: ScanResult = try execute(author, ["scan", root])
        let replacement: ScanResult = try execute(author, ["scan", unrelated + "/便携素材"])
        XCTAssertNotNil(replacement.sourceId)

        let observations = OSAllocatedUnfairLock(initialState: 0)
        let movingError = OSAllocatedUnfairLock(initialState: false)
        let catalog = NativeCatalog(testControl: directory + "/reader", volumeDirectory: volumes, mountedPaths: {
            let call = observations.withLock { count in
                count += 1
                return count
            }
            if call == 2 {
                do {
                    try FileManager.default.moveItem(atPath: mount, toPath: ejected)
                    try FileManager.default.moveItem(atPath: unrelated, toPath: mount)
                } catch {
                    movingError.withLock { $0 = true }
                }
            }
            return [mount]
        })
        let first: DiscoveredLibraries = try execute(catalog, ["discover-mounted-libraries"])
        XCTAssertFalse(movingError.withLock { $0 })
        XCTAssertTrue(first.discovered.isEmpty)
        XCTAssertTrue(try catalog.entries().isEmpty)

        // A subsequent discovery can register the new volume's actual library.
        try CatalogDatabase(root + "/" + NativeCatalog.catalogName).run("UPDATE sources SET root=?", [.text("E:/便携素材")])
        let second: DiscoveredLibraries = try execute(catalog, ["discover-mounted-libraries"])
        XCTAssertEqual(second.discovered.count, 1)
    }

    func testRescanChecksBothPortableAndMainIdentityBeforeUpdating() throws {
        let root = directory + "/已登记素材"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        let catalog = NativeCatalog(testControl: directory + "/control")
        let _: ScanResult = try execute(catalog, ["scan", root])
        let registered = try XCTUnwrap(catalog.entries().first)
        let main = try CatalogDatabase(root + "/" + NativeCatalog.catalogName)
        let backup = try CatalogDatabase(root + "/" + NativeCatalog.backupName)
        let unrelated = UUID().uuidString
        func rescan() throws -> ScanResult {
            try execute(catalog, ["scan", root])
        }

        try main.run("UPDATE catalog_identity SET library_id=?", [.text(unrelated)])
        XCTAssertThrowsError(try rescan())
        XCTAssertEqual(try catalog.entries().first?.libraryID, registered.libraryID)
        try main.run("UPDATE catalog_identity SET library_id=?", [.text(registered.libraryID)])
        try backup.run("UPDATE library_identity SET library_id=?", [.text(unrelated)])
        XCTAssertThrowsError(try rescan())
        XCTAssertEqual(try catalog.entries().first?.root, root)

        try backup.run("UPDATE library_identity SET library_id=?", [.text(registered.libraryID)])
        XCTAssertEqual(try rescan().sourceId, Int(registered.id))
    }

    private func execute<Result: Decodable>(_ catalog: NativeCatalog, _ arguments: [String]) throws -> Result {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Result.self, from: catalog.execute(arguments, input: nil, progress: nil, cancelled: {}))
    }
}
