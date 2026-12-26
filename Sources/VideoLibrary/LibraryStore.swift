import AppKit
import AVKit
import Combine
import Foundation
import os
import CoreMedia
import MediaPlayback
import NextFramePlayerKit

enum SearchMode: String, CaseIterable {
    case visual = "画面"
    case filename = "文件名"
    case action = "动作"
    case marks = "标记"
    static var allCases: [SearchMode] { [.marks, .filename, .visual] }
}

enum ActionKind: String, CaseIterable {
    case oral, touch, kiss, caress, manual, fingering
    case breastSex = "breast_sex"
    case cunnilingus
    case deepOral = "deep_oral"
    case rearEntry = "rear_entry"
    case anal, missionary, cowgirl
    case sixtyNine = "sixty_nine"
    case ejaculation

    var title: String {
        switch self {
        case .oral: "口交"
        case .touch: "胸部抚摸"
        case .kiss: "接吻"
        case .caress: "身体抚摸"
        case .manual: "手部刺激"
        case .fingering: "手指刺激"
        case .breastSex: "胸部刺激"
        case .cunnilingus: "口部刺激外阴"
        case .deepOral: "深入口部刺激"
        case .rearEntry: "后入姿势"
        case .anal: "肛交"
        case .missionary: "传教士姿势"
        case .cowgirl: "上位姿势"
        case .sixtyNine: "相互口部刺激"
        case .ejaculation: "射精"
        }
    }
}

enum PictureIndexScope: Equatable {
    case library, folder(Int)
}

private struct MarkTarget: Hashable {
    let source: Int
    let asset: Int
    let path: String

    init(_ video: Video) {
        source = video.sourceId
        asset = video.assetId
        path = video.relativePath
    }
}

private struct MarkSubmission {
    let target: MarkTarget
    let drafts: [ManualMark]
    var waitsForPreview: Bool
}

@MainActor
final class LibraryStore: ObservableObject {
    enum PageLoad: Equatable {
        case interactive, typing, librarySwitch, sorting, refreshResults, refreshCatalog

        var preservesPlayback: Bool { self == .sorting || self == .refreshResults || self == .refreshCatalog }
    }

    let catalog: Catalog
    @Published private(set) var results = CatalogPage()
    @Published private(set) var storage: StorageResult?
    @Published private(set) var busy = false
    @Published private(set) var scanning = false
    @Published private(set) var scanCanPause = false
    @Published private(set) var pausedScanFolders: [String] = []
    @Published private(set) var isLoadingResults = false
    @Published private(set) var pictureIndexScope: PictureIndexScope?
    @Published private(set) var analyzingActions = false
    @Published private(set) var status = "正在打开本机索引…"
    @Published var errorMessage: String?
    @Published private(set) var visualEnabled = false
    @Published var query = "" {
        didSet {
            guard oldValue != query else { return }
            guard !applyingSearchTag else { return }
            if selectedSearchTag != nil, query != selectedSearchTag {
                selectedSearchTag = nil
                if searchMode == .marks && freeTextMode != .marks { searchMode = freeTextMode }
            }
            load(page: 0, reason: .typing)
        }
    }
    @Published var searchMode = SearchMode.marks {
        didSet {
            guard !applyingSearchTag else { return }
            if searchMode != .marks { selectedSearchTag = nil }
            load(page: 0)
        }
    }
    @Published var actionKind = ActionKind.oral { didSet { load(page: 0) } }
    @Published var includeUncertainActions = true { didSet { load(page: 0) } }
    @Published var days = 0 { didSet { load(page: 0) } }
    @Published var indexedOnly = false { didSet { load(page: 0) } }
    @Published var favoritesOnly = false { didSet { if oldValue != favoritesOnly { load(page: 0) } } }
    @Published private(set) var fileSort: LibraryFileSort
    @Published private(set) var selectedFolder: Int?
    @Published private(set) var selectedVideo: String? {
        didSet {
            if oldValue != selectedVideo && !adoptingPreviewSelection {
                retainedVideo = nil
                selectedHitTime = nil
                loadPreview()
                if selectedFolder == nil { refreshCurrentTags() }
            }
        }
    }
    @Published private var selectedHitTime: Double?
    @Published var previewVisible = true { didSet { loadPreview() } }
    @Published private(set) var player: AVPlayer?
    @Published private(set) var sharedPlayback: PlaybackSession?
    @Published var sharedFilmstripRange: FilmstripRange = .whole
    @Published var hiddenFilmstripLabels: Set<String> = []
    @Published private(set) var sharedTransportBusy = false
    private var sharedPlaybackObservers: Set<AnyCancellable> = []
    private var sharedPreviewLease: DiskReadPriority.PreviewLease?
    @Published private(set) var stillPreview: NSImage?
    @Published private(set) var previewError: String?
    @Published private(set) var previewIndexWriteWarning: String?
    @Published private(set) var loadingPreview = false
    @Published private(set) var checkingPreviewIndex = false
    @Published private(set) var seekingPreview = false
    @Published private(set) var previewSeekFailed = false
    @Published private var beforeScrub: (time: Double, resumePlayback: Bool)?
    @Published private var wheelScrubTarget: TimeInterval?
    @Published private(set) var duration: TimeInterval?
    @Published private var savedMarks: [ManualMark] = []
    @Published private(set) var tags: [String] = []
    @Published private(set) var tagMarkCounts: [String: Int] = [:]
    @Published private(set) var searchTags: [String] = []
    @Published private(set) var selectedSearchTag: String?
    @Published private(set) var tagsSource: Int?
    @Published private(set) var loadingTags = false
    @Published private(set) var tagLoadError: String?
    @Published private(set) var legacyTagCount = 0
    @Published private(set) var tagNotice: String?
    @Published private(set) var savingMark = false
    @Published private var markDrafts: [MarkTarget: [ManualMark]] = [:]
    @Published private var markQueue: [MarkSubmission] = []
    @Published private var activeMarkSubmission: MarkSubmission?
    @Published private var failedMarkTargets: Set<MarkTarget> = []
    @Published private var savingFavorites: Set<MarkTarget> = []
    @Published private var movingMarkTarget: MarkTarget?

