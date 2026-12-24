import CoreTransferable
import Darwin
import Foundation
import UniformTypeIdentifiers

struct CatalogVideoDrag: Codable, Transferable {
    let id: String
    let token: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "local.videolibrary.indexed-video"))
            .visibility(.ownProcess)
    }
}

struct SourceFolder: Decodable, Identifiable {
    let id: Int
    let root: String
    let count: Int
    let indexedCount: Int
    var pictureUpgradeCount: Int?
    var name: String { URL(fileURLWithPath: root).lastPathComponent }
}

struct Video: Decodable, Identifiable {
    let assetId: Int
    let sourceId: Int
    let folder: String
    let relativePath: String
    var sizeBytes: Int64
    var modifiedNs: Int64
    var changedNs: Int64
    var inode: UInt64
    var device: Int64
    let frameId: Int?
    let hitTime: Double?
    let hitTimes: [Double]?
    let reviewTimes: [Double]?
    let actionUncertain: Bool?
    let duration: Double?
    let isIndexed: Bool
    var manualMarks: [ManualMark]?
    var favorite: Bool? = nil
    var id: String { "\(sourceId):\(Data(relativePath.utf8).base64EncodedString()):\(frameId ?? 0)" }
    var name: String { (relativePath as NSString).lastPathComponent }
    var source: String { URL(fileURLWithPath: folder).lastPathComponent }
    var isPending: Bool { assetId < 0 }
    var isFavorite: Bool { favorite == true }
    var customCoverTime: Double? { ManualMark.latestCover(in: manualMarks ?? [])?.time }
    var coverTime: Double? {
        if let customCoverTime { return customCoverTime }
        if let hitTime, hitTime.isFinite && hitTime >= 0 { return hitTime }
        return manualMarks?.lazy.map(\.time).filter { $0.isFinite && $0 >= 0 }.min()
    }
    var date: Date { Date(timeIntervalSince1970: Double(modifiedNs) / 1e9) }
    var size: String { ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file) }
    // File URLs are also used for in-memory cache keys. Inferring the type
    // here makes Foundation stat the source, even when no media will be read.
    var url: URL {
        URL(fileURLWithPath: folder, isDirectory: true).appending(path: relativePath, directoryHint: .notDirectory)
    }
}

struct CatalogPage: Decodable {
    var total = 0
    var page = 0
    var pageSize = 100
    var videos: [Video] = []
    var sources: [SourceFolder] = []
    var indexedAssets: Int? = nil
    var concepts: [String]? = nil
    var matchedFrames: Int? = nil
    var displayedFolder: Int? = nil
    var lastPage: Int { max(0, (total - 1) / pageSize) }
}

enum CatalogBrowseProgress {
    static let firstPage = "BROWSE_PAGE "
    static let sources = "BROWSE_SOURCES "
}

struct VisualSummary: Decodable {
    let analyzed: Int
    let failed: Int
    let frames: Int
    let missed: Int
}

struct ScanResult: Decodable {
    let indexed: Int
    let reused: Int
    let unreadable: Int
    let missing: Int
    let paused: Bool?
    let skipped: Bool?
    let relinked: Int?
    let sourceId: Int?
}

struct ScanPreview: Decodable {
    static let sourceID = -1
    static let prefix = "扫描预览 "
    let root: String
    let videos: [Video]

    var source: SourceFolder { SourceFolder(id: Self.sourceID, root: root, count: videos.count, indexedCount: 0) }
}

struct ScanRegistration: Decodable {
    static let prefix = "扫描登记 "
    let sourceId: Int
}

struct PreviewIndexResult: Decodable {
    let video: Video
    let writeWarning: String?
}

struct VideoMoveResult: Decodable { let relativePath: String; let warning: String? }
struct VideoTrashResult: Decodable { let recorded: Bool }
struct VideoFavoriteResult: Decodable { let favorite: Bool; let warning: String? }

struct StorageResult: Decodable {
    let database: String
    let previewCache: String?
}

struct ModelState: Decodable {
    let visualEnabled: Bool
}

