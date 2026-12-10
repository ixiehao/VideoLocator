import SwiftUI

struct AutoTagSuggestion: Decodable, Identifiable {
    struct ID: Hashable {
        let asset: Int
        let label: String
    }

    let video: Video
    let label: String
    let time: Double
    var id: ID { ID(asset: video.assetId, label: label) }
    var timecode: String { Self.timecode(time) }

    static func timecode(_ time: Double) -> String {
        guard let milliseconds = Int(exactly: (time * 1000).rounded()), milliseconds >= 0 else { return "—" }
        let seconds = milliseconds / 1000
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d.%03d", seconds / 3600, seconds / 60 % 60, seconds % 60, milliseconds % 1000)
            : String(format: "%02d:%02d.%03d", seconds / 60, seconds % 60, milliseconds % 1000)
    }

    var write: AutoTagWrite.Mark {
        .init(asset: Int64(video.assetId), relativePath: video.relativePath, label: label, time: time)
    }
}

struct AutoTagActivity: Decodable {
    enum Phase: String, Decodable { case examples, targets }
    enum State: String, Decodable {
        case checking, frame, reused, suggested, unreadable, unverified
        case noMatch = "no_match"
    }

    let phase: Phase
    let state: State
    let position: Int
    let total: Int
    let name: String
    let time: Double?
    let jpeg: Data?
    let video: Video?
    let label: String?
    let count: Int?

    var suggestionID: AutoTagSuggestion.ID? {
        guard let video, let label else { return nil }
        return .init(asset: video.assetId, label: label)
    }

    static let prefix = "AUTO_TAG_ACTIVITY "

    static func parse(_ message: String) -> Self? {
        guard message.hasPrefix(prefix) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(Self.self, from: Data(message.dropFirst(prefix.count).utf8))
    }
}

struct AutoTagReport: Decodable {
    let libraryId: String
    var suggestions: [AutoTagSuggestion]
    let eligible: Int
    let analyzed: Int
    let failed: Int
    let frames: Int
    let dense: Bool
    let learnedLabels: Int
    let preflightLabels: Int
    let preflightChecks: Int
    let preflightCorrect: Int
    let validatedLabels: [String]
    let calibratedPilot: Bool
    let calibratedProposed: Int?
    let sampleLabels: Int
    let eligibleSampleLabels: Int
    let readableSampleLabels: Int
    let unreadableSampleVideos: Int
    let unverifiedSampleVideos: Int
    let unverifiedVideos: Int
    let featureCache: String?

    var stoppedAtPreflight: Bool { learnedLabels > 0 && preflightLabels == 0 }
}

private struct AutoTagContext: Encodable {
    let features: String
    let volume: AutoTagVolume?
}

@MainActor
final class AutoTagReviewSession: ObservableObject {
    @Published private(set) var source: SourceFolder?
    @Published private(set) var report: AutoTagReport?
    @Published private(set) var history: AutoTagBatch?
    @Published private(set) var phase: String?
    @Published private(set) var activity: AutoTagActivity?
    @Published private(set) var recentSuggestion: AutoTagActivity?
    @Published private(set) var followsAnalysis = false
    @Published private(set) var writing = false
    @Published private(set) var error: String?
    @Published private(set) var notice: LibraryMessage?
    @Published var selected = Set<AutoTagSuggestion.ID>()
    private var analysis: Task<Void, Never>?
    private var job: UUID?
    private var featureCache: String?

    var running: Bool { analysis != nil }
    var didStart: Bool { running || report != nil || error != nil }
    var selectedCount: Int { selected.count }
    var allSelected: Bool { !(report?.suggestions.isEmpty ?? true) && selectedCount == report?.suggestions.count }

    var progressTitle: String {
        let fields = phase?.split(separator: " ") ?? []
        guard fields.count == 4 else { return VL("正在载入画面分析模型…") }
        switch fields[1] {
        case "volume":
            if fields[2] == "0" { return VL("正在核对素材库…") }
            return VL("核对移动硬盘指纹 \(String(fields[2]))／2 · \(String(fields[3]))%")
        case "examples":
            return VL("读取人工标记样本 \(String(fields[2]))／\(String(fields[3]))")
        case "validation":
            return VL("验证人工标记样本 \(String(fields[2]))／\(String(fields[3]))")
        case "calibration_frames":
            return VL("读取本库的更多人工标记 \(String(fields[2]))／\(String(fields[3]))")
        case "calibration":
            return VL("验证本库标签模型 \(String(fields[2]))／\(String(fields[3]))")
        case "shape_validation":
            return VL("验证本机视觉特征 \(String(fields[2]))／\(String(fields[3]))")
        case "targets":
            return VL("匹配待标记影片 \(String(fields[2]))／\(String(fields[3]))")
        default:
            return VL("正在载入画面分析模型…")
        }
    }

