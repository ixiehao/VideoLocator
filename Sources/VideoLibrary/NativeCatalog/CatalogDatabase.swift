import Darwin
import DiskArbitration
import Foundation
import SQLite3

enum SQLValue: ExpressibleByIntegerLiteral, ExpressibleByStringLiteral {
    case integer(Int64), real(Double), text(String), blob(Data), null

    init(integerLiteral value: Int64) { self = .integer(value) }
    init(stringLiteral value: String) { self = .text(value) }

    var int: Int64 { if case let .integer(value) = self { return value }; return 0 }
    var string: String { if case let .text(value) = self { return value }; return "" }
    var json: Any {
        switch self {
        case .integer(let value): return value
        case .real(let value): return value
        case .text(let value): return value
        case .blob(let value): return value.base64EncodedString()
        case .null: return NSNull()
        }
    }
}

typealias SQLRow = [String: SQLValue]

extension SQLRow {
    func integer(_ name: String) -> Int64 { self[name]?.int ?? 0 }
    func string(_ name: String) -> String { self[name]?.string ?? "" }
    func values(_ names: String...) -> [SQLValue] { names.map { self[$0] ?? .null } }
    var json: [String: Any] { mapValues(\.json) }
}

struct CatalogSQLiteError: LocalizedError {
    let database: String
    let operation: String
    let resultCode: Int32
    let systemCode: Int32
    let reason: String

    var mayPreventIndexWrite: Bool {
        [SQLITE_READONLY, SQLITE_CANTOPEN, SQLITE_PERM, SQLITE_IOERR,
         SQLITE_FULL, SQLITE_BUSY, SQLITE_LOCKED].contains(resultCode & 0xff)
    }

    var errorDescription: String? {
        let system = mayPreventIndexWrite && systemCode != 0 ? " · 系统错误 \(systemCode)" : ""
        if [SQLITE_READONLY, SQLITE_CANTOPEN].contains(resultCode & 0xff) {
            return "无法访问或写入素材库索引，请检查磁盘连接与写入权限。\n\(database) · \(operation) · SQLite \(resultCode)\(system)"
        }
        return "素材库 SQLite 操作失败（\(database) · \(operation) · 扩展码 \(resultCode)\(system)）\n\(reason)"
    }
}