struct ClearResult: Decodable {
    let clearedAssets: Int?
    let clearedPreviews: Int?
}

struct RemovedSource: Decodable { let removedLocations: Int }
struct ManualMark: Codable, Identifiable {
    static let coverLabel = "封面"
    // A control character keeps the storage marker outside the user tag namespace.
    static let favoriteLabel = "\u{1f}videolocator.favorite"
    let id: String
    let time: Double
    let label: String
    var updatedNs: Int64? = nil
    var isCover: Bool { label == Self.coverLabel }

    static func latestCover(in marks: [Self]) -> Self? {
        marks.lazy.filter { $0.isCover && $0.time.isFinite && $0.time >= 0 }.max {
            let left = $0.updatedNs ?? 0
            let right = $1.updatedNs ?? 0
            return left == right ? $0.time > $1.time : left < right
        }
    }
}
struct ManualMarkList: Decodable { let marks: [ManualMark] }
struct MarkCommitResult: Decodable { let marks: [ManualMark]; let currentMarks: [ManualMark]?; let warning: String? }
struct ManualTagList: Decodable { let tags: [String]; let markCounts: [String: Int]? }
struct PendingScanList: Decodable { let folders: [String]; let pausedFolders: [String] }
struct ReconnectedLibraries: Decodable { let reconnected: [Int] }
struct DiscoveredLibraries: Decodable { let discovered: [Int] }
struct SidecarCleanupResult: Decodable { let removed: Int }
struct ScanPauseResult: Decodable { let paused: Bool }
struct ManualMarkResult: Decodable { let id: String?; let deleted: Bool?; let warning: String? }
struct ManualTagResult: Decodable { let saved: Bool; let warning: String?; let copied: Int?; let skipped: Int? }

struct PythonRequired: LocalizedError {
    let description: String
    var errorDescription: String? { description }
}

struct CatalogError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

struct Catalog: Sendable {
    let testDatabase: String?
    let testControl: String?
    let isMountedVolumeProbe: Bool
    let native: NativeCatalog
    var worker: String {
        let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("VisualWorker")
        return bundled?.path ?? ""
    }

    init(arguments: [String] = CommandLine.arguments) {
        if let key = arguments.firstIndex(of: "--test-database"), arguments.indices.contains(key + 1) {
            testDatabase = arguments[key + 1]
        } else {
            testDatabase = Bundle.main.object(forInfoDictionaryKey: "VideoLibraryTestDatabase") as? String
        }
        if let key = arguments.firstIndex(of: "--test-control"), arguments.indices.contains(key + 1) {
            testControl = arguments[key + 1]
        } else {
            testControl = Bundle.main.object(forInfoDictionaryKey: "VideoLibraryTestControl") as? String
        }
        if let control = testControl, let key = arguments.firstIndex(of: "--test-mounted-volume"),
           arguments.indices.contains(key + 1), arguments[key + 1].hasPrefix("/Volumes/") {
            let target = arguments[key + 1]
            isMountedVolumeProbe = true
            native = NativeCatalog(testControl: control, mountedPaths: {
                FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [])?
                    .map(\.path).filter { $0 == target } ?? []
            })
        } else {
            isMountedVolumeProbe = false
            native = NativeCatalog(testControl: testControl)
        }
    }

    private var pythonDisabledForTesting: Bool {
        testControl != nil && Bundle.main.object(forInfoDictionaryKey: "VideoLibraryDisablePythonForTesting") as? Bool == true
    }

    func pythonForModels() throws -> String {
        if pythonDisabledForTesting { throw PythonRequired(description: CatalogRuntime.installationMessage) }
        return try CatalogRuntime().python()
    }

    func run<T: Decodable & Sendable>(_ args: [String], input: Data? = nil,
                                     priority: TaskPriority? = nil,
                                     progress: (@Sendable (String) -> Void)? = nil) async throws -> T {
        let priority = priority ?? (progress == nil && args.first != "revalidate-video" ? .userInitiated : .utility)
        let data: Data
        if testDatabase == nil, let name = args.first, NativeCatalog.nativeCommands.contains(name) {
            let task = Task.detached(priority: priority) {
                try native.execute(args, input: input, progress: progress, cancelled: { try Task.checkCancellation() })
            }
            data = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } else {
            let command = CatalogCommand()
            data = try await withTaskCancellationHandler {
                try await Task.detached(priority: priority) {
                    if pythonDisabledForTesting {
                        throw PythonRequired(description: CatalogRuntime.installationMessage)
                    }
                    let prefix = testDatabase.map { ["--db", $0] } ?? testControl.map { ["--test-control", $0] } ?? []
                    return try command.run(prefix + args, input: input, progress: progress)
                }.value
            } onCancel: { command.cancel() }
        }
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(T.self, from: data)
        } catch let error as DecodingError {
            let field: (any CodingKey)?
            switch error {
            case .keyNotFound(let key, _): field = key
            case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
                field = context.codingPath.last
            @unknown default: field = nil
            }
            let detail = field.map { "（字段 \($0.stringValue)）" } ?? ""
            throw CatalogError(text: "无法读取应用返回的数据\(detail)。")
        }
    }
}