    func open(_ folder: SourceFolder, store: LibraryStore) {
        guard !writing else { return }
        guard source?.id != folder.id || !didStart else { return }
        cancel()
        if source?.id != folder.id { featureCache = nil }
        source = folder
        report = nil
        history = nil
        notice = nil
        start(store: store)
    }

    func start(store: LibraryStore, dense: Bool = false, fullCalibrated: Bool = false) {
        guard let source, !running, !writing else { return }
        let request = UUID()
        job = request
        report = nil
        notice = nil
        error = nil
        selected = []
        activity = nil
        recentSuggestion = nil
        followsAnalysis = true
        phase = "AUTO_TAG_PROGRESS volume 0 0"
        analysis = Task { [self] in
            do {
                let history: AutoTagBatch = try await store.catalog.run(
                    ["auto-tag-history", "--verify-volume", String(source.id)]
                ) { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.job == request, self.phase?.hasPrefix("AUTO_TAG_PROGRESS volume ") == true
                        else { return }
                        self.phase = message
                    }
                }
                guard job == request else { return }
                self.history = history
                phase = "AUTO_TAG_PROGRESS model 0 0"
                let encoder = JSONEncoder()
                encoder.keyEncodingStrategy = .convertToSnakeCase
                let context = try encoder.encode(AutoTagContext(features: featureCache ?? "", volume: history.volume))
                var args = ["auto-tag-suggest", "--source", String(source.id),
                            "--worker", store.catalog.worker, "--session-context"]
                if dense { args.append("--dense") }
                if fullCalibrated { args.append("--full-calibrated") }
                let result: AutoTagReport = try await store.catalog.run(args, input: context, priority: .utility) { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.job == request else { return }
                        if let update = AutoTagActivity.parse(message) {
                            if update.state == .suggested {
                                // The last suggestion may arrive with the final report.
                                if self.analysis != nil || self.pendingSuggestion(for: update) != nil {
                                    self.recentSuggestion = update
                                }
                            } else if self.analysis != nil {
                                self.activity = update
                            }
                        } else if self.analysis != nil, message.hasPrefix("AUTO_TAG_PROGRESS ") {
                            self.phase = message
                        }
                    }
                }
                guard job == request else { return }
                featureCache = result.featureCache ?? featureCache
                report = result
            } catch is CancellationError {
            } catch {
                guard job == request else { return }
                self.error = error.localizedDescription
                recentSuggestion = nil
            }
            if job == request {
                analysis = nil
                phase = nil
                activity = nil
            }
        }
    }

    func cancel() {
        job = nil
        analysis?.cancel()
        analysis = nil
        phase = nil
        activity = nil
        recentSuggestion = nil
        followsAnalysis = false
    }

    func preview(_ suggestion: AutoTagSuggestion, store: LibraryStore) {
        followsAnalysis = false
        store.previewAutoTag(suggestion)
    }

    func pendingSuggestion(for activity: AutoTagActivity) -> AutoTagSuggestion? {
        guard let id = activity.suggestionID else { return nil }
        return report?.suggestions.first { $0.id == id }
    }

    func toggleAll() {
        selected = allSelected ? [] : Set((report?.suggestions ?? []).map(\.id))
    }

    func confirm(store: LibraryStore) {
        guard !writing, !running, let source, let report else { return }
        let chosen = report.suggestions.filter { selected.contains($0.id) }
        let current = chosen.filter(store.canConfirmAutoTag)
        guard !current.isEmpty else {
            notice = "所选影片已有待保存的人工标记。"
            return
        }
        let payload = AutoTagWrite(libraryID: report.libraryId, marks: current.map(\.write))
        let request = Set(current.map(\.id))
        write(["auto-tag-confirm", String(source.id)], payload: payload, store: store) { result in
            let handledAssets = Set(chosen.map { $0.video.assetId })
            self.report?.suggestions.removeAll { handledAssets.contains($0.video.assetId) }
            if let asset = self.recentSuggestion?.video?.assetId, handledAssets.contains(asset) {
                self.recentSuggestion = nil
            }
            self.selected.subtract(request)
            self.selected.formIntersection(Set((self.report?.suggestions ?? []).map(\.id)))
            let skipped = chosen.count - result.count
            self.notice = skipped > 0 ? "已添加 \(result.count) 条，跳过 \(skipped) 条有变化的建议。" : "已添加 \(result.count) 条标签。"
        }
    }

    func undo(store: LibraryStore) {
        guard !writing, !running, let source, let history, let prefix = history.prefix, let libraryID = history.libraryId else { return }
        write(["auto-tag-undo", String(source.id), prefix, libraryID], payload: nil, store: store) { result in
            self.notice = "已撤销 \(result.count) 条标签。"
        }
    }

    private func write(_ args: [String], payload: AutoTagWrite?, store: LibraryStore,
                       apply: @escaping (AutoTagBatch) -> Void) {
        guard let source else { return }
        writing = true
        error = nil
        notice = nil
        Task {
            defer { writing = false }
            do {
                let data = try payload.map { try JSONEncoder().encode($0) }
                let result: AutoTagBatch = try await store.catalog.run(args, input: data, priority: .utility)
                apply(result)
                if let warning = result.warning { self.error = warning }
                if result.count > 0 { store.refreshAfterAutoTags(source: source.id) }
                history = try? await store.catalog.run(["auto-tag-history", String(source.id)])
            } catch {
                self.error = error.localizedDescription
                history = try? await store.catalog.run(["auto-tag-history", String(source.id)])
            }
        }
    }
}