    private var pageTask: Task<Void, Never>?
    private struct PageRequest {
        let id = UUID()
        let reason: PageLoad
    }
    private var pageRequest: PageRequest?
    private var pendingPageRefresh: PageLoad?
    private var recentFirstPages: [CatalogPage] = []
    // A first page can become visible before the full registry listing has
    // been enumerated. Selected-only responses merge into the sources already
    // on screen, so they are only safe once a complete listing has arrived;
    // otherwise an early library switch would drop libraries not yet listed.
    private var hasCompleteSourceList = false
    private var requestedPage = 0
    private var previewInteractionRevision = 0
    private var previewTask: Task<Void, Never>?
    private let markingDisk = MarkingDiskKeepAlive()
    private var markingPreviewActive = false
    private var seekTask: Task<Void, Never>?
    private var seekRequestID: UUID?
    private var displayedStillTime = 0.0
    private var resumeAfterSeek = false
    private let scrubRequests = ClipScrubRequests()
    private var compatiblePrefetch: Task<Void, Never>?
    private var compatibleFrames: [Int: Data] = [:]
    private let recentCompatibleFrames: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.countLimit = 48
        return cache
    }()
    private var operation: Task<Void, Never>?
    private var operationID: UUID?
    private var ready = false
    private var previewFile: Video?
    private var resolvedURL: URL? { previewFile?.url }
    private var marksTask: Task<Void, Never>?
    private var tagsTask: Task<Void, Never>?
    private var tagLibrarySource: Int?
    private var searchTagsTask: Task<Void, Never>?
    private var searchTagsScope: Int?
    private var freeTextMode: SearchMode = .marks
    private var applyingSearchTag = false
    private var lastScanRefresh = Date.distantPast
    private var didRequestFirstIndexedRows = false
    private var pendingScansTask: Task<Void, Never>?
    private var volumeRefreshTask: Task<Void, Never>?
    private var needsSidecarCleanup = false
    private var automaticScan: String?
    private var deferredAutomaticScans = Set<String>()
    private var retainedVideo: Video?
    private var activeScanFolder: URL?
    private var activeScanListingRoot: String?
    private var scanPreview: ScanPreview?
    private var scanRegistration: Int?
    private var openLibraryBeingAdded = false
    private var adoptingPreviewSelection = false
    private let dragToken = UUID()
    private var lastEditedVideo: MarkTarget?
    private var markSubmissionTask: Task<Void, Never>?
    private var markResultsTask: Task<Void, Never>?
    private var markResultRevision = 0
    private let fileSortDefaults: UserDefaults
    private static let fileSortFieldKey = "libraryFileSortField"
    private static let fileSortDescendingKey = "libraryFileSortDescending"

    init(catalog: Catalog = Catalog(), fileSortDefaults: UserDefaults = .standard) {
        self.catalog = catalog
        self.fileSortDefaults = fileSortDefaults
        let field = fileSortDefaults.string(forKey: Self.fileSortFieldKey).flatMap(LibraryFileSort.Field.init(rawValue:)) ?? .name
        fileSort = LibraryFileSort(field: field, descending: fileSortDefaults.object(forKey: Self.fileSortDescendingKey) as? Bool)
    }

    var video: Video? {
        results.videos.first { $0.id == selectedVideo } ?? retainedVideo
    }
    var previewVideo: Video? {
        guard var video else { return nil }
        if previewIndexWriteWarning != nil, let previewFile {
            video.updateFileRevision(from: previewFile)
        }
        return video
    }
    var currentTagSource: Int? { (selectedFolder ?? video?.sourceId).flatMap { $0 > 0 ? $0 : nil } }
    var registeredSources: [SourceFolder] { results.sources.filter { $0.id > 0 } }
    var isSwitchingLibrary: Bool { selectedFolder != results.displayedFolder }
    var isMovingCurrentVideo: Bool {
        guard let video else { return false }
        return movingMarkTarget == MarkTarget(video)
    }
    var marks: [ManualMark] {
        guard let video, !checkingPreviewIndex, previewError == nil else { return [] }
        let drafts = markDrafts[MarkTarget(video)] ?? []
        if let cover = drafts.last(where: \.isCover) {
            let saved = savedMarks.filter { !$0.isCover }
            return mergingMarks(saved, changes: drafts.filter { !$0.isCover } + [cover])
        }
        return mergingMarks(savedMarks, changes: drafts)
    }
    var ordinaryMarks: [ManualMark] { marks.filter { !$0.isCover } }
    var coverMark: ManualMark? {
        guard let video, !checkingPreviewIndex, previewError == nil else { return nil }
        return markDrafts[MarkTarget(video)]?.last(where: \.isCover) ?? ManualMark.latestCover(in: savedMarks)
    }
    var currentDraftIDs: Set<String> {
        guard let video, let drafts = markDrafts[MarkTarget(video)] else { return [] }
        return Set(drafts.map(\.id))
    }
    var latestOrdinaryDraft: ManualMark? {
        guard let video else { return nil }
        return markDrafts[MarkTarget(video)]?.last { !$0.isCover }
    }
    var currentDraftCount: Int {
        guard let video else { return 0 }
        return markDrafts[MarkTarget(video)]?.count ?? 0
    }
    var markSuggestions: [String] {
        guard let video else { return [] }
        let suggestions = tagsSource == video.sourceId ? tags : []
        guard let drafts = markDrafts[MarkTarget(video)], !drafts.isEmpty else { return suggestions }
        let newLabels = Set(drafts.lazy.filter { !$0.isCover }.map(\.label)).subtracting(suggestions)
        return newLabels.isEmpty ? suggestions : TagOrder.sorted(suggestions + newLabels)
    }
    var draftCount: Int { markDrafts.values.reduce(0) { $0 + $1.count } }
    var hasFailedMarkSubmission: Bool { !failedMarkTargets.isEmpty }
    var isSubmittingMarks: Bool { activeMarkSubmission != nil || !markQueue.isEmpty }
    var isSubmittingCurrentMarks: Bool {
        guard let video else { return false }
        return !submittedIDs(for: MarkTarget(video)).isEmpty
    }
    var canSubmitCurrentMarks: Bool {
        guard !isSwitchingLibrary, let video, !checkingPreviewIndex, previewError == nil, previewIndexWriteWarning == nil else { return false }
        let target = MarkTarget(video)
        let submitting = submittedIDs(for: target)
        return markDrafts[target]?.contains { !submitting.contains($0.id) } ?? false
    }
    var previewTime: Double? { wheelScrubTarget ?? selectedHitTime ?? (checkingPreviewIndex ? nil : video?.hitTime) }
    var quickBrowseFile: Video? { previewFile }
    var canBrowseFrames: Bool {
        !loadingPreview && (stillPreview != nil || (player?.currentItem != nil && (sharedPlayback?.isReady ?? true)))
    }
    var canSetCover: Bool {
        !isSwitchingLibrary && canBrowseFrames && !seekingPreview && !isScrubbing && !sharedPreviewUnconfirmed && !checkingPreviewIndex &&
            previewIndexWriteWarning == nil && !isMovingCurrentVideo && video?.isPending == false
    }
    var sharedPreviewUnconfirmed: Bool {
        if let session = sharedPlayback {
            return !session.isReady || session.player.currentItem == nil || session.isSeeking || session.activeScrub != nil || session.notice != nil
        }
        return false
    }
    var sharedPreviewInProgress: Bool {
        sharedTransportBusy
    }
    var isScrubbing: Bool { beforeScrub != nil }
    var isWheelScrubbing: Bool { wheelScrubTarget != nil }
    var canUsePreviewWheel: Bool {
        guard !isSwitchingLibrary, canBrowseFrames, let duration, duration.isFinite, duration > 0 else { return false }
        if let surface = sharedPlayback?.activeScrub, surface != .timelineDrag { return false }
        return !isScrubbing || isWheelScrubbing
    }
    var isTestLibrary: Bool { catalog.testDatabase != nil || catalog.testControl != nil }
    var supportsStorageSettings: Bool { catalog.testDatabase == nil }
    var isReady: Bool { ready }
    var canReveal: Bool { resolvedURL != nil }
    var hasVisualQuery: Bool { searchMode == .visual && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isDiscovering: Bool { scanning && pictureIndexScope == nil && !analyzingActions }

    func setFileSort(_ sort: LibraryFileSort) {
        guard sort != fileSort else { return }
        fileSort = sort
        fileSortDefaults.set(sort.field.rawValue, forKey: Self.fileSortFieldKey)
        fileSortDefaults.set(sort.descending, forKey: Self.fileSortDescendingKey)
        recentFirstPages.removeAll()
        load(page: 0, reason: .sorting)
    }

    func selectFolder(_ folder: Int?) {
        guard selectedFolder != folder else { return }
        selectedFolder = folder
        openLibraryBeingAdded = false
        player?.pause()
        cancelPreviewSeek()
        compatiblePrefetch?.cancel()
        if tagLibrarySource == nil { tagsTask?.cancel() }
        searchTagsTask?.cancel()
        load(page: 0, reason: .librarySwitch)
    }

    func start() {
        guard !ready, !busy else { return }
        work("正在打开本机索引…") { [self] in
            let command = catalog.isMountedVolumeProbe ? ["storage"]
                : isTestLibrary ? ["init"] : ["init", "--defer-sidecar-cleanup"]
            let _: StorageResult = try await catalog.run(command)
            try await refreshStorage()
            ready = true
            needsSidecarCleanup = !isTestLibrary
            refreshMountedLibraries(reconnect: false, discover: true)
            refreshCurrentTags()
            if (CatalogRuntime.supportsVisualSearch && catalog.native.hasVisualSelection) || catalog.testDatabase != nil {
                Task {
                    if let state: ModelState = try? await catalog.run(["model-state"]), !visualEnabled {
                        updateVisualState(state.visualEnabled)
                    }
                }
            }
            return isTestLibrary ? "隔离测试库" : "视频和索引在本机处理"
        }
    }

    func chooseFolder(forIndex: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = forIndex ? VL("扫描") : VL("使用此位置")
        panel.message = forIndex ? VL("选择素材库文件夹，将扫描其中及各级子文件夹的视频。") : VL("选择一个本机文件夹存放索引。")
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                if forIndex { self?.scan(url, openWhenReady: true) } else { self?.moveIndex(to: url) }
            }
        }
    }

    func scan(_ url: URL, openWhenReady: Bool = false) {
        guard ready, !busy else { return }
        recentFirstPages.removeAll { page in
            page.sources.first?.root == url.standardizedFileURL.path
        }
        activeScanFolder = url
        activeScanListingRoot = url.standardizedFileURL.path
        scanPreview = nil
        scanRegistration = nil
        openLibraryBeingAdded = openWhenReady
        scanCanPause = false
        lastScanRefresh = .distantPast
        didRequestFirstIndexedRows = false
        var pauseAvailable = false
        let previousStatus = status
        work("正在扫描 \(url.lastPathComponent)…", isScan: true) { [self] in
            let job = operationID
            let args = ["scan", url.path, "--owner", String(ProcessInfo.processInfo.processIdentifier)]
                + (automaticScan == nil ? [] : ["--resume-pending"])
            let summary: ScanResult = try await catalog.run(args) { [weak self] message in
                Task { @MainActor in
                    guard let self, self.operationID == job, self.operation?.isCancelled == false else { return }
                    if !pauseAvailable, (message.hasPrefix("已发现素材库") || message.hasPrefix(ScanRegistration.prefix)),
                       self.catalog.testDatabase == nil {
                        pauseAvailable = true
                        self.scanCanPause = true
                    }
                    if self.handleScanPreview(message) { return }
                    if self.scanCanPause || self.catalog.testDatabase != nil { self.status = message }
                    let searchingMarks = self.searchMode == .marks
                        && !self.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    guard !searchingMarks else { return }
                    let selectedNewLibrary = self.scanRegistration != nil && self.selectedFolder == self.scanRegistration
                    let selectedRoot = self.results.sources.first { $0.id == self.selectedFolder }?.root
                    guard self.catalog.testDatabase != nil || selectedNewLibrary
                            || (selectedRoot != nil && selectedRoot == self.activeScanListingRoot) else { return }
                    let reportedIndex = message.hasPrefix("已索引 ")
                    if selectedNewLibrary, !self.didRequestFirstIndexedRows, reportedIndex, !message.hasPrefix("已索引 0 ") {
                        // The first committed batch may have arrived after the page was read.
                        self.didRequestFirstIndexedRows = true
                        self.lastScanRefresh = Date()
                        self.refreshPage(.refreshResults)
                        return
                    }
                    let publishingMetadata = message.contains("正在后台创建索引")
                    if (publishingMetadata || reportedIndex) && Date().timeIntervalSince(self.lastScanRefresh) >= 0.7 {
                        self.lastScanRefresh = Date()
                        self.refreshPage(.refreshResults)
                    }
                }
            }
            if summary.paused == true { return "扫描已暂停 · \(url.lastPathComponent)" }
            if summary.skipped == true { return previousStatus }
            if let source = summary.sourceId, selectedFolder == ScanPreview.sourceID || selectedFolder == nil || openLibraryBeingAdded {
                selectFolder(source)
            }
            let moved = summary.relinked.map { $0 > 0 ? " · 找回 \($0) 部移入影片" : "" } ?? ""
            return "扫描完成 · 读取 \(summary.indexed) 项 · 复用 \(summary.reused) 项 · 无法读取 \(summary.unreadable) 项\(moved)"
        }
    }

    private func handleScanPreview(_ message: String) -> Bool {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if message.hasPrefix(ScanPreview.prefix) {
            guard scanRegistration == nil,
                  let snapshot = try? decoder.decode(ScanPreview.self, from: Data(message.dropFirst(ScanPreview.prefix.count).utf8)),
                  snapshot.videos.count >= (scanPreview?.videos.count ?? 0) else { return true }
            let first = scanPreview == nil
            activeScanListingRoot = snapshot.root
            scanPreview = snapshot
            results.sources = registeredSources + [snapshot.source]
            if first && (selectedFolder == nil || openLibraryBeingAdded) {
                selectFolder(ScanPreview.sourceID)
            } else if selectedFolder == ScanPreview.sourceID {
                showScanPreview()
            }
            status = "正在读取 \(snapshot.source.name)…"
            return true
        }
        if message.hasPrefix(ScanRegistration.prefix) {
            guard let entry = try? decoder.decode(ScanRegistration.self, from: Data(message.dropFirst(ScanRegistration.prefix.count).utf8)) else { return true }
            scanRegistration = entry.sourceId
            scanPreview = nil
            if scanCanPause { status = "已发现素材库 · 正在检查变化…" }
            if selectedFolder == ScanPreview.sourceID || selectedFolder == nil || openLibraryBeingAdded {
                selectFolder(entry.sourceId)
            } else {
                refreshPage(.refreshCatalog)
            }
            return true
        }
        return false
    }

    func allowsListingThumbnailReads(_ video: Video) -> Bool {
        guard !isSwitchingLibrary else { return false }
        // Keep cached covers on screen. Delay speculative thumbnail reads on
        // the drive being scanned while the selected video remains playable.
        guard scanning, video.isPending || video.folder.hasPrefix("/Volumes/") else { return true }
        return video.sourceId != ScanPreview.sourceID && video.sourceId != scanRegistration
            && video.folder != activeScanListingRoot
    }

    private func showScanPreview() {
        guard let snapshot = scanPreview else { return }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let allow = !favoritesOnly && (searchMode == .filename ? !indexedOnly : searchMode != .action && term.isEmpty)
        let cutoff = days > 0 && searchMode == .filename ? Date().addingTimeInterval(-Double(days) * 86400) : .distantPast
        let videos = allow ? snapshot.videos.filter {
            $0.date >= cutoff && (term.isEmpty || $0.relativePath.localizedCaseInsensitiveContains(term))
        }.sorted(by: fileSort.precedes) : []
        results = CatalogPage(total: videos.count, videos: videos, sources: registeredSources + [snapshot.source],
                              displayedFolder: ScanPreview.sourceID)
        if !videos.contains(where: { $0.id == selectedVideo }) { selectedVideo = nil }
    }

    func pauseScan() {
        guard scanCanPause, let folder = activeScanFolder else { return }
        scanCanPause = false
        status = "正在暂停扫描…"
        let job = operationID
        Task {
            do {
                let result: ScanPauseResult = try await catalog.run(["pause-scan", folder.path])
                guard operationID == job else { return }
                if !result.paused { status = "正在结束扫描…" }
            } catch {
                guard operationID == job else { return }
                scanCanPause = true
                errorMessage = error.localizedDescription
            }
        }
    }

    func cancelScan() {
        guard scanning else { return }
        if let automaticScan { deferredAutomaticScans.insert(automaticScan) }
        status = analyzingActions ? "正在停止动作分析…" : pictureIndexScope == nil ? "正在停止扫描…" : "正在停止画面索引…"
        operation?.cancel()
    }

    func indexPictures(in source: SourceFolder?) {
        guard ready, !busy, visualEnabled else { return }
        pictureIndexScope = source.map { .folder($0.id) } ?? .library
        let name = source?.name ?? "全部视频"
        work("正在建立画面索引 · \(name)", isScan: true) { [self] in
            let args = ["visual-index", "--worker", catalog.worker]
                + (source.map { ["--source", String($0.id)] } ?? [])
            let job = operationID
            let summary: VisualSummary = try await catalog.run(args) { [weak self] message in
                Task { @MainActor in
                    guard let self, self.operationID == job, self.operation?.isCancelled == false else { return }
                    self.status = message
                }
            }
            if summary.analyzed == 0, summary.failed == 0 {
                return "\(name)的画面索引已就绪"
            }
            return "画面分析完成 · \(summary.analyzed) 个视频 · \(summary.frames) 帧 · \(summary.failed) 个失败 · 跳过 \(summary.missed) 帧"
        }
    }

    func updateVisualState(_ enabled: Bool) {
        if visualEnabled != enabled { recentFirstPages.removeAll() }
        visualEnabled = enabled
        if !enabled && searchMode == .visual { searchMode = .marks }
    }

    func volumesChanged(discover: Bool = true) {
        guard ready else { return }
        recentFirstPages.removeAll()
        deferredAutomaticScans.removeAll()
        pendingScansTask?.cancel()
        guard !isTestLibrary || catalog.isMountedVolumeProbe else { refreshVolumeDisplay(); return }
        refreshMountedLibraries(reconnect: true, discover: discover || volumeRefreshTask != nil)
    }

    private func refreshMountedLibraries(reconnect: Bool, discover: Bool) {
        guard !isTestLibrary || catalog.isMountedVolumeProbe else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let logger = Logger(subsystem: "local.videolibrary.prototype", category: "mounted-libraries")
        volumeRefreshTask?.cancel()
        volumeRefreshTask = Task {
            if reconnect {
                let _: ReconnectedLibraries? = try? await catalog.run(["reconnect-mounted-libraries"], priority: .utility)
                guard !Task.isCancelled else { return }
                refreshVolumeDisplay()
            }
            // Publish the list of known libraries before starting directory I/O.
            await waitForPageRefresh()
            guard !Task.isCancelled else { return }
            let known = results.sources.filter { $0.root.hasPrefix("/Volumes/") }.count
            let visible = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            logger.info("Known libraries visible ms=\(visible, privacy: .public) count=\(known, privacy: .public)")
            let result: DiscoveredLibraries? = discover
                ? try? await catalog.run(["discover-mounted-libraries"], priority: .utility) : nil
            guard !Task.isCancelled else { return }
            if let result, !result.discovered.isEmpty {
                refreshPage(.refreshCatalog)
                await waitForPageRefresh()
                guard !Task.isCancelled else { return }
            }
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            logger.info("Mount refresh complete ms=\(elapsed, privacy: .public) added=\(result?.discovered.count ?? 0, privacy: .public)")
            if needsSidecarCleanup {
                let cleanup: SidecarCleanupResult? = try? await catalog.run(["clean-sidecar-rows"], priority: .utility)
                guard !Task.isCancelled else { return }
                needsSidecarCleanup = false
                if let cleanup, cleanup.removed > 0 {
                    refreshPage(.refreshCatalog)
                }
            }
            volumeRefreshTask = nil
            resumePendingScans()
        }
    }

    private func refreshVolumeDisplay() {
        catalog.native.resetSummaries()
        refreshPage(.refreshCatalog)
    }

    private func waitForPageRefresh() async {
        while let pageTask, !Task.isCancelled { await pageTask.value }
    }

    private func resumePendingScans() {
        guard ready, !busy, catalog.testDatabase == nil, !catalog.isMountedVolumeProbe,
              pendingScansTask == nil, volumeRefreshTask == nil else { return }
        pendingScansTask = Task {
            let pending: PendingScanList? = try? await catalog.run(["pending-scans"])
            pendingScansTask = nil
            if Task.isCancelled { resumePendingScans(); return }
            guard let pending else { return }
            pausedScanFolders = pending.pausedFolders
            guard !busy, let path = pending.folders.first(where: { !deferredAutomaticScans.contains($0) }) else { return }
            Logger(subsystem: "local.videolibrary.prototype", category: "mounted-libraries")
                .info("Automatic scan starting")
            automaticScan = path
            scan(URL(fileURLWithPath: path))
        }
    }

    func indexActions() {
        guard ready, !busy else { return }
        analyzingActions = true
        let source = selectedFolder
        let kind = actionKind
        work("正在准备动作检索…", isScan: true) { [self] in
            let args = ["action-index", "--worker", catalog.worker, "--action", kind.rawValue]
                + (source.map { ["--source", String($0)] } ?? [])
            let job = operationID
            let summary: VisualSummary = try await catalog.run(args) { [weak self] message in
                Task { @MainActor in
                    guard let self, self.operationID == job, self.operation?.isCancelled == false else { return }
                    self.status = message
                }
            }
            return "动作分析完成 · \(summary.analyzed) 个视频 · \(summary.frames) 段 · \(summary.failed) 个失败"
        }
    }

    func removeSource(_ source: SourceFolder) {
        guard !markDrafts.keys.contains(where: { $0.source == source.id }) else {
            errorMessage = "这个素材库还有待提交的标记。请先提交保存或移除这些暂存标记。"
            return
        }
        work("正在移除 \(source.name)…") { [self] in
            let result: RemovedSource = try await catalog.run(["remove-source", String(source.id), "--", source.root])
            if video?.sourceId == source.id { selectedVideo = nil }
            if selectedFolder == source.id { selectedFolder = nil }
            return "已移除 \(source.name) · 清理 \(result.removedLocations) 条索引记录"
        }
    }

    func moveIndex(to url: URL?) {
        work("正在迁移索引…") { [self] in
            let _: StorageResult = try await catalog.run(["set-storage"] + (url.map { [$0.path] } ?? []))
            try await refreshStorage()
            return "索引位置已更新"
        }
    }

    func clearIndex() {
        guard draftCount == 0 else {
            errorMessage = "还有待提交的标记。请先提交保存或移除这些暂存标记。"
            return
        }
        work("正在移除素材库登记…") { [self] in
            let summary: ClearResult = try await catalog.run(["clear-index"])
            selectedFolder = nil
            selectedVideo = nil
            return "已移除素材库登记 · \(summary.clearedAssets ?? 0) 项视频"
        }
    }

    func clearPreviews() {
        work("正在清除预览缓存…") { [self] in
            let summary: ClearResult = try await catalog.run(["clear-previews"])
            ThumbnailCache.removeAll()
            let count = summary.clearedPreviews ?? 0
            return count == 0 ? "已清除预览缓存" : "已清除预览缓存 · \(count) 个缓存文件"
        }
    }

    func clearActions() {
        work("正在清除动作索引…") { [self] in
            let summary: ClearResult = try await catalog.run(["clear-action-index"])
            return "已清除 \(summary.clearedAssets ?? 0) 条动作索引"
        }
    }

    func reveal() {
        guard resolvedURL != nil, let video else { return }
        Task {
            do {
                let file = try await Task.detached(priority: .userInitiated) { try video.checkedURL() }.value
                if selectedVideo == video.id {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
            } catch {
                if selectedVideo == video.id { errorMessage = error.localizedDescription }
            }
        }
    }

    private func refreshPage(_ reason: PageLoad) {
        if pageRequest != nil || (busy && !scanning) {
            if pendingPageRefresh != .refreshCatalog { pendingPageRefresh = reason }
            return
        }
        load(page: isSwitchingLibrary ? requestedPage : results.page, reason: reason)
    }

    private func cancelPageRequest() {
        if pageRequest?.reason == .refreshCatalog { pendingPageRefresh = .refreshCatalog }
        pageTask?.cancel()
        pageTask = nil
        pageRequest = nil
    }

    func load(page: Int, reason: PageLoad = .interactive) {
        cancelPageRequest()
        requestedPage = page
        guard ready, !busy || scanning else {
            isLoadingResults = false
            return
        }
        if reason == .refreshCatalog { pendingPageRefresh = nil }
        let switchingLibrary = reason == .librarySwitch
        if selectedFolder == ScanPreview.sourceID {
            isLoadingResults = false
            showScanPreview()
            if switchingLibrary {
                refreshLibraryTags()
            }
            return
        }
        let visual = hasVisualQuery
        let searchTerm = searchMode == .visual && !visual ? "" : query
        let request = PageRequest(reason: reason)
        pageRequest = request
        let showProgress = reason == .sorting || !reason.preservesPlayback || results.sources.isEmpty
        if isLoadingResults != showProgress { isLoadingResults = showProgress }
        let markRevision = markResultRevision
        let requestedFolder = selectedFolder
        let previousFolder = results.displayedFolder
        let sourceArgs = (selectedFolder.map { ["--source", String($0)] } ?? []) + (favoritesOnly ? ["--favorites"] : [])
        let sortArgs = catalog.testDatabase == nil ? fileSort.arguments : []
        var args: [String]
        if searchMode == .marks && !searchTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args = ["mark-search", "--page", String(page)] + sourceArgs + sortArgs
            if selectedSearchTag == query && selectedSearchTag != nil { args.append("--exact") }
            args += ["--", query]
        } else if searchMode == .action {
            args = ["action-search", "--action", actionKind.rawValue, "--page", String(page)]
            if includeUncertainActions { args.append("--include-uncertain") }
            args += sourceArgs
        } else {
            let dayLimit = searchMode == .marks ? 0 : days
            args = [visual ? "visual-search" : "browse", "--page", String(page), "--days", String(dayLimit)]
            if visual { args.append("--group-by-video") }
            if !visual && searchMode != .marks && indexedOnly { args.append("--indexed") }
            args += sourceArgs
            if !visual { args += sortArgs }
            args += ["--", searchTerm]
        }
        let publishFirstPage = catalog.testDatabase == nil && args.first == "browse"
            && results.sources.isEmpty && selectedFolder == nil && selectedVideo == nil
        let selectedOnly = reason != .refreshCatalog && requestedFolder != nil && catalog.testDatabase == nil
            && hasCompleteSourceList && (args.first == "browse" || args.first == "mark-search")
        let requestArgs = selectedOnly ? [args[0], "--selected-page-only"] + args.dropFirst() : args
        let cacheable = catalog.testDatabase == nil && args.first == "browse" && page == 0 && searchTerm.isEmpty
            && (searchMode == .marks || (days == 0 && !indexedOnly)) && !favoritesOnly && pictureIndexScope == nil
        let switchStarted = switchingLibrary ? ProcessInfo.processInfo.systemUptime : nil
        if switchingLibrary, cacheable, let requestedFolder,
           let index = recentFirstPages.firstIndex(where: { $0.displayedFolder == requestedFolder }),
           recentFirstPages[index].sources.first?.root != activeScanListingRoot,
           let source = results.sources.first(where: { $0.id == requestedFolder }),
           recentFirstPages[index].sources.first?.root == source.root {
            var snapshot = recentFirstPages.remove(at: index)
            recentFirstPages.append(snapshot)
            snapshot.sources = results.sources
            presentPage(snapshot, preservePlayback: false)
            if searchTagsScope != requestedFolder { searchTags = [] }
            if tagLibrarySource == nil, tagsSource != requestedFolder {
                tags = []
                tagMarkCounts = [:]
            }
            reportLibrarySwitch(since: switchStarted, cached: true)
        }
        let progress: (@Sendable (String) -> Void)? = publishFirstPage
            ? firstBrowseProgress(for: request.id, cacheable: cacheable) : nil
        pageTask = Task {
            defer {
                if pageRequest?.id == request.id {
                    if isLoadingResults { isLoadingResults = false }
                    pageRequest = nil
                    pageTask = nil
                    if let pendingPageRefresh {
                        self.pendingPageRefresh = nil
                        refreshPage(pendingPageRefresh)
                    }
                }
            }
            do {
                if reason == .typing { try await Task.sleep(for: .milliseconds(240)) }
                var value: CatalogPage = try await catalog.run(requestArgs, priority: .userInitiated, progress: progress)
                try Task.checkCancellation()
                guard pageRequest?.id == request.id else { return }
                guard showProgress || markRevision == markResultRevision else { return }
                if selectedOnly {
                    let updated = value.sources
                    value.sources = (registeredSources.filter { $0.id != requestedFolder } + updated)
                        .sorted { $0.root < $1.root }
                } else {
                    hasCompleteSourceList = true
                }
                if let scanPreview { value.sources.append(scanPreview.source) }
                if publishFirstPage, selectedFolder != nil, markRevision != markResultRevision {
                    results.sources = value.sources
                    return
                }
                if !value.sources.contains(where: { $0.id == selectedFolder }) {
                    let fallback = value.sources.first { $0.id == previousFolder } ?? value.sources.first
                    if let fallback {
                        results.sources = value.sources
                        selectFolder(fallback.id)
                        return
                    }
                    selectedFolder = nil
                }
                value.displayedFolder = selectedFolder
                if cacheable, markRevision == markResultRevision { rememberFirstPage(value) }
                let scopeChanged = results.displayedFolder != value.displayedFolder
                presentPage(value, preservePlayback: reason.preservesPlayback)
                if reason == .refreshCatalog, video != nil {
                    if previewError != nil { loadPreview() }
                    else if previewIndexWriteWarning != nil { retryPreviewIndex() }
                }
                if switchingLibrary || scopeChanged || reason == .refreshCatalog {
                    refreshLibraryTags()
                }
                reportLibrarySwitch(since: switchStarted, cached: false)
            } catch is CancellationError {
            } catch {
                guard pageRequest?.id == request.id, !Task.isCancelled else { return }
                if isSwitchingLibrary {
                    selectedFolder = results.displayedFolder
                    refreshLibraryTags()
                }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func rememberFirstPage(_ value: CatalogPage) {
        guard let source = value.sources.first(where: { $0.id == value.displayedFolder && $0.id > 0 }),
              source.root != activeScanListingRoot else { return }
        var snapshot = value
        snapshot.sources = [source]
        recentFirstPages.removeAll { $0.displayedFolder == source.id }
        recentFirstPages.append(snapshot)
        if recentFirstPages.count > 6 { recentFirstPages.removeFirst() }
    }

    private func presentPage(_ value: CatalogPage, preservePlayback: Bool) {
        let currentSelection = selectedVideo
        let oldVideo = video
        let oldTime = previewTime
        let sameFolder = results.displayedFolder == value.displayedFolder
        results = value
        if let oldVideo, oldVideo.sourceId == ScanPreview.sourceID,
           let replacement = value.videos.first(where: { $0.url == oldVideo.url && $0.fileRevision == oldVideo.fileRevision }) {
            adoptingPreviewSelection = true
            selectedVideo = replacement.id
            adoptingPreviewSelection = false
            savedMarks = replacement.manualMarks ?? []
            return
        }
        let selectionOnPage = value.videos.contains { $0.id == currentSelection }
        // A scan can move the selected video to a different page without changing libraries.
        retainedVideo = !selectionOnPage && sameFolder && preservePlayback && oldVideo?.isPending == false
            && value.sources.contains { $0.id == oldVideo?.sourceId } ? oldVideo : nil
        selectedVideo = selectionOnPage || retainedVideo != nil ? currentSelection : nil
        if currentSelection == selectedVideo, let video {
            let fileChanged = (oldVideo?.isPending != true && oldVideo?.assetId != video.assetId)
                || oldVideo?.fileRevision != video.fileRevision || oldVideo?.url != video.url
            if fileChanged {
                selectedHitTime = nil
                loadPreview()
            } else if !preservePlayback && oldTime != previewTime {
                loadPreview()
            } else if oldVideo?.isPending == true && !video.isPending {
                savedMarks = video.manualMarks ?? []
                if video.manualMarks == nil { refreshMarks(for: video) }
            }
        }
    }

    private func reportLibrarySwitch(since start: TimeInterval?, cached: Bool) {
        guard let start else { return }
        let duration = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        Logger(subsystem: "local.videolibrary.prototype", category: "library-switch")
            .info("Browse page ms=\(duration, privacy: .public) cached=\(cached, privacy: .public)")
    }

    private func firstBrowseProgress(for requestID: UUID, cacheable: Bool) -> @Sendable (String) -> Void {
        let start = ProcessInfo.processInfo.systemUptime
        return { [weak self] message in
            Task { @MainActor in
                guard let self, self.pageRequest?.id == requestID, self.scanPreview == nil else { return }
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                if message.hasPrefix(CatalogBrowseProgress.firstPage), self.selectedFolder == nil,
                   var value = try? decoder.decode(CatalogPage.self,
                                                   from: Data(message.dropFirst(CatalogBrowseProgress.firstPage.count).utf8)),
                   let source = value.sources.first {
                    value.displayedFolder = source.id
                    if cacheable { self.rememberFirstPage(value) }
                    self.results = value
                    self.selectedFolder = source.id
                    self.refreshLibraryTags()
                    self.isLoadingResults = false
                    let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    Logger(subsystem: "local.videolibrary.prototype", category: "mounted-libraries")
                        .info("First browse page visible ms=\(elapsed, privacy: .public)")
                } else if message.hasPrefix(CatalogBrowseProgress.sources), self.selectedFolder != nil,
                          let sources = try? decoder.decode([SourceFolder].self,
                                                           from: Data(message.dropFirst(CatalogBrowseProgress.sources.count).utf8)),
                          sources.count > self.results.sources.count {
                    self.results.sources = sources
                }
            }
        }
    }

    private func clearMediaPreview() {
        markingDisk.stop()
        compatiblePrefetch?.cancel()
        compatiblePrefetch = nil
        compatibleFrames.removeAll()
        recentCompatibleFrames.removeAllObjects()
        cancelPreviewSeek()
        sharedPlaybackObservers.removeAll()
        sharedPlayback?.close()
        sharedPlayback = nil
        releaseSharedPreviewPriority()
        sharedTransportBusy = false
        hiddenFilmstripLabels = []
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        stillPreview = nil
        displayedStillTime = 0
        previewSeekFailed = false
        previewFile = nil
        duration = nil
        loadingPreview = false
        checkingPreviewIndex = false
        previewIndexWriteWarning = nil
    }

    private func loadPreview() {
        previewTask?.cancel()
        clearMediaPreview()
        previewError = nil
        marksTask?.cancel()
        savedMarks = []
        guard previewVisible, let video else { return }
        let targetTime = previewTime
        let openingInteractionRevision = previewInteractionRevision
        let device = video.mountedVolumeDevice
        let priority = catalog.native.diskReads
        let previewPriority = priority.beginPreview(on: device)
        loadingPreview = true
        previewTask = Task {
            do {
                let needsCheck: Bool
                do {
                    defer { priority.endPreview(previewPriority, cooldown: 0) }
                    needsCheck = try await openSelectedPreview(video, at: targetTime)
                }
                noteMarkingActivity()
                if needsCheck {
                    // Let the player's first reads finish before starting a possible full-file digest.
                    try await Task.sleep(for: .milliseconds(350))
                    try await checkPreviewIndex(for: video, openingTarget: targetTime, openingInteractionRevision: openingInteractionRevision)
                } else if !video.isPending && video.manualMarks == nil {
                    refreshMarks(for: video)
                }
                if stillPreview != nil, let previewFile, let duration {
                    prefetchCompatibleFrames(for: previewFile, duration: duration)
                }
            } catch {
                failPreview(error)
            }
        }
    }

    private func failPreview(_ error: Error) {
        guard !Task.isCancelled else { return }
        clearMediaPreview()
        previewError = error.localizedDescription
    }

    private func openSelectedPreview(_ video: Video, at time: Double?) async throws -> Bool {
        let priority = catalog.native.diskReads
        let indexedVolume = video.mountedVolumeDevice
        try Task.checkCancellation()
        let (file, readOnlyWarning) = try await Task.detached(priority: .userInitiated) {
            let file = try video.fileForPreview()
            let warning = file.mountedVolumeDevice == nil
                ? nil : NativeCatalog.indexWarningForReadOnlyVolume(at: file.folder)
            return (file, warning)
        }.value
        try Task.checkCancellation()
        let currentVolume = file.mountedVolumeDevice == indexedVolume ? nil : file.mountedVolumeDevice
        let previewPriority = priority.beginPreview(on: currentVolume)
        defer { priority.endPreview(previewPriority, cooldown: 0) }
        let needsCheck = video.fileRevision != file.fileRevision
        if needsCheck {
            guard catalog.testDatabase == nil, video.sourceId > 0 else {
                throw CatalogError(text: "视频已变更，请重新扫描素材库。")
            }
            guard video.sizeBytes == file.sizeBytes else {
                throw CatalogError(text: "该视频的内容已变化，请快速重新扫描此素材库。")
            }
            checkingPreviewIndex = true
            selectedHitTime = nil
        } else {
            savedMarks = self.video?.manualMarks ?? video.manualMarks ?? []
        }
        previewFile = file
        try await openMediaPreview(file, at: needsCheck ? nil : time, indexed: needsCheck ? nil : video.duration)
        try Task.checkCancellation()
        if !needsCheck { previewIndexWriteWarning = readOnlyWarning }
        return needsCheck
    }

    private func checkPreviewIndex(for video: Video, openingTarget: Double?, openingInteractionRevision: Int? = nil) async throws {
        let result: PreviewIndexResult = try await catalog.run(["revalidate-video", "--", String(video.sourceId),
                                                                String(video.assetId), video.relativePath])
        try Task.checkCancellation()
        let refreshed = result.video
        guard refreshed.fileRevision == previewFile?.fileRevision else {
            throw CatalogError(text: "预览期间视频已变化，请重新打开。")
        }
        if result.writeWarning == nil {
            recentFirstPages.removeAll { $0.displayedFolder == video.sourceId }
            for index in results.videos.indices where MarkTarget(results.videos[index]) == MarkTarget(video) {
                results.videos[index].updateFileRevision(from: refreshed)
            }
            if var retained = retainedVideo, MarkTarget(retained) == MarkTarget(video) {
                retained.updateFileRevision(from: refreshed)
                retainedVideo = retained
            }
        }
        let current = self.video ?? refreshed
        savedMarks = current.manualMarks ?? []
        if !current.isPending && current.manualMarks == nil { refreshMarks(for: current) }
        let idleAtStart = selectedHitTime == nil && !isScrubbing && (player?.rate ?? 0) == 0
            && sharedPlayback?.activeScrub == nil && sharedPlayback?.isSeeking != true
            && (player?.currentTime().seconds ?? 0) < 0.15
        previewIndexWriteWarning = result.writeWarning
        checkingPreviewIndex = false
        if let openingTarget, idleAtStart, openingInteractionRevision == previewInteractionRevision { seekPreview(openingTarget) }
    }

    func retryPreviewIndex() {
        guard previewIndexWriteWarning != nil, !checkingPreviewIndex, canBrowseFrames, let video else { return }
        checkingPreviewIndex = true
        previewTask?.cancel()
        previewTask = Task {
            do {
                try await checkPreviewIndex(for: video, openingTarget: nil)
            } catch {
                failPreview(error)
            }
        }
    }

    private func openMediaPreview(_ file: Video, at time: Double?, indexed: Double?) async throws {
        let url = file.url
        let indexedLength = indexed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        duration = indexedLength
        if let cached = CompatibleOpeningFrames.image(for: file, at: time) {
            duration = cached.duration
            showStillFrame(cached.image, at: boundedPreviewTime(time ?? 0, duration: duration))
            if time != nil { selectedHitTime = displayedStillTime }
            loadingPreview = false
            if duration == nil {
                let detected = await CompatiblePreview.duration(for: url)
                try Task.checkCancellation()
                duration = detected ?? indexedLength
                CompatibleOpeningFrames.store(cached.image, duration: duration, for: file, at: time)
            }
            return
        }
        if try await openSharedPreview(file, at: time, indexedLength: indexedLength) { return }
        let item = AVPlayerItem(url: url)
        let preview = AVPlayer(playerItem: item)
        player = preview
        try await waitForPlaybackItem(item)
        if item.status == .readyToPlay {
            if let time {
                let reached = await seek(preview, to: time)
                try Task.checkCancellation()
                if !reached { selectedHitTime = nil; previewSeekFailed = true }
            }
            let detected = item.duration.seconds
            duration = indexedLength ?? (detected.isFinite && detected > 0 ? detected : nil)
            loadingPreview = false
            if duration == nil {
                let detected = (try? await item.asset.load(.duration))?.seconds
                try Task.checkCancellation()
                duration = detected.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            }
        } else {
            player = nil
            preview.replaceCurrentItem(with: nil)
            guard CompatiblePreview.isAvailable else {
                throw CatalogError(text: "此格式无法用系统播放器预览。安装 FFmpeg 后，可尝试浏览静帧。")
            }
            let length = time == nil ? nil : await CompatiblePreview.duration(for: url) ?? indexedLength
            try Task.checkCancellation()
            let at = boundedPreviewTime(time ?? 0, duration: length)
            var picture = await CompatiblePreview.timelineFrame(for: url, at: at, duration: length)
            let usedOpeningFrame = picture == nil && at > 0
            if usedOpeningFrame { picture = await CompatiblePreview.timelineFrame(for: url, at: 0, duration: length) }
            try Task.checkCancellation()
            guard let picture else { throw CatalogError(text: "无法从这个视频读取预览画面。") }
            showStillFrame(picture, at: usedOpeningFrame ? 0 : at)
            if time != nil { selectedHitTime = displayedStillTime }
            previewSeekFailed = usedOpeningFrame
            duration = length
            loadingPreview = false
            if time == nil {
                let detected = await CompatiblePreview.duration(for: url)
                try Task.checkCancellation()
                duration = detected ?? indexedLength
            }
            if !usedOpeningFrame {
                CompatibleOpeningFrames.store(picture, duration: duration, for: file, at: time)
            }
        }
    }

    private func waitForPlaybackItem(_ item: AVPlayerItem) async throws {
        if item.status != .unknown {
            try Task.checkCancellation()
            return
        }
        let (updates, changes) = AsyncStream<AVPlayerItem.Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
            changes.yield(item.status)
        }
        defer { observation.invalidate(); changes.finish() }
        for await status in updates where status != .unknown { break }
        try Task.checkCancellation()
    }

    private func openSharedPreview(_ file: Video, at time: Double?, indexedLength: Double?) async throws -> Bool {
        let session = PlaybackSession(automaticallyLoadsExternalSubtitles: false)
        sharedPlayback = session
        session.open(file.url)
        while session.state == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        guard sharedPlayback === session else { throw CancellationError() }
        guard session.isReady else {
            session.close()
            sharedPlayback = nil
            // Preserve the original AVPlayer and compatible-still paths for formats
            // that the shared session cannot open.
            return false
        }
        player = session.player
        session.setExternalTransportActive(true)
        observeSharedPreview(session)
        duration = indexedLength ?? session.duration
        if let time {
            let reached = await seek(session.player, to: time)
            try Task.checkCancellation()
            guard sharedPlayback === session else { throw CancellationError() }
            if !reached { selectedHitTime = nil; previewSeekFailed = true }
            else { selectedHitTime = session.confirmedTime }
        }
        loadingPreview = false
        return true
    }

    private func observeSharedPreview(_ session: PlaybackSession) {
        session.$state.sink { [weak self, weak session] state in
            guard case .failed = state else { return }
            Task { @MainActor in
                guard let self, let session, self.sharedPlayback === session, case .failed = session.state else { return }
                self.clearMediaPreview()
                self.previewError = "无法从这个视频读取预览画面。"
            }
        }.store(in: &sharedPlaybackObservers)
        session.$isSeeking.combineLatest(session.$activeScrub, session.$notice).sink { [weak self, weak session] _, _, _ in
            Task { @MainActor in
                guard let self, let session, self.sharedPlayback === session else { return }
                let busy = session.isSeeking || session.activeScrub != nil
                if self.sharedTransportBusy != busy { self.sharedTransportBusy = busy }
                if busy { self.prioritizeSharedPreview() }
                else { self.releaseSharedPreviewPriority() }
                if !self.sharedTransportBusy, !self.seekingPreview {
                    let failed = session.notice != nil
                    if self.previewSeekFailed != failed { self.previewSeekFailed = failed }
                }
            }
        }.store(in: &sharedPlaybackObservers)
        session.$lastCommit.compactMap { $0 }.sink { [weak self, weak session] commit in
            Task { @MainActor in
                guard let self, let session, self.sharedPlayback === session, session.mediaID == commit.mediaID,
                      session.lastCommit == commit, !session.isSeeking, session.activeScrub == nil else { return }
                self.selectedHitTime = commit.confirmedTime
                self.noteMarkingActivity()
            }
        }.store(in: &sharedPlaybackObservers)
    }

    func activateSharedFilmstrip() {
        previewInteractionRevision &+= 1
        if seekRequestID != nil || beforeScrub != nil { cancelPreviewSeek() }
        prioritizeSharedPreview()
        noteMarkingActivity()
    }

    private func prioritizeSharedPreview() {
        releaseSharedPreviewPriority()
        sharedPreviewLease = catalog.native.diskReads.beginPreview(on: previewFile?.mountedVolumeDevice)
    }

    private func releaseSharedPreviewPriority() {
        catalog.native.diskReads.endPreview(sharedPreviewLease)
        sharedPreviewLease = nil
    }

    func toggleSharedPlayback() {
        previewInteractionRevision &+= 1
        guard let session = sharedPlayback, session.isReady, !session.isSeeking, session.activeScrub == nil else { return }
        if session.hasPlaybackIntent { session.pauseAndCancelPendingTransport() }
        else if session.player.currentTime().seconds >= session.duration - 0.025 { session.seek(to: 0, resumePlayback: true) }
        else { session.togglePlayback() }
        noteMarkingActivity()
    }

    func stepSharedPlayback(_ direction: Int) {
        previewInteractionRevision &+= 1
        guard let session = sharedPlayback, session.canStep else { return }
        noteMarkingActivity()
        guard let item = session.player.currentItem else { return }
        if direction > 0 ? item.canStepForward : item.canStepBackward {
            let time = session.player.currentTime().seconds
            guard time.isFinite else { return }
            seekPreview(time, allowApproximate: false)
            let request = previewInteractionRevision
            let normalization = seekTask
            Task { [weak self, weak session] in
                await normalization?.value
                guard let self, let session, self.sharedPlayback === session,
                      self.previewInteractionRevision == request, !self.previewSeekFailed,
                      session.canStep else { return }
                session.step(by: direction)
            }
        } else {
            seekPreview(max(0, min(session.duration, session.confirmedTime + Double(direction) * session.frameDurationSeconds)),
                        allowApproximate: false)
        }
    }

    var sharedFilmstripMarkers: [PlaybackMarker] {
        guard !checkingPreviewIndex, previewError == nil, let video else { return [] }
        let hits = video.hitTimes.flatMap { $0.isEmpty ? nil : $0 } ?? video.hitTime.map { [$0] } ?? []
        let hitMarkers = hits.enumerated().map { index, time in
            PlaybackMarker(id: "hit-\(index)", time: time,
                           label: video.reviewTimes?.contains(time) == true ? VL("待复核") : VL("命中"))
        }
        let tagMarkers = marks.map { mark in
            PlaybackMarker(id: "mark-\(mark.id)", time: mark.time,
                           label: mark.isCover ? VLStatus(mark.label) : mark.label)
        }
        return (hitMarkers + tagMarkers).filter { $0.time.isFinite && $0.time >= 0 }
    }

    private func prefetchCompatibleFrames(for file: Video, duration: Double) {
        compatiblePrefetch = Task { [weak self] in
            let device = file.mountedVolumeDevice
            // Give the visible quick-browse frames first use of the disk.
            if device != nil { try? await Task.sleep(for: .milliseconds(800)) }
            let slots = BackgroundPreviewSlots.shared
            guard !Task.isCancelled, await slots.acquire(on: device) else { return }
            if !Task.isCancelled, let frames = CompatiblePreview.scrubFrames(for: file.url, duration: duration) {
                var remainingBytes = 16 * 1024 * 1024
                for await (slot, data) in frames {
                    guard !Task.isCancelled, let self, data.count <= remainingBytes else { break }
                    compatibleFrames[slot] = data
                    remainingBytes -= data.count
                }
            }
            await slots.release(on: device)
        }
    }

    private func boundedPreviewTime(_ time: Double, duration: Double?) -> Double {
        // The last readable frame is just before the end of the track.
        PlaybackTime.bounded(time, duration: duration.map { max(0, $0 - 0.01) } ?? time)
    }

    private func seek(_ player: AVPlayer, to seconds: Double, allowApproximate: Bool = true,
                      isCurrent: () -> Bool = { true }) async -> Bool {
        guard let item = player.currentItem else { return false }
        func canSeek() -> Bool {
            !Task.isCancelled && isCurrent() && self.player === player && player.currentItem === item && item.status == .readyToPlay
        }
        let end = [item.duration.seconds, duration ?? .nan].first { $0.isFinite && $0 > 0 }
        let time = boundedPreviewTime(seconds, duration: end)
        if let session = sharedPlayback, session.player === player {
            for _ in 0..<2 {
                guard canSeek() else { return false }
                if await session.seekAndWait(to: time) != nil { return canSeek() }
            }
            guard canSeek() else { return false }
            let reached = await session.seekAndWait(to: time, tolerance: allowApproximate ? 1 : 1.0 / 30)
            return reached != nil && canSeek()
        }
        // AVPlayer can interrupt a seek while settling a preceding drag or seek.
        // Retry the exact position only while this request and item are current.
        for _ in 0..<2 {
            guard canSeek() else { return false }
            if await PlaybackSeek.to(player, seconds: time) { return canSeek() }
        }
        guard canSeek() else { return false }
        let reached = await PlaybackSeek.to(player, seconds: time, tolerance: allowApproximate ? 1 : 1.0 / 30)
        return reached && canSeek()
    }

    func selectVideo(_ video: Video) { selectVideo(video, at: nil) }

    private func selectVideo(_ video: Video, at time: Double?) {
        guard !isSwitchingLibrary else { return }
        let previous = lastEditedVideo.flatMap { $0 == MarkTarget(video) ? nil : $0 }
        if previous != nil { lastEditedVideo = nil }
        if selectedVideo != video.id {
            adoptingPreviewSelection = true
            selectedVideo = video.id
            adoptingPreviewSelection = false
            retainedVideo = results.videos.contains { $0.id == video.id } ? nil : video
            selectedHitTime = time
            if !previewVisible && time != nil { previewVisible = true }
            else { loadPreview() }
            if selectedFolder == nil && tagsSource != currentTagSource { refreshCurrentTags() }
        } else if let time {
            selectedHitTime = time
            if !previewVisible { previewVisible = true }
            else { loadPreview() }
        } else if previewError != nil {
            loadPreview()
        }
        if let previous { enqueueMarks(for: previous, afterPreview: true) }
    }

    func dragPayload(for video: Video) -> CatalogVideoDrag {
        CatalogVideoDrag(id: video.id, token: dragToken)
    }

    func canTrash(_ video: Video) -> Bool {
        ready && !busy && !isSwitchingLibrary && video.sourceId > 0
    }

    func canSetFavorite(_ video: Video) -> Bool {
        ready && !isSwitchingLibrary && supportsStorageSettings && video.sourceId > 0 && !video.isPending && !savingFavorites.contains {
            $0.source == video.sourceId && $0.asset == video.assetId
        }
    }

    func toggleFavorite(_ video: Video) {
        guard canSetFavorite(video),
              let current = results.videos.first(where: { $0.id == video.id && $0.assetId == video.assetId }) else { return }
        let target = MarkTarget(current)
        savingFavorites.insert(target)
        Task {
            defer { savingFavorites.remove(target) }
            do {
                let state: VideoFavoriteResult = try await catalog.run(
                    ["set-favorite"] + (current.isFavorite ? [] : ["--favorite"])
                    + ["--", String(target.source), String(target.asset), target.path], priority: .utility)
                var rows = results.videos
                for index in rows.indices where rows[index].sourceId == target.source && rows[index].assetId == target.asset {
                    rows[index].favorite = state.favorite
                }
                results.videos = rows
                if var retained = retainedVideo, retained.sourceId == target.source, retained.assetId == target.asset {
                    retained.favorite = state.favorite
                    retainedVideo = retained
                }
                if !busy { status = state.favorite ? "已设为精品" : "已取消精品" }
                if let warning = state.warning { errorMessage = warning }
                refreshMarkResults(force: favoritesOnly)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func trashVideo(_ video: Video) {
        let target = MarkTarget(video)
        guard canTrash(video), results.videos.contains(where: {
            MarkTarget($0) == target && $0.fileRevision == video.fileRevision
        }) else {
            errorMessage = "影片列表已变化，请重新选择要移到废纸篓的影片。"
            return
        }
        movingMarkTarget = target
        work("正在移到废纸篓 · \(video.name)", keepPage: true) { [self] in
            defer { movingMarkTarget = nil }
            enqueueMarks(for: target)
            if let markSubmissionTask { await markSubmissionTask.value }
            guard markDrafts[target] == nil else {
                throw CatalogError(text: "这部影片还有未保存的标记。请保存标记后重试。")
            }
            try await Task.detached(priority: .userInitiated) {
                let url = try video.checkedURL()
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }.value
            if let selected = self.video, MarkTarget(selected) == target { selectedVideo = nil }
            if lastEditedVideo == target { lastEditedVideo = nil }
            results.videos.removeAll { MarkTarget($0) == target }
            do {
                let _: VideoTrashResult = try await catalog.run([
                    "record-video-trash", String(video.sourceId), "--asset", String(video.assetId),
                    "--revision", video.fileRevision, "--", video.relativePath
                ])
            } catch {
                errorMessage = "影片已移到废纸篓。索引未能刷新，请重新扫描素材库。\n\(error.localizedDescription)"
            }
            return "已移到废纸篓 · \(video.name)"
        }
    }

    func moveDroppedVideo(_ items: [CatalogVideoDrag], to destination: SourceFolder) -> Bool {
        guard ready, !busy, catalog.testDatabase == nil, items.count == 1, let item = items.first,
              item.token == dragToken, let video = results.videos.first(where: { $0.id == item.id }),
              !video.isPending, video.sourceId != destination.id else { return false }
        let target = MarkTarget(video)
        movingMarkTarget = target
        work("正在移动 \(video.name)…") { [self] in
            defer { movingMarkTarget = nil }
            enqueueMarks(for: target)
            if let markSubmissionTask { await markSubmissionTask.value }
            guard markDrafts[target] == nil else {
                throw CatalogError(text: "此影片还有未保存的标记，保存后即可移动。")
            }
            let job = operationID
            let args = ["move-video", String(video.sourceId), String(video.assetId), String(destination.id), "--", video.relativePath]
            let result: VideoMoveResult = try await catalog.run(args) { [weak self] message in
                Task { @MainActor in
                    guard let self, self.operationID == job else { return }
                    self.status = message
                }
            }
            if let warning = result.warning { errorMessage = warning }
            if selectedVideo == video.id { selectedVideo = nil }
            if lastEditedVideo == target { lastEditedVideo = nil }
            if tagLibrarySource == destination.id { refreshTags(for: destination.id) }
            return "\(result.warning == nil ? "已移动到" : "已更新") \(destination.name) · \(result.relativePath)"
        }
        return true
    }

    func selectHit(_ time: Double, in video: Video) {
        if selectedVideo == video.id, previewVisible, canBrowseFrames {
            guard !checkingPreviewIndex else { return }
            seekPreview(time)
            return
        }
        selectVideo(video, at: time)
    }

    func previewAutoTag(_ suggestion: AutoTagSuggestion) {
        let match = suggestion.video
        guard match.sourceId == selectedFolder else { return }
        if let row = results.videos.firstIndex(where: { $0.id == match.id }) {
            guard results.videos[row].assetId == match.assetId else {
                errorMessage = "视频索引已变更，请重新选择。"
                return
            }
            if results.videos[row].fileRevision != match.fileRevision {
                results.videos[row].updateFileRevision(from: match)
            }
        }
        if selectedVideo == match.id, previewFile?.fileRevision == match.fileRevision,
           previewVisible, canBrowseFrames, !checkingPreviewIndex {
            seekPreview(suggestion.time, allowApproximate: false)
        } else {
            selectVideo(match, at: suggestion.time)
        }
    }

    func canConfirmAutoTag(_ suggestion: AutoTagSuggestion) -> Bool {
        markDrafts[MarkTarget(suggestion.video)]?.isEmpty != false
    }

    func refreshAfterAutoTags(source: Int) {
        refreshMarkResults(force: true)
        refreshCurrentTags()
        if let video, video.sourceId == source { refreshMarks(for: video) }
    }

    func handleTimeline(_ action: ClipTimelineAction) {
        previewInteractionRevision &+= 1
        guard !isSwitchingLibrary else { return }
        noteMarkingActivity()
        switch action {
        case .preview(let time):
            if isWheelScrubbing { wheelScrubTarget = nil }
            scrubPreview(at: time)
        case .release(let time): seekPreview(time, resumePlayback: beforeScrub?.resumePlayback ?? false, allowApproximate: false)
        case .cancel:
            if let beforeScrub {
                seekPreview(beforeScrub.time, resumePlayback: beforeScrub.resumePlayback, allowApproximate: false)
            }
        case .seek(let time, let resume): seekPreview(time, resumePlayback: resume, allowApproximate: false)
        }
    }

    func movePreviewWithWheel(by delta: TimeInterval) {
        previewInteractionRevision &+= 1
        guard canUsePreviewWheel, let duration, delta.isFinite, delta != 0 else { return }
        // Accumulate against the requested position, since decoding may still
        // be presenting an earlier frame when the next event arrives.
        let current = (seekingPreview ? selectedHitTime : nil) ?? player?.currentTime().seconds ?? displayedStillTime
        let anchor = wheelScrubTarget ?? boundedPreviewTime(current, duration: duration)
        let target = boundedPreviewTime(anchor + delta, duration: duration)
        guard target != anchor else { return }
        wheelScrubTarget = target
        noteMarkingActivity()
        scrubPreview(at: target)
    }

    func finishPreviewWheel() {
        guard let target = wheelScrubTarget else { return }
        handleTimeline(.release(target))
    }

    private func scrubPreview(at time: Double) {
        guard canBrowseFrames, let duration, time.isFinite, time >= 0 else { return }
        if !isScrubbing {
            let previous = player?.currentTime().seconds ?? displayedStillTime
            let wasPlaying = (player?.rate ?? 0) != 0
            beforeScrub = (boundedPreviewTime(previous, duration: duration), resumeAfterSeek || wasPlaying)
            previewSeekFailed = false
            player?.pause()
            seekTask?.cancel()
            seekRequestID = nil
            resumeAfterSeek = false
            player?.currentItem?.cancelPendingSeeks()
            seekingPreview = false
        }
        let at = boundedPreviewTime(time, duration: duration)
        if let session = sharedPlayback {
            prioritizeSharedPreview()
            session.scrub(to: at, surface: .timelineDrag)
            return
        }
        if let player {
            scrubRequests.offer(at, interval: .milliseconds(33)) { [weak self, weak player] position in
                guard let self, let player, self.player === player, self.isScrubbing, !Task.isCancelled else { return }
                let device = previewFile?.mountedVolumeDevice
                let previewPriority = catalog.native.diskReads.beginPreview(on: device)
                defer { catalog.native.diskReads.endPreview(previewPriority) }
                _ = await PlaybackSeek.to(player, seconds: position, tolerance: 0.15)
            }
        } else if let file = previewFile {
            let slot = CompatiblePreview.scrubSlot(at: at, duration: duration)
            if let picture = cachedCompatibleFrame(slot) {
                scrubRequests.cancel()
                showStillFrame(picture, at: CompatiblePreview.scrubPosition(for: slot))
                return
            }
            scrubRequests.offer(Double(slot), interval: .milliseconds(33)) { [weak self] requested in
                guard let self, self.isScrubbing, !Task.isCancelled else { return }
                let slot = Int(requested)
                if let picture = cachedCompatibleFrame(slot) {
                    showStillFrame(picture, at: CompatiblePreview.scrubPosition(for: slot))
                } else {
                    let device = file.mountedVolumeDevice
                    let previewPriority = catalog.native.diskReads.beginPreview(on: device)
                    defer { catalog.native.diskReads.endPreview(previewPriority) }
                    if let url = try? await Task.detached(priority: .userInitiated, operation: { try file.checkedURL() }).value,
                       !Task.isCancelled,
                       let picture = await CompatiblePreview.scrubFrame(for: url, slot: slot, duration: duration),
                       !Task.isCancelled {
                        recentCompatibleFrames.setObject(picture, forKey: NSNumber(value: slot))
                        showStillFrame(picture, at: CompatiblePreview.scrubPosition(for: slot))
                    }
                }
            }
        }
    }

    private func showStillFrame(_ image: NSImage, at time: Double) {
        displayedStillTime = time
        if stillPreview !== image { stillPreview = image }
    }

    private func cachedCompatibleFrame(_ slot: Int) -> NSImage? {
        let key = NSNumber(value: slot)
        if let cached = recentCompatibleFrames.object(forKey: key) { return cached }
        guard let data = compatibleFrames[slot], let picture = NSImage(data: data) else { return nil }
        recentCompatibleFrames.setObject(picture, forKey: key)
        return picture
    }

    private func stopScrubbing() {
        if isWheelScrubbing { wheelScrubTarget = nil }
        guard isScrubbing else { return }
        scrubRequests.cancel()
        player?.currentItem?.cancelPendingSeeks()
        beforeScrub = nil
    }

    private func cancelPreviewSeek() {
        let hasPendingSeek = seekRequestID != nil && !isScrubbing
        stopScrubbing()
        if hasPendingSeek { player?.currentItem?.cancelPendingSeeks() }
        seekTask?.cancel()
        seekTask = nil
        seekRequestID = nil
        resumeAfterSeek = false
        seekingPreview = false
        sharedPlayback?.pauseAndCancelPendingTransport()
        releaseSharedPreviewPriority()
    }

    func seekPreview(_ time: Double, resumePlayback: Bool = false, allowApproximate: Bool = true) {
        previewInteractionRevision &+= 1
        guard !isSwitchingLibrary, let previewFile, canBrowseFrames, time.isFinite, time >= 0 else { return }
        noteMarkingActivity()
        stopScrubbing()
        if seekRequestID != nil { player?.currentItem?.cancelPendingSeeks() }
        seekTask?.cancel()
        let target = boundedPreviewTime(time, duration: duration)
        selectedHitTime = target
        let requestID = UUID()
        seekRequestID = requestID
        resumeAfterSeek = resumePlayback
        seekingPreview = true
        previewSeekFailed = false
        seekTask = Task {
            guard !Task.isCancelled, seekRequestID == requestID else { return }
            let device = previewFile.mountedVolumeDevice
            let previewPriority = catalog.native.diskReads.beginPreview(on: device)
            defer { catalog.native.diskReads.endPreview(previewPriority) }
            var didSeek = false
            if let player {
                didSeek = await seek(player, to: time, allowApproximate: allowApproximate) {
                    self.seekRequestID == requestID && self.player === player
                }
            } else if let url = try? await Task.detached(priority: .userInitiated, operation: { try previewFile.checkedURL() }).value,
                      !Task.isCancelled, seekRequestID == requestID {
                let picture = await CompatiblePreview.timelineFrame(for: url, at: target, duration: duration)
                guard !Task.isCancelled, seekRequestID == requestID else { return }
                if let picture {
                    showStillFrame(picture, at: target)
                    didSeek = true
                }
            }
            guard !Task.isCancelled, seekRequestID == requestID else { return }
            seekRequestID = nil
            seekTask = nil
            resumeAfterSeek = false
            seekingPreview = false
            if didSeek {
                if let time = player?.currentTime().seconds, time.isFinite, time >= 0 { selectedHitTime = time }
                if resumePlayback { player?.play() }
            } else {
                selectedHitTime = stillPreview == nil ? nil : displayedStillTime
                previewSeekFailed = true
            }
        }
    }

    private func refreshMarks(for video: Video) {
        marksTask?.cancel()
        marksTask = Task {
            do {
                let result: ManualMarkList = try await catalog.run(["mark-list", String(video.sourceId), String(video.assetId)])
                guard !Task.isCancelled, self.video?.assetId == video.assetId,
                      self.video?.sourceId == video.sourceId else { return }
                savedMarks = result.marks
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func addMark(_ label: String, onStaged: () -> Void) {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        let isCover = text == ManualMark.coverLabel
        guard canSetCover, let video, player != nil || isCover else { return }
        guard !text.isEmpty else { errorMessage = "请输入标记标签。"; return }
        guard text.unicodeScalars.count <= 80, !text.unicodeScalars.contains(where: { $0.value < 32 }) else {
            errorMessage = "标签最多 80 个字符，不能包含换行或控制字符。"
            return
        }
        if let player, player.rate != 0 { player.pause() }
        let at = player?.currentTime().seconds ?? boundedPreviewTime(previewTime ?? 0, duration: duration)
        guard at.isFinite, at >= 0 else { errorMessage = "当前时间不可用，请稍后重试。"; return }
        let target = MarkTarget(video)
        lastEditedVideo = target
        let draft = ManualMark(id: UUID().uuidString.lowercased(), time: at, label: text)
        var drafts = markDrafts[target] ?? []
        if isCover {
            let committing = submittedIDs(for: target)
            drafts.removeAll { $0.label == ManualMark.coverLabel && !committing.contains($0.id) }
        }
        drafts.append(draft)
        markDrafts[target] = drafts
        noteMarkingActivity()
        onStaged()
    }

    func setMarkingPreviewActive(_ active: Bool) {
        markingPreviewActive = active
        if active { noteMarkingActivity() }
        else { markingDisk.stop() }
    }

    func noteMarkingActivity() {
        guard markingPreviewActive, previewVisible, canBrowseFrames, let previewFile else { return }
        markingDisk.renew(for: previewFile)
    }

    func submitCurrentMarks() {
        if let video, canSubmitCurrentMarks {
            noteMarkingActivity()
            enqueueMarks(for: MarkTarget(video))
        }
    }

    func retryFailedMarkSubmissions() {
        for target in Array(failedMarkTargets) { enqueueMarks(for: target) }
    }

    func submitAllMarksForQuit() async -> Bool {
        for target in Array(markDrafts.keys) { enqueueMarks(for: target) }
        if let markSubmissionTask { await markSubmissionTask.value }
        return draftCount == 0
    }

    private func submittedIDs(for target: MarkTarget) -> Set<String> {
        let pending = markQueue.lazy.filter { $0.target == target }.flatMap(\.drafts)
        let active = activeMarkSubmission.flatMap { $0.target == target ? $0.drafts : nil } ?? []
        return Set(pending.map(\.id)).union(active.map(\.id))
    }

    private func enqueueMarks(for target: MarkTarget, afterPreview: Bool = false) {
        if !afterPreview {
            for index in markQueue.indices where markQueue[index].target == target {
                markQueue[index].waitsForPreview = false
            }
        }
        let alreadySubmitted = submittedIDs(for: target)
        let drafts = (markDrafts[target] ?? []).filter { !alreadySubmitted.contains($0.id) }
        guard !drafts.isEmpty else { return }
        failedMarkTargets.remove(target)
        for start in stride(from: 0, to: drafts.count, by: 256) {
            markQueue.append(MarkSubmission(target: target, drafts: Array(drafts[start..<min(start + 256, drafts.count)]),
                                            waitsForPreview: afterPreview))
        }
        if markSubmissionTask == nil {
            markSubmissionTask = Task { await submitQueuedMarks() }
        }
    }

    private func submitQueuedMarks() async {
        while let first = markQueue.first {
            if first.waitsForPreview {
                let deadline = ContinuousClock.now + .seconds(4)
                while markQueue.first?.waitsForPreview == true, loadingPreview || seekingPreview || isScrubbing || sharedPreviewInProgress,
                      ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            let job = markQueue.removeFirst()
            activeMarkSubmission = job
            let target = job.target
            do {
                let data = try JSONEncoder().encode(job.drafts)
                let result: MarkCommitResult = try await catalog.run(
                    ["mark-commit", "--asset", String(target.asset), "--", String(target.source), target.path],
                    input: data, priority: .utility)
                applyMarkSubmission(result, for: target)
                let completed = Set(job.drafts.map(\.id))
                let remaining = markDrafts[target]?.filter { !completed.contains($0.id) } ?? []
                markDrafts[target] = remaining.isEmpty ? nil : remaining
                if !busy { status = "已提交 \(job.drafts.count) 条标记" }
                if let warning = result.warning { errorMessage = warning }
            } catch {
                markQueue.removeAll { $0.target == target }
                failedMarkTargets.insert(target)
                if !busy { status = "标记保存失败 · \((target.path as NSString).lastPathComponent)" }
                errorMessage = error.localizedDescription
            }
            activeMarkSubmission = nil
        }
        markSubmissionTask = nil
    }

    private func applyMarkSubmission(_ result: MarkCommitResult, for target: MarkTarget) {
        updateDisplayedMarks(for: target) { result.currentMarks ?? mergingMarks($0, changes: result.marks) }
        let labels = Set((result.currentMarks ?? result.marks).lazy.filter { !$0.isCover }.map(\.label))
        if tagsSource == target.source, !labels.isSubset(of: tags) {
            tags = TagOrder.sorted(Set(tags).union(labels))
        }
        if tagLibrarySource == target.source { refreshTags(for: target.source) }
        if selectedFolder == nil || selectedFolder == target.source, !labels.isSubset(of: searchTags) {
            searchTags = TagOrder.sorted(Set(searchTags).union(labels))
        }
        refreshMarkResults()
    }

    private func updateDisplayedMarks(for target: MarkTarget, updating update: ([ManualMark]) -> [ManualMark]) {
        if video?.sourceId == target.source && video?.assetId == target.asset {
            marksTask?.cancel()
            savedMarks = update(savedMarks)
        }
        var rows = results.videos
        var changed = false
        for index in rows.indices where rows[index].sourceId == target.source && rows[index].assetId == target.asset {
            rows[index].manualMarks = update(rows[index].manualMarks ?? [])
            changed = true
        }
        if changed { results.videos = rows }
        if var retained = retainedVideo, retained.sourceId == target.source, retained.assetId == target.asset {
            retained.manualMarks = update(retained.manualMarks ?? [])
            retainedVideo = retained
        }
    }

    private func refreshMarkResults(force: Bool = false) {
        markResultRevision += 1
        recentFirstPages.removeAll()
        let hasMarkQuery = searchMode == .marks && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard force || pageRequest != nil || hasMarkQuery else { return }
        let scope = (selectedFolder, searchMode, query, favoritesOnly)
        markResultsTask?.cancel()
        markResultsTask = Task {
            defer { if !Task.isCancelled { markResultsTask = nil } }
            do {
                try await Task.sleep(for: .milliseconds(180))
                guard scope == (selectedFolder, searchMode, query, favoritesOnly) else { return }
                refreshPage(.refreshResults)
            } catch {}
        }
    }

    private func mergingMarks(_ saved: [ManualMark], changes: [ManualMark]) -> [ManualMark] {
        var marks = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        for mark in changes { marks[mark.id] = mark }
        return marks.values.sorted { ($0.time, $0.id) < ($1.time, $1.id) }
    }

    func deleteMark(_ mark: ManualMark) {
        guard let video, !checkingPreviewIndex, previewError == nil, !isMovingCurrentVideo else { return }
        noteMarkingActivity()
        let target = MarkTarget(video)
        if let drafts = markDrafts[target], drafts.contains(where: { $0.id == mark.id }) {
            guard !submittedIDs(for: target).contains(mark.id) else {
                errorMessage = "这条标记正在提交，请在保存结束后删除。"
                return
            }
            let remaining = drafts.filter { $0.id != mark.id }
            markDrafts[target] = remaining.isEmpty ? nil : remaining
            if remaining.isEmpty { failedMarkTargets.remove(target) }
            return
        }
        guard !savingMark, previewIndexWriteWarning == nil else { return }
        savingMark = true
        Task {
            defer { savingMark = false }
            do {
                let result: ManualMarkResult = try await catalog.run(["mark-delete", "--asset", String(video.assetId), "--", String(video.sourceId),
                    video.relativePath, mark.id])
                updateDisplayedMarks(for: target) { $0.filter { $0.id != mark.id } }
                if tagLibrarySource == video.sourceId { refreshTags(for: video.sourceId) }
                if !scanning { status = "已删除标记" }
                if let warning = result.warning { errorMessage = warning }
                refreshMarkResults()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func refreshCurrentTags() {
        if !isSwitchingLibrary && tagLibrarySource == nil { refreshTags(for: currentTagSource) }
    }

    func setTagLibrarySource(_ source: Int?) {
        tagLibrarySource = source
        if let source { refreshTags(for: source) }
        else { refreshLibraryTags() }
    }

    func selectSearchTag(_ tag: String) {
        if selectedSearchTag == nil { freeTextMode = searchMode == .action ? .visual : searchMode }
        applyingSearchTag = true
        searchMode = .marks
        query = tag
        selectedSearchTag = tag
        applyingSearchTag = false
        load(page: 0)
    }

    private func refreshSearchTags() {
        guard !isSwitchingLibrary else { return }
        searchTagsTask?.cancel()
        let scope = selectedFolder
        if searchTagsScope != scope { searchTags = [] }
        searchTagsScope = scope
        guard ready, scope != ScanPreview.sourceID else { searchTags = []; return }
        searchTagsTask = Task {
            do {
                let args = ["tag-search-list"] + (scope.map { ["--source", String($0)] } ?? [])
                let result: ManualTagList = try await catalog.run(args)
                try Task.checkCancellation()
                guard selectedFolder == scope else { return }
                searchTags = TagOrder.sorted(result.tags.filter { $0 != ManualMark.coverLabel })
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func refreshLibraryTags() {
        guard !isSwitchingLibrary else { return }
        if catalog.testDatabase == nil, let scope = selectedFolder, scope > 0,
           tagLibrarySource == nil || tagLibrarySource == scope {
            searchTagsTask?.cancel()
            if searchTagsScope != scope { searchTags = [] }
            searchTagsScope = scope
            refreshTags(for: scope, shareWithSearch: true)
        } else {
            refreshCurrentTags()
            refreshSearchTags()
        }
    }

    private func refreshTags(for source: Int?, shareWithSearch: Bool = false) {
        tagsTask?.cancel()
        if tagsSource != source { tags = []; tagMarkCounts = [:]; tagNotice = nil }
        tagsSource = source
        tagLoadError = nil
        loadingTags = ready && source != nil
        guard ready, let source else { return }
        tagsTask = Task {
            defer { if !Task.isCancelled { loadingTags = false } }
            do {
                let result: ManualTagList = try await catalog.run(["tag-list", String(source)])
                try Task.checkCancellation()
                guard tagsSource == source else { return }
                tagMarkCounts = result.markCounts ?? [:]
                tags = TagOrder.sorted(result.tags.filter { $0 != ManualMark.coverLabel })
                if shareWithSearch, selectedFolder == source { searchTags = tags }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, tagsSource == source else { return }
                tagLoadError = error.localizedDescription
                if shareWithSearch, selectedFolder == source { refreshSearchTags() }
            }
        }
    }

    func deleteTag(_ name: String, source: Int) {
        guard !savingMark else { return }
        savingMark = true
        Task {
            defer { savingMark = false }
            do {
                let result: ManualTagResult = try await catalog.run(["tag-delete", "--", String(source), name])
                refreshMarkResults()
                if tagsSource == source { refreshTags(for: source) }
                refreshSearchTags()
                if let warning = result.warning { errorMessage = warning }
                status = "已删除标签"
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func saveTag(_ name: String, source: Int, replacing old: String? = nil) {
        guard !savingMark else { return }
        let text=name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { errorMessage="请输入标签名称。"; return }
        savingMark=true
        Task {
            defer { savingMark=false }
            do {
                let args = old.map { ["tag-rename", "--", String(source), $0, text] } ?? ["tag-add", "--", String(source), text]
                let result: ManualTagResult = try await catalog.run(args)
                if old != nil { refreshMarkResults() }
                if tagsSource == source { refreshTags(for: source) }
                refreshSearchTags()
                if let video, video.sourceId == source { refreshMarks(for: video) }
                if let warning=result.warning { errorMessage=warning }
                status = old == nil ? "已添加标签" : "已修改标签"
                if let old {
                    // Only follow the rename when this search is scoped to the renamed library.
                    // In an all-libraries search other libraries may still contain the old tag.
                    let unambiguousScope = selectedFolder == source ||
                        (selectedFolder == nil && results.sources.count == 1 && results.sources.first?.id == source)
                    if unambiguousScope && selectedSearchTag == old && query == old {
                        applyingSearchTag = true
                        let updated = text.precomposedStringWithCanonicalMapping
                        selectedSearchTag = updated
                        query = updated
                        applyingSearchTag = false
                        load(page: 0)
                    } else {
                        load(page: results.page)
                    }
                }
            } catch { errorMessage=error.localizedDescription }
        }
    }

    func refreshLegacyTags() {
        Task {
            do { let result: ManualTagList = try await catalog.run(["tag-legacy-list"]); legacyTagCount = result.tags.count }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func copyTags(from source: Int?, to target: Int, labels: [String] = []) {
        guard !savingMark else { return }
        savingMark = true
        Task {
            defer { savingMark = false }
            do {
                let args = source.map { ["tag-copy", String($0), String(target), "--"] + labels } ?? ["tag-legacy-copy", String(target)]
                let result: ManualTagResult = try await catalog.run(args)
                if tagsSource == target { refreshTags(for: target) }
                refreshSearchTags()
                status = "已新增 \(result.copied ?? 0) 个标签，跳过 \(result.skipped ?? 0) 个同名标签"
                tagNotice = status
                if let warning = result.warning { errorMessage = warning }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func importTags(from url: URL, to target: Int) {
        guard !savingMark else { return }
        savingMark = true
        tagNotice = nil
        Task {
            defer { savingMark = false }
            do {
                let result: ManualTagResult = try await catalog.run(["tag-import", "--", String(target), url.path])
                if tagsSource == target { refreshTags(for: target) }
                refreshSearchTags()
                status = "已导入 \(result.copied ?? 0) 个标签，跳过 \(result.skipped ?? 0) 个已有标签"
                tagNotice = status
                if let warning = result.warning { errorMessage = warning }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func refreshStorage() async throws {
        if supportsStorageSettings { storage = try await catalog.run(["storage"]) }
    }

    private func work(
        _ message: String, isScan: Bool = false, keepPage: Bool = false,
        perform: @escaping @MainActor () async throws -> String
    ) {
        guard !busy else { return }
        if !isScan {
            recentFirstPages.removeAll()
            cancelPageRequest()
            isLoadingResults = false
        }
        busy = true
        scanning = isScan
        status = message
        operationID = UUID()
        operation = Task {
            defer {
                if isScan {
                    recentFirstPages.removeAll { page in
                        page.sources.first?.root == activeScanListingRoot || pictureIndexScope != nil
                    }
                    scanPreview = nil
                    openLibraryBeingAdded = false
                    if results.sources.contains(where: { $0.id == ScanPreview.sourceID }) {
                        results.sources.removeAll { $0.id == ScanPreview.sourceID }
                    }
                    if selectedFolder == ScanPreview.sourceID { selectFolder(scanRegistration) }
                    scanRegistration = nil
                }
                activeScanFolder = nil
                activeScanListingRoot = nil
                scanCanPause = false
                pictureIndexScope = nil
                analyzingActions = false
                busy = false
                scanning = false
                automaticScan = nil
                operation = nil
                operationID = nil
                if isScan || keepPage || isSwitchingLibrary { refreshPage(.refreshCatalog) }
                else { load(page: 0, reason: .refreshCatalog) }
                if isScan, let tagLibrarySource, tagLibrarySource != selectedFolder { refreshTags(for: tagLibrarySource) }
                if let video, !video.isPending { refreshMarks(for: video) }
                resumePendingScans()
            }
            do {
                status = try await perform()
            } catch is CancellationError {
                if let automaticScan { deferredAutomaticScans.insert(automaticScan) }
                status = analyzingActions ? "动作分析已停止" : pictureIndexScope == nil ? "扫描已停止" : "画面索引已停止"
            } catch {
                if let automaticScan { deferredAutomaticScans.insert(automaticScan) }
                if let activeScanFolder {
                    deferredAutomaticScans.insert(activeScanFolder.standardizedFileURL.resolvingSymlinksInPath().path)
                }
                if ready { try? await refreshStorage() }
                status = "操作失败"
                errorMessage = error.localizedDescription
            }
        }
    }
}
