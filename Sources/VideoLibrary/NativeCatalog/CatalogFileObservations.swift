import Darwin
import DiskArbitration
import Foundation

struct CatalogVolumeObservation: Sendable {
    let key: String
    let device: Int64
    var legacyKey: String? = nil
    var legacyBinding: String? = nil
    var hasPhysicalIdentity = false

    var readableKeys: [String] { [key] + (legacyKey.map { [$0] } ?? []) }

    private static let homeDevice: dev_t? = {
        var info = stat()
        return stat(FileManager.default.homeDirectoryForCurrentUser.path, &info) == 0 ? info.st_dev : nil
    }()

    static func removable(_ root: String) -> Self? {
        var mount = statfs(), info = stat()
        guard lstat(root, &info) == 0, homeDevice != info.st_dev,
              statfs(root, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let driver = withUnsafeBytes(of: &mount.f_fstypename, utf8String)
        guard !driver.isEmpty else { return nil }
        return identified(driver: driver, device: Int64(info.st_dev),
                          mountUUID: NativeCatalog.volumeUUID(root), physicalUUID: physicalUUID(mount))
    }

    static func identified(driver: String, device: Int64, mountUUID: String?, physicalUUID: String?) -> Self? {
        let legacyKey = mountUUID.flatMap { $0.isEmpty ? nil : driver + ":" + $0.lowercased() }
        if let physicalUUID, !physicalUUID.isEmpty {
            return Self(key: driver + ":volume:" + physicalUUID.lowercased(), device: device,
                        legacyKey: legacyKey, legacyBinding: mountUUID, hasPhysicalIdentity: true)
        }
        return legacyKey.map { Self(key: $0, device: device) }
    }

    private static func utf8String(_ bytes: UnsafeRawBufferPointer) -> String {
        String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    private static func physicalUUID(_ mount: statfs) -> String? {
        var mount = mount
        let source = withUnsafeBytes(of: &mount.f_mntfromname, utf8String)
        let path = withUnsafeBytes(of: &mount.f_mntonname, utf8String)
        guard let session = DASessionCreate(nil) else { return nil }
        let device = source.hasPrefix("/dev/") ? DADiskCreateFromBSDName(nil, session, source) : nil
        guard let target = device ?? DADiskCreateFromVolumePath(nil, session, URL(fileURLWithPath: path) as CFURL),
              let description = DADiskCopyDescription(target) as NSDictionary?,
              let uuid = description[kDADiskDescriptionVolumeUUIDKey] as CFTypeRef?,
              CFGetTypeID(uuid) == CFUUIDGetTypeID() else { return nil }
        return CFUUIDCreateString(nil, (uuid as! CFUUID)) as String?
    }

    func matches(_ recorded: VideoFileStamp, _ current: VideoFileStamp) -> Bool {
        current.device == device && recorded.sameFileOnAnotherMount(current)
    }

    func present(_ stamp: VideoFileStamp, in row: SQLRow) -> SQLRow {
        var result = row
        result["device"] = .integer(device)
        for (column, value) in zip(["inode", "modified_ns", "changed_ns"], stamp.values.dropFirst()) {
            result[column] = value
        }
        return result
    }
}

struct CatalogFileObservation {
    let stamp: VideoFileStamp
    let digest: String
    let needsStableKey: Bool
}

extension NativeCatalog {
    // Optional additive table. Older clients continue to use locations.
    private static let observationsSchema = """
        CREATE TABLE IF NOT EXISTS file_observations (
            source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
            relative_path TEXT NOT NULL,
            platform TEXT NOT NULL,
            volume_key TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            size_bytes INTEGER NOT NULL,
            device INTEGER NOT NULL,
            inode INTEGER NOT NULL,
            modified_ns INTEGER NOT NULL,
            changed_ns INTEGER NOT NULL,
            PRIMARY KEY (source_id, platform, volume_key, relative_path)
        ) WITHOUT ROWID
        """

    func hasFileObservations(_ db: CatalogDatabase) throws -> Bool {
        !(try db.rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='file_observations'")).isEmpty
    }

    func fileObservations(_ db: CatalogDatabase, library: NativeLibrary, volume: CatalogVolumeObservation,
                          paths: [String]? = nil) throws -> [Data: CatalogFileObservation] {
        if paths?.isEmpty == true { return [:] }
        let keys = (paths ?? []).map(SQLValue.text)
        let volumeKeys = volume.readableKeys.map(SQLValue.text)
        let volumePlaceholders = Array(repeating: "?", count: volumeKeys.count).joined(separator: ",")
        let filter = paths.map { _ in
            "AND o.relative_path IN (" + Array(repeating: "?", count: keys.count).joined(separator: ",") + ")"
        } ?? ""
        let rows = try db.rows("""
            SELECT o.relative_path,o.volume_key,o.sha256,o.size_bytes,o.device,o.inode,o.modified_ns,o.changed_ns
            FROM file_observations o
            JOIN locations l ON l.source_id=o.source_id AND l.relative_path=o.relative_path
            JOIN assets a ON a.id=l.asset_id AND a.sha256=o.sha256 AND a.size_bytes=o.size_bytes
            WHERE o.source_id=? AND o.platform='macos' AND o.volume_key IN (\(volumePlaceholders)) \(filter)
            """, [library.key] + volumeKeys + keys)
        return Dictionary(rows.map { row in
            (Data(row.string("relative_path").utf8),
             CatalogFileObservation(stamp: VideoFileStamp(row), digest: row.string("sha256"),
                                    needsStableKey: row.string("volume_key") != volume.key))
        }, uniquingKeysWith: { first, next in first.needsStableKey ? next : first })
    }

    func fileObservation(_ db: CatalogDatabase, _ library: NativeLibrary, row: SQLRow,
                         volume: CatalogVolumeObservation) throws -> VideoFileStamp? {
        try fileObservationRecord(db, library, row: row, volume: volume)?.stamp
    }

    func fileObservationRecord(_ db: CatalogDatabase, _ library: NativeLibrary, row: SQLRow,
                               volume: CatalogVolumeObservation) throws -> CatalogFileObservation? {
        guard try hasFileObservations(db) else { return nil }
        let relative = row.string("relative_path")
        guard let observation = try fileObservations(db, library: library, volume: volume, paths: [relative])[Data(relative.utf8)],
              observation.digest == row.string("sha256") else { return nil }
        return observation
    }

    func prepareFileObservations(_ db: CatalogDatabase) throws {
        try db.script(Self.observationsSchema)
    }

    func saveFileObservation(_ db: CatalogDatabase, library: NativeLibrary, volume: CatalogVolumeObservation,
                             relative: String, stamp: VideoFileStamp, digest: String) throws {
        guard stamp.device == volume.device else { return }
        try db.run("""
            INSERT INTO file_observations
              (source_id,relative_path,platform,volume_key,sha256,size_bytes,device,inode,modified_ns,changed_ns)
            VALUES (?,?,'macos',?,?,?,?,?,?,?)
            ON CONFLICT(source_id,platform,volume_key,relative_path) DO UPDATE SET
              sha256=excluded.sha256,size_bytes=excluded.size_bytes,device=excluded.device,
              inode=excluded.inode,modified_ns=excluded.modified_ns,changed_ns=excluded.changed_ns
            """, [library.key, .text(relative), .text(volume.key), .text(digest), .integer(stamp.size)] + stamp.values)
    }
}