struct AutoTagReviewView: View {
    @ObservedObject var review: AutoTagReviewSession
    let store: LibraryStore
    let close: () -> Void
    let showComponents: () -> Void
    @State private var confirmUndo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Tabler(name: "photo-spark", size: 17).foregroundStyle(LibraryPalette.accent)
                    Text(VL("一键加标签")).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(VL("返回素材"), action: close)
                }
                if let source = review.source {
                    Text(source.name).font(.subheadline.weight(.medium)).lineLimit(1)
                }
                Text(VL("从当前素材库的人工标记找相似画面，确认后写入标签。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            LibraryRule()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            LibraryRule()
            footer
        }
        .background(LibraryPalette.surface)
        .alert(VL("撤销最近一批标签？"), isPresented: $confirmUndo) {
            Button(VL("撤销"), role: .destructive) { review.undo(store: store) }
            Button(VL("取消"), role: .cancel) {}
        } message: {
            Text(VL("将从当前素材库撤销最近添加的 \(review.history?.count ?? 0) 条建议标签。"))
        }
    }

    @ViewBuilder
    private var content: some View {
        if review.running {
            VStack(spacing: 12) {
                ProgressView()
                Text(review.progressTitle).font(.callout)
                Button(VL("取消")) { review.cancel() }
            }
        } else if let report = review.report, !report.suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Button(review.allSelected ? VL("取消全选") : VL("全选")) { review.toggleAll() }
                    Text(VL("已勾选 \(review.selectedCount) 条")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.padding(10).disabled(review.writing)
                LibraryRule()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(report.suggestions) { suggestion in
                            row(suggestion)
                            LibraryRule()
                        }
                    }
                }
            }
        } else {
            VStack(spacing: 9) {
                Text(emptyTitle).font(.headline)
                if let detail = emptyDetail {
                    Text(detail).foregroundStyle(.secondary)
                }
                if let report = review.report, report.analyzed > 0, !report.dense, report.calibratedProposed == nil,
                   review.notice == nil, review.error == nil {
                    Button(VL("加密取帧补查")) { review.start(store: store, dense: true) }
                        .disabled(review.writing)
                }
                if review.error != nil {
                    Button(VL("模型与推理库"), action: showComponents)
                }
            }.multilineTextAlignment(.center).padding(16)
        }
    }

    private func row(_ suggestion: AutoTagSuggestion) -> some View {
        HStack(spacing: 10) {
            Toggle(VL("勾选标签建议"), isOn: Binding(
                get: { review.selected.contains(suggestion.id) },
                set: { checked in
                    if checked { review.selected.insert(suggestion.id) }
                    else { review.selected.remove(suggestion.id) }
                }
            ))
            .labelsHidden().toggleStyle(.checkbox).disabled(review.writing)
            Button {
                review.preview(suggestion, store: store)
            } label: {
                MediaThumbnail(video: suggestion.video, time: suggestion.time)
                    .frame(width: 96, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(VL("预览 \(suggestion.video.name) 的 \(suggestion.timecode)"))
            .help(VL("跳到这个画面"))
            VStack(alignment: .leading, spacing: 5) {
                Text(suggestion.video.name).lineLimit(1).help(suggestion.video.relativePath)
                HStack(spacing: 8) {
                    Text(suggestion.label).fontWeight(.semibold).foregroundStyle(LibraryPalette.accent)
                    Text(suggestion.timecode).monospacedDigit().foregroundStyle(.secondary)
                }.font(.caption).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let report = review.report {
                Text(VL("检查 \(report.analyzed)／\(report.eligible) 部 · \(report.preflightLabels) 个标签通过验证"))
                    .font(.caption).foregroundStyle(.secondary)
                if !report.validatedLabels.isEmpty {
                    let names = report.validatedLabels.joined(separator: " · ")
                    Text(VL("通过验证的标签 \(names)"))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).help(names)
                }
                if report.frames > 0 {
                    Text(VL("已分析 \(report.frames.formatted()) 个抽样画面"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let proposed = report.calibratedProposed {
                    Text(VL("本库交叉验证 · \(proposed) 次判断中 \(report.preflightCorrect) 次对上人工标记"))
                        .font(.caption).foregroundStyle(.secondary)
                } else if report.preflightChecks > 0 {
                    Text(VL("核对 \(report.preflightChecks) 处人工标记 · 找回 \(report.preflightCorrect) 处"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if report.unverifiedSampleVideos + report.unreadableSampleVideos > 0 {
                    Text(VL("无法核对 \(report.unverifiedSampleVideos) 部样本 · 无法取帧 \(report.unreadableSampleVideos) 部样本"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if report.failed > 0 {
                    Text(VL("无法核对 \(report.unverifiedVideos) 部待标记影片 · 无法取帧 \(report.failed - report.unverifiedVideos) 部待标记影片"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if report.eligibleSampleLabels > report.readableSampleLabels {
                    Text(VL("\(report.eligibleSampleLabels - report.readableSampleLabels) 个标签缺少可读取的样本"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if report.sampleLabels > report.eligibleSampleLabels {
                    Text(VL("\(report.sampleLabels - report.eligibleSampleLabels) 个标签只有一部样本影片"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let notice = review.notice { Text(VL(notice)).font(.caption) }
            if let error = review.error {
                Text(VLStatus(error)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { secondaryActions; Spacer(minLength: 0); confirmButton }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) { secondaryActions }
                    HStack { Spacer(minLength: 0); confirmButton }
                }
            }
            .disabled(review.running || review.writing)
        }
        .padding(12)
    }

    @ViewBuilder
    private var secondaryActions: some View {
        if let report = review.report, report.calibratedPilot {
            Button(VL("完整查找 \(report.eligible) 部影片")) { review.start(store: store, fullCalibrated: true) }
        } else {
            Button(review.report?.stoppedAtPreflight == true ? VL("重新验证样本") : VL("重新查找")) {
                review.start(store: store)
            }
        }
        if review.history?.prefix != nil {
            Button(VL("撤销上次添加")) { confirmUndo = true }
        }
    }

    private var confirmButton: some View {
        Button {
            review.confirm(store: store)
        } label: {
            Label {
                Text(review.writing ? VL("正在保存…") : VL("确认添加"))
            } icon: {
                Tabler(name: "check", size: 14)
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(review.selectedCount == 0)
    }

    private var emptyTitle: String {
        if let notice = review.notice { return VL(notice) }
        if review.error != nil { return VL("暂时无法完成查找") }
        guard let report = review.report else { return VL("已取消查找。") }
        if report.eligible == 0 { return VL("当前库没有待加标签的影片") }
        if report.sampleLabels == 0 { return VL("当前库没有已保存的人工标记") }
        if report.eligibleSampleLabels == 0 { return VL("人工标记样本不足") }
        if report.readableSampleLabels == 0 { return VL("样本影片读取不完整") }
        if report.stoppedAtPreflight { return VL("人工样本未通过匹配验证") }
        if report.learnedLabels == 0, report.preflightLabels == 0 {
            return VL("人工标记的画面差异太大，暂时无法匹配")
        }
        if report.analyzed == 0 { return VL("无法读取待标记影片") }
        if report.calibratedPilot { return VL("试查完成 · 0 条建议") }
        return VL(report.failed == 0 ? "分析完成 · 0 条建议" : "部分影片已检查 · 0 条建议")
    }

    private var emptyDetail: String? {
        guard review.notice == nil, review.error == nil, let report = review.report, report.eligible > 0 else { return nil }
        if report.sampleLabels == 0 { return VL("提交人工标记后，点「重新查找」。") }
        if report.eligibleSampleLabels == 0 { return VL("每个标签至少需要两部不同影片中的人工标记。") }
        if report.readableSampleLabels == 0, report.unverifiedSampleVideos > 0 {
            return VL("请确认样本文件仍在素材库里。文件有变动时，可快速重新扫描。")
        }
        if report.stoppedAtPreflight {
            return VL("当前模型无法从人工样本中可靠区分标签，已跳过 \(report.eligible) 部待标记影片。")
        }
        if report.calibratedPilot {
            return VL("试查了 \(report.analyzed) 部影片，完整查找会检查全部 \(report.eligible) 部。")
        }
        if report.analyzed > 0 {
            return VL("已检查的画面中，没有候选达到相似度和样本一致性要求。")
        }
        return nil
    }

}

struct AutoTagPreviewPane: View {
    @ObservedObject var review: AutoTagReviewSession
    let store: LibraryStore
    @Binding var showTagLibrary: Bool

    var body: some View {
        if review.followsAnalysis {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Tabler(name: "photo-spark", size: 16).foregroundStyle(LibraryPalette.accent)
                    Text(VL("标签分析预览")).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 43)
                LibraryRule()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if review.running {
                            currentActivity
                        } else {
                            reviewStatus
                        }
                        if let suggestion = review.recentSuggestion {
                            if let pending = review.pendingSuggestion(for: suggestion) {
                                Button {
                                    review.preview(pending, store: store)
                                } label: {
                                    suggestionCard(suggestion)
                                }
                                .buttonStyle(.plain)
                                .help(VL("跳到这个画面"))
                            } else {
                                suggestionCard(suggestion)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
            }
            .background(LibraryPalette.surface)
            .accessibilityIdentifier("auto-tag-preview")
        } else {
            LibraryPreviewPane(store: store, showTagLibrary: $showTagLibrary)
        }
    }

    @ViewBuilder
    private var currentActivity: some View {
        if let update = review.activity {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(VL(update.phase == .examples ? "人工标记样本" : "待标记影片"))
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    Text("\(update.position) / \(update.total)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                frame(update)
                    .aspectRatio(16.0 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                filename(update)
                Text(status(update)).font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text(review.progressTitle).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var reviewStatus: some View {
        if review.writing && review.notice == nil {
            Text(VL("正在保存…")).font(.callout)
        } else if let notice = review.notice {
            Text(VL(notice)).font(.callout)
        } else if let error = review.error {
            Text(VLStatus(error)).font(.callout).foregroundStyle(.secondary)
        } else if let report = review.report, !report.suggestions.isEmpty {
            Text(VL("有 \(report.suggestions.count) 条建议待确认。"))
                .font(.callout)
        } else if review.report?.stoppedAtPreflight == true {
            Text(VL("人工样本未通过匹配验证")).font(.callout).foregroundStyle(.secondary)
        } else if review.report != nil {
            Text(VL("没有待确认的建议。")).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func suggestionCard(_ activity: AutoTagActivity) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Tabler(name: "tag", size: 14)
                Text(VL("最近建议 · 待确认"))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(LibraryPalette.accent)
            HStack(spacing: 10) {
                frame(activity)
                    .frame(width: 108, height: 61)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 5) {
                    if let label = activity.label {
                        Text(label).font(.callout.weight(.semibold))
                            .lineLimit(1).help(label)
                    }
                    filename(activity)
                    if review.running, let count = activity.count {
                        Text(VL("已找到 \(count) 条建议"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 9))
    }

    private func filename(_ activity: AutoTagActivity) -> some View {
        Text(activity.name).font(.callout).lineLimit(1)
            .truncationMode(.middle).help(activity.name)
    }

    private func frame(_ activity: AutoTagActivity) -> some View {
        Group {
            if let jpeg = activity.jpeg, let image = NSImage(data: jpeg) {
                ThumbnailImage(image: image)
            } else if let video = activity.video {
                MediaThumbnail(video: video, time: activity.time, allowDiskReads: false)
            } else {
                ThumbnailImage(image: nil)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let time = activity.time {
                Text(AutoTagSuggestion.timecode(time))
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
                    .padding(5)
            }
        }
    }

    private func status(_ activity: AutoTagActivity) -> String {
        switch activity.state {
        case .checking: return VL("正在核对影片…")
        case .frame: return VL("正在分析画面…")
        case .reused: return VL("正在复用画面特征…")
        case .unreadable: return VL("本片无法取帧，已跳过。")
        case .unverified: return VL("本片无法核对，已跳过。")
        case .noMatch: return VL("本片暂无建议。")
        case .suggested: return VL("最近建议 · 待确认")
        }
    }
}