final class CatalogCommand: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning {
            process.terminate()
        }
    }

    func run(_ args: [String], input: Data?, progress: (@Sendable (String) -> Void)?) throws -> Data {
        let runtime = CatalogRuntime()
        let executable = try runtime.python()
        let script = runtime.resources?.appendingPathComponent("video_index.py")
#if VIDEOCATOR_PACKAGED
        let scriptPath = script
#else
        let devScript = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Index/video_index.py")
        let scriptPath = runtime.requiresStandardPython
            ? script
            : script.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? devScript
#endif
        guard let scriptPath, FileManager.default.isReadableFile(atPath: scriptPath.path) else {
            throw CatalogError(text: "索引工具文件缺失，请重新构建应用。")
        }
        var command = args
        if progress != nil { command.insert("--progress", at: command.firstIndex(of: "--") ?? command.endIndex) }
        return try run(executable, arguments: runtime.flags + [scriptPath.path] + command, input: input, progress: progress)
    }

    func run(_ executable: String, arguments: [String], timeout: TimeInterval? = nil, input: Data? = nil,
             progress: (@Sendable (String) -> Void)? = nil, onOutput: ((Data) -> Void)? = nil) throws -> Data {
        let task = Process()
        let output = Pipe()
        let errors = Pipe()
        let stdin = input.map { _ in Pipe() }
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = output
        task.standardError = errors
        if let stdin { task.standardInput = stdin }
        if progress != nil || onOutput != nil { task.qualityOfService = .utility }
        try start(task)
        let deadline = timeout.map { seconds in
            let work = DispatchWorkItem { [weak self] in self?.expire(task) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: work)
            return work
        }
        defer { deadline?.cancel() }
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()

        let errorOutput = ErrorOutput()
        let drain = DispatchWorkItem {
            let pipe = errors.fileHandleForReading
            var pending = Data()
            // Handle each available pipe chunk so a short progress line can
            // enable pause before the subprocess fills a larger read buffer.
            while case let data = pipe.availableData, !data.isEmpty {
                guard let progress else {
                    if errorOutput.data.count < 8192 { errorOutput.data.append(data) }
                    continue
                }
                pending.append(data)
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending.prefix(upTo: newline)
                    if line.starts(with: Self.progressPrefix),
                       let message = try? JSONDecoder().decode(String.self, from: Data(line.dropFirst(Self.progressPrefix.count))) {
                        progress(message)
                    } else if errorOutput.data.count < 8192 {
                        errorOutput.data.append(contentsOf: line)
                        errorOutput.data.append(10)
                    }
                    pending.removeSubrange(...newline)
                }
                // A discovery event carries up to 32 paths and their file metadata.
                if pending.count > 256 * 1024 { pending.removeAll(keepingCapacity: true) }
            }
            if errorOutput.data.count < 8192 { errorOutput.data.append(pending) }
        }
        DispatchQueue.global(qos: .utility).async(execute: drain)
        if let stdin, let input {
            try? stdin.fileHandleForReading.close()
            let pipe = stdin.fileHandleForWriting
            _ = fcntl(pipe.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? pipe.write(contentsOf: input)
            try? pipe.close()
        }
        let response: Data
        if let onOutput {
            while case let data = output.fileHandleForReading.availableData, !data.isEmpty {
                onOutput(data)
            }
            response = Data()
        } else {
            response = output.fileHandleForReading.readDataToEndOfFile()
        }
        task.waitUntilExit()
        drain.wait()
        lock.lock()
        let wasCancelled = cancelled
        let didTimeOut = timedOut
        process = nil
        lock.unlock()
        if wasCancelled { throw CancellationError() }
        if didTimeOut { throw CatalogError(text: "依赖检查超时，请重新检查。") }
        guard task.terminationStatus == 0 else {
            let description = String(decoding: errorOutput.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let responseMessage = String(decoding: response, as: UTF8.self)
            throw CatalogError(text: description.isEmpty
                ? (responseMessage.isEmpty ? "索引操作失败。" : responseMessage) : description)
        }
        return response
    }

    private static let progressPrefix = Data("PROGRESS ".utf8)

    private func expire(_ task: Process) {
        lock.lock()
        defer { lock.unlock() }
        guard process === task, task.isRunning else { return }
        timedOut = true
        kill(task.processIdentifier, SIGKILL)
    }

    private func start(_ task: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try task.run()
        process = task
    }
}

