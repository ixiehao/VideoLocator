import Foundation
import XCTest
import os
@testable import VideoLibrary

final class CatalogReliabilityTests: XCTestCase {
    func testSQLiteReportsExtendedCodeAndRollsBackPartialTransaction() throws {
        let db = try CatalogDatabase(":memory:", reuseStatements: true)
        try db.script("CREATE TABLE events (id INTEGER PRIMARY KEY)")
        XCTAssertThrowsError(try db.transaction {
            try db.run("INSERT INTO events VALUES (?)", [1])
            try db.run("INSERT INTO events VALUES (?)", [1])
        }) { error in
            guard let failure = error as? CatalogSQLiteError else {
                return XCTFail("Expected SQLite diagnostics, received \(error)")
            }
            XCTAssertEqual(failure.resultCode, 1555) // SQLITE_CONSTRAINT_PRIMARYKEY
            XCTAssertEqual(failure.operation, "INSERT")
        }
        XCTAssertEqual(try db.rows("SELECT count(*) AS total FROM events").first?.integer("total"), 0)
        _ = try db.transaction { try db.run("INSERT INTO events VALUES (?)", [1]) }
        XCTAssertEqual(try db.rows("SELECT count(*) AS total FROM events").first?.integer("total"), 1)
    }

    func testManagedIndexStillRejectsLocalHardLinksAndSymlinks() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/vl-index-links-" + UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.sqlite3")
        let managed = directory.appendingPathComponent(NativeCatalog.catalogName)
        try Data("local-file".utf8).write(to: original)
        try manager.linkItem(at: original, to: managed)
        XCTAssertThrowsError(try CatalogDatabase.checkFile(managed.path, portableIndex: true))
        try manager.removeItem(at: managed)
        try manager.createSymbolicLink(at: managed, withDestinationURL: original)
        XCTAssertThrowsError(try CatalogDatabase.checkFile(managed.path, portableIndex: true))
    }

    func testManagedReadersStayQueryOnlyAndCanReadWriteProtectedFiles() throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("vl-query-only-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent(NativeCatalog.catalogName).path
        do {
            let writable = try CatalogDatabase(":memory:")
            try writable.script("CREATE TABLE events (id INTEGER PRIMARY KEY); INSERT INTO events VALUES (1)")
            try writable.publish(to: path)
        }
        do {
            let reader = try CatalogDatabase(path, readOnly: true)
            XCTAssertEqual(try reader.rows("PRAGMA query_only").first?.integer("query_only"), 1)
            XCTAssertThrowsError(try reader.run("INSERT INTO events VALUES (2)")) { error in
                XCTAssertEqual((error as? CatalogSQLiteError)?.resultCode, 8) // SQLITE_READONLY
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: path)
        let protected = try CatalogDatabase(path, readOnly: true)
        XCTAssertEqual(try protected.rows("SELECT id FROM events").first?.integer("id"), 1)
    }

    func testLeadingFilesRemainIndexedAfterFirstScanIsInterrupted() throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("vl-reliability-" + UUID().uuidString)
        let library = folder.appendingPathComponent("素材")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, modified) in [("a.mp4", 100), ("b.mp4", 120), ("c.mp4", 130), ("d.mp4", 120)] {
            let file = library.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(modified))],
                                                  ofItemAtPath: file.path)
        }
        let catalog = NativeCatalog(testControl: folder.appendingPathComponent("control").path)
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(try catalog.execute(["scan", library.path], input: nil, progress: { message in
            if message.hasPrefix("已索引 1 个视频") { interrupted.withLock { $0 = true } }
        }, cancelled: {
            if interrupted.withLock({ $0 }) { throw POSIXError(.EIO) }
        })) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }
        XCTAssertTrue(interrupted.withLock { $0 })

        let db = try CatalogDatabase(library.appendingPathComponent(NativeCatalog.catalogName).path, readOnly: true)
        XCTAssertEqual(try db.rows("SELECT count(*) AS total FROM locations").first?.integer("total"), 1)
        let pending = try catalog.execute(["pending-scans"], input: nil, progress: nil, cancelled: {})
        XCTAssertEqual((try JSONSerialization.jsonObject(with: pending) as? [String: Any])?["folders"] as? [String],
                       [library.path])
        let restarted = NativeCatalog(testControl: catalog.control)
        let resumed = try restarted.execute(["scan", library.path, "--resume-pending"], input: nil, progress: nil, cancelled: {})
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: resumed) as? [String: Any])
        XCTAssertEqual(result["indexed"] as? Int, 3)
        XCTAssertLessThanOrEqual(result["reused"] as? Int ?? 0, 2)
        XCTAssertEqual(try db.rows("SELECT count(*) AS total FROM locations").first?.integer("total"), 4)
    }
}