final class CatalogDatabase {
    private let handle: OpaquePointer
    private let databaseName: String
    private let reuseStatements: Bool
    private var statements: [String: OpaquePointer] = [:]
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ path: String, readOnly: Bool = false, reuseStatements: Bool = false) throws {
        self.reuseStatements = reuseStatements
        let name = path == ":memory:" ? "内存索引" : URL(fileURLWithPath: path).lastPathComponent
        databaseName = name
        // Writable managed indexes use matching descriptor access modes to
        // avoid EBADF from Apple's unix VFS. A read-only mount can open the
        // database directly for reading, without an attempted write-open.
        let managedIndex = name == NativeCatalog.catalogName || name == NativeCatalog.backupName
        if path != ":memory:" {
            try Self.checkFile(path, portableIndex: managedIndex)
            for suffix in ["-wal", "-shm", "-journal"] {
                try Self.checkFile(path + suffix, optional: true, portableIndex: managedIndex)
            }
        }
        var database: OpaquePointer?
        let mountedReadOnly = readOnly && managedIndex && path.hasPrefix("/Volumes/")
            && NativeCatalog.indexWarningForReadOnlyVolume(at: path) != nil
        let mode = readOnly && (!managedIndex || mountedReadOnly) ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let status = sqlite3_open_v2(path, &database, mode | SQLITE_OPEN_NOFOLLOW, nil)
        guard status == SQLITE_OK, let database else {
            let error = Self.failure(database, database: name, operation: "打开", fallback: status)
            if let database { sqlite3_close(database) }
            throw error
        }
        handle = database
        sqlite3_busy_timeout(handle, 4_000)
        if readOnly { try script("PRAGMA query_only=ON") }
        try script("PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY; PRAGMA trusted_schema=OFF;")
        sqlite3_create_function_v2(handle, "vl_fold", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, values in
            guard let values, let text = sqlite3_value_text(values[0]) else { sqlite3_result_null(context); return }
            NativeCatalog.normalize(String(cString: text)).withCString {
                sqlite3_result_text(context, $0, -1, CatalogDatabase.transient)
            }
        }, nil, nil, nil)
    }

    func registerFileSort() throws {
        let collation = sqlite3_create_collation_v2(handle, "vl_finder", SQLITE_UTF8, nil, { _, leftLength, left, rightLength, right in
            let lhs = String(decoding: UnsafeRawBufferPointer(start: left, count: Int(leftLength)), as: UTF8.self)
            let rhs = String(decoding: UnsafeRawBufferPointer(start: right, count: Int(rightLength)), as: UTF8.self)
            return Int32(lhs.localizedStandardCompare(rhs).rawValue)
        }, nil)
        guard collation == SQLITE_OK else {
            throw Self.failure(handle, database: databaseName, operation: "排序", fallback: collation)
        }
        let function = sqlite3_create_function_v2(handle, "vl_path_component", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                                                  nil, { context, _, values in
            guard let values, let text = sqlite3_value_text(values[0]) else { sqlite3_result_null(context); return }
            let path = String(cString: text) as NSString
            let component = sqlite3_value_int(values[1]) == 0 ? path.lastPathComponent : path.deletingLastPathComponent
            component.withCString { sqlite3_result_text(context, $0, -1, CatalogDatabase.transient) }
        }, nil, nil, nil)
        guard function == SQLITE_OK else {
            throw Self.failure(handle, database: databaseName, operation: "排序", fallback: function)
        }
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(handle)
    }

    static func checkFile(_ path: String, optional: Bool = false, portableIndex: Bool = false) throws {
        var info = stat()
        let result = lstat(path, &info)
        if optional && result != 0 && errno == ENOENT { return }
        guard result == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 || (portableIndex && info.st_nlink > 1 && isNTFSVolume(path)) else {
            throw CatalogError(text: "索引路径不可用或不是普通文件：\(path)")
        }
    }

    private static func isNTFSVolume(_ path: String) -> Bool {
        var mount = statfs()
        guard statfs(path, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        let fileSystem = withUnsafeBytes(of: &mount.f_fstypename) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        if fileSystem == "ntfs" { return true }
        let device = withUnsafeBytes(of: &mount.f_mntfromname) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard device.hasPrefix("/dev/disk"), let session = DASessionCreate(nil),
              let disk = DADiskCreateFromBSDName(nil, session, device),
              let description = DADiskCopyDescription(disk) as NSDictionary? else { return false }
        return (description[kDADiskDescriptionVolumeKindKey] as? String) == "ntfs"
    }

    private static func failure(_ handle: OpaquePointer?, database: String, operation: String,
                                fallback: Int32) -> CatalogSQLiteError {
        let code = handle.map(sqlite3_extended_errcode) ?? fallback
        let message = handle.flatMap { sqlite3_errmsg($0) } ?? sqlite3_errstr(code)
        return CatalogSQLiteError(database: database, operation: operation, resultCode: code,
                                  systemCode: handle.map(sqlite3_system_errno) ?? 0,
                                  reason: message.map { String(cString: $0) } ?? "无法读取 SQLite 错误信息。")
    }

    private static func operation(_ sql: String) -> String {
        sql.split(whereSeparator: { $0.isWhitespace || $0 == ";" }).first.map(String.init) ?? "执行"
    }

    private func failure(_ operation: String) -> CatalogSQLiteError {
        Self.failure(handle, database: databaseName, operation: operation, fallback: SQLITE_ERROR)
    }

    func script(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure(Self.operation(sql)) }
    }

    private func statement<T>(_ sql: String, _ bindings: [SQLValue], _ perform: (OpaquePointer) throws -> T) throws -> T {
        let prepared: OpaquePointer
        if let stored = statements[sql] {
            prepared = stored
        } else {
            var statement: OpaquePointer?
            let cache = reuseStatements && statements.count < 24
            guard sqlite3_prepare_v3(handle, sql, -1, cache ? UInt32(SQLITE_PREPARE_PERSISTENT) : 0, &statement, nil) == SQLITE_OK,
                  let statement else { throw failure("准备 " + Self.operation(sql)) }
            prepared = statement
            if cache { statements[sql] = prepared }
        }
        defer {
            if statements[sql] != nil {
                sqlite3_reset(prepared)
                sqlite3_clear_bindings(prepared)
            } else {
                sqlite3_finalize(prepared)
            }
        }
        guard sqlite3_bind_parameter_count(prepared) == bindings.count else {
            throw CatalogError(text: "素材库索引参数数量不匹配。")
        }
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case .integer(let value): status = sqlite3_bind_int64(prepared, index, value)
            case .real(let value): status = sqlite3_bind_double(prepared, index, value)
            case .text(let value): status = value.withCString {
                sqlite3_bind_text(prepared, index, $0, Int32(value.utf8.count), Self.transient)
            }
            case .blob(let value):
                status = value.isEmpty ? sqlite3_bind_zeroblob(prepared, index, 0) : value.withUnsafeBytes {
                    sqlite3_bind_blob(prepared, index, $0.baseAddress, Int32($0.count), Self.transient)
                }
            case .null: status = sqlite3_bind_null(prepared, index)
            }
            guard status == SQLITE_OK else { throw failure("绑定 " + Self.operation(sql)) }
        }
        return try perform(prepared)
    }

    @discardableResult
    func run(_ sql: String, _ bindings: [SQLValue] = []) throws -> Int {
        try statement(sql, bindings) { prepared in
            guard sqlite3_step(prepared) == SQLITE_DONE else { throw failure(Self.operation(sql)) }
            return Int(sqlite3_changes(handle))
        }
    }

    func rows(_ sql: String, _ bindings: [SQLValue] = []) throws -> [SQLRow] {
        try statement(sql, bindings) { prepared in
            let columns = (0..<sqlite3_column_count(prepared)).map { String(cString: sqlite3_column_name(prepared, $0)) }
            var result: [SQLRow] = []
            while true {
                let status = sqlite3_step(prepared)
                if status == SQLITE_DONE { return result }
                guard status == SQLITE_ROW else { throw failure(Self.operation(sql)) }
                var row: SQLRow = [:]
                for (offset, name) in columns.enumerated() {
                    let index = Int32(offset)
                    switch sqlite3_column_type(prepared, index) {
                    case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(prepared, index))
                    case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(prepared, index))
                    case SQLITE_TEXT:
                        if let text = sqlite3_column_text(prepared, index) {
                            let count = Int(sqlite3_column_bytes(prepared, index))
                            row[name] = .text(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
                        }
                    case SQLITE_BLOB:
                        if let blob = sqlite3_column_blob(prepared, index) {
                            row[name] = .blob(Data(bytes: blob, count: Int(sqlite3_column_bytes(prepared, index))))
                        }
                        else { row[name] = .blob(Data()) }
                    default: row[name] = .null
                    }
                }
                result.append(row)
            }
        }
    }

    func transaction<T>(write: Bool = true, _ perform: () throws -> T) throws -> T {
        try script(write ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try perform()
            try script("COMMIT")
            return result
        } catch {
            // An I/O error may have rolled back the connection inside SQLite.
            if sqlite3_get_autocommit(handle) == 0 { try? script("ROLLBACK") }
            throw error
        }
    }

    func publish(to destination: String) throws {
        var length: Int64 = 0
        guard let bytes = sqlite3_serialize(handle, "main", &length, 0) else { throw failure("生成索引") }
        defer { sqlite3_free(bytes) }
        let directory = (destination as NSString).deletingLastPathComponent
        var template = Array((directory + "/.videolocator-new-XXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let temporary = String(cString: template)
        defer { close(fd); unlink(temporary) }
        var offset = 0
        while offset < Int(length) {
            let count = write(fd, bytes.advanced(by: offset), Int(length) - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            offset += count
        }
        guard fsync(fd) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try NativeCatalog.publishFile(temporary, to: destination)
        let folderFD = open(directory, O_RDONLY | O_DIRECTORY)
        if folderFD >= 0 { _ = fsync(folderFD); close(folderFD) }
    }
}