struct CatalogRuntime: Sendable {
    static var supportsVisualSearch: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    static let downloadURL = URL(string: "https://www.python.org/downloads/release/python-31410/")!
    static let installationMessage = "画面检索需要 macOS 版 Python 3.14。安装后点「重新检查」。素材库、视频预览和手动标签可直接使用。"
    private static let installedPython = InstalledPython()
    let resources: URL?
    let requiresStandardPython: Bool

    init(resources: URL? = Bundle.main.resourceURL) {
        self.resources = resources
        requiresStandardPython = Bundle.main.object(forInfoDictionaryKey: "VideoLibraryManagedComponents") as? Bool == true || (resources.map {
            FileManager.default.isReadableFile(atPath: $0.appendingPathComponent("component-catalog.json").path)
        } ?? false)
    }

    var flags: [String] { ["-E", "-s", "-B", "-S"] }

    var requirement: String {
        requiresStandardPython ? Self.installationMessage : "此开发构建需要 Python 3.9 或更新版本。"
    }

    func python() throws -> String {
        try Self.installedPython.find(for: self)
    }

}

private final class InstalledPython: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: [Bool: String] = [:]

    func find(for runtime: CatalogRuntime) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let needsModel = runtime.requiresStandardPython
        let fm = FileManager.default
        if let path = cached[needsModel], fm.isExecutableFile(atPath: path) { return path }
        let versioned = ["/Library/Frameworks/Python.framework/Versions/3.14/bin/python3.14",
                         "/opt/homebrew/opt/python@3.14/bin/python3.14", "/opt/homebrew/bin/python3.14",
                         "/usr/local/bin/python3.14", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        let candidates = needsModel ? versioned : versioned + ["/usr/bin/python3"]
        let test = needsModel
            ? "sys.version_info[:2] == (3, 14) and platform.machine() == 'arm64' and not sysconfig.get_config_var('Py_GIL_DISABLED')"
            : "sys.version_info >= (3, 9)"
        let script = "import sys, platform, sysconfig, sqlite3; sys.exit(0 if \(test) else 1)"
        var inspected = Set<String>()
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            guard inspected.insert(resolved).inserted else { continue }
            if (try? CatalogCommand().run(candidate, arguments: runtime.flags + ["-c", script], timeout: 3)) != nil {
                cached[needsModel] = candidate
                return candidate
            }
        }
        throw PythonRequired(description: runtime.requirement)
    }
}

private final class ErrorOutput: @unchecked Sendable {
    // Written by one work item and read after the work item completes.
    var data = Data()
}
