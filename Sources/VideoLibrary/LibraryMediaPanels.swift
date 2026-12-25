import AVKit
import MediaPlayback
import SwiftUI
#if canImport(NextFramePlayerKit)
import NextFramePlayerKit
#endif

struct FavoriteMenuButton: View {
    @ObservedObject var store: LibraryStore
    let video: Video

    var body: some View {
        if store.supportsStorageSettings {
            Button(video.isFavorite ? VL("取消精品") : VL("设为精品")) { store.toggleFavorite(video) }
                .disabled(!store.canSetFavorite(video))
        }
    }
}

struct FavoriteBadge: View {
    var body: some View {
        Text(VL("精品"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(LibraryPalette.accent)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

struct LibraryGallery: View {
    @ObservedObject var store: LibraryStore
    let confirmTrash: (Video) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 164), spacing: 14)], spacing: 14) {
            ForEach(store.results.videos) { video in
                LibraryGalleryCard(store: store, video: video,
                                   selected: store.selectedVideo == video.id,
                                   confirmTrash: confirmTrash)
            }
        }
        .padding(16)
        .background(LibraryPalette.canvas)
        .accessibilityIdentifier("catalog-gallery")
    }
}

private struct LibraryGalleryCard: View {
    let store: LibraryStore
    let video: Video
    let selected: Bool
    let confirmTrash: (Video) -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let border: Color = selected ? LibraryPalette.accent
            : hovering ? LibraryPalette.accent.opacity(0.5) : LibraryPalette.rule
        Button {
            store.selectVideo(video)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                MediaThumbnail(video: video, allowDiskReads: store.allowsListingThumbnailReads(video))
                    .aspectRatio(16.0 / 9, contentMode: .fit)
                    .overlay(alignment: .bottomTrailing) {
                        if let at = video.hitTime {
                            timeBadge("\(video.actionUncertain.map { $0 ? VL("待复核") : VL("候选") } ?? VL("命中")) \(videoTime(at))",
                                      color: LibraryPalette.primaryAction)
                        } else if let duration = video.duration {
                            timeBadge(videoTime(duration), color: .black.opacity(0.78))
                        }
                    }
                Rectangle().fill(LibraryPalette.rule).frame(height: 1)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 4) {
                        Text(video.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
                        if video.isFavorite { FavoriteBadge() }
                    }
                    Text(video.hitTimes.map { VL("\($0.count.formatted()) 处\(video.reviewTimes == nil ? VL("命中") : VL("候选")) · \(video.source)") } ?? "\(video.source) · \(video.size)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(selected ? LibraryPalette.accentFill : (hovering ? LibraryPalette.hoverFill : LibraryPalette.surface))
            .clipShape(shape)
            .overlay { shape.strokeBorder(border, lineWidth: selected ? 2 : 1) }
            .shadow(color: LibraryPalette.shadow.opacity(hovering && !selected ? 0.18 : 0),
                    radius: hovering && !selected ? 7 : 0, x: 0, y: hovering && !selected ? 3 : 0)
            .contentShape(shape)
            .animation(.easeOut(duration: 0.14), value: hovering)
            .animation(.easeOut(duration: 0.14), value: selected)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(video.relativePath)
        .accessibilityLabel(video.name)
        .accessibilityValue((video.isFavorite ? VL("精品，") : "") + cardDetails)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            FavoriteMenuButton(store: store, video: video)
            Button(VL("移到废纸篓…"), role: .destructive) { confirmTrash(video) }
                .disabled(!store.canTrash(video))
        }
    }

    private func timeBadge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(color, in: .rect(cornerRadius: 4))
            .shadow(color: .black.opacity(0.22), radius: 2, x: 0, y: 1)
            .padding(6)
            .accessibilityHidden(true)
    }

    private var cardDetails: String {
        if let at = video.hitTime {
            let count = video.hitTimes?.count ?? 1
            return VL("\(count) 处命中，最佳命中 \(videoTime(at))，\(video.source)，\(video.size)")
        }
        if let duration = video.duration {
            return VL("时长 \(videoTime(duration))，\(video.source)，\(video.size)")
        }
        return "\(video.source)，\(video.size)"
    }
}

struct LibraryPreviewPane: View {
    @ObservedObject var store: LibraryStore
    @Binding var showTagLibrary: Bool
    @State private var markLabel = ""
    @State private var markToDelete: ManualMark?
    @State private var expandedPlayer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(store.video?.name ?? VL("片段预览")).font(.headline).lineLimit(1)
                    .truncationMode(.middle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { expandedPlayer = true } label: { LibraryActionLabel(title: VL("放大观看"), icon: "arrows-maximize") }
                    .controlSize(.small)
                    .disabled(!store.canBrowseFrames || store.loadingPreview)
                    .help(VL("在更大的窗口观看当前视频"))
            }
            .padding(.horizontal, 16)
            .frame(height: 43)
            Divider().overlay(LibraryPalette.rule)
            if let video = store.previewVideo {
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 9) {
                            player(for: video, height: min(232, max(140, viewport.size.height * 0.32)))
                            clipTimelineDetails(store, video: video) { markToDelete = $0 }
                            markEditor
                            metadata(video)
                        }
                        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 56)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .id(video.id)
                }
            } else {
                VStack(spacing: 10) {
                    Tabler(name: "movie", size: 24)
                        .foregroundStyle(LibraryPalette.accent)
                        .frame(width: 48, height: 48)
                        .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 12))
                    Text(VL("选择一个视频查看预览。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(LibraryPalette.surface)
        .accessibilityIdentifier("clip-preview")
        .onChange(of: store.selectedVideo) { _, _ in
            markLabel = ""
            expandedPlayer = false
        }
        .onChange(of: expandedPlayer) { _, expanded in
            if expanded { store.finishPreviewWheel() }
        }
        .sheet(isPresented: $expandedPlayer) {
            ExpandedClipPlayer(store: store) { expandedPlayer = false }
        }
        .confirmationDialog(markToDelete?.isCover == true ? VL("移除这次封面设置？") : VL("删除这个标记？"), isPresented: Binding(
            get: { markToDelete != nil }, set: { if !$0 { markToDelete = nil } })) {
            if let mark = markToDelete {
                Button(mark.isCover ? VL("移除封面设置") : VL("删除标记"), role: .destructive) {
                    store.deleteMark(mark); markToDelete = nil
                }
            }
        } message: { Text(VL("只删除标签，不会更改原视频。")) }
    }

    private func player(for video: Video, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.black.frame(height: height)
                .overlay {
                    if expandedPlayer {
                        Text(VL("正在放大观看"))
                            .font(.callout).foregroundStyle(.white.opacity(0.7))
                    } else if let player = store.player {
                        LibraryClipPlayer(player: player).accessibilityLabel(VL("视频播放器"))
                            .overlay { if store.loadingPreview { loadingIndicator(for: video) } }
                    } else if let frame = store.stillPreview {
                        StillClipPreview(frame: frame)
                    } else if store.loadingPreview {
                        loadingIndicator(for: video)
                    } else if let error = store.previewError {
                        Text(VLStatus(error))
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.87))
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                            .help(VLStatus(error))
                            .padding(12)
                    } else {
                        Text(VL("选择视频以载入预览"))
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .playbackWheelSeek(isEnabled: !expandedPlayer && store.canUsePreviewWheel,
                                   onMove: store.movePreviewWithWheel, onEnd: store.finishPreviewWheel)
                .onDisappear(perform: store.finishPreviewWheel)
            if !expandedPlayer && store.canBrowseFrames {
                clipControls(store)
            }
        }
        .clipShape(.rect(cornerRadius: 8))
    }

    private func loadingIndicator(for video: Video) -> some View {
        ZStack {
            if let frame = ThumbnailCache.cached(video, at: video.coverTime, cover: true) {
                Image(nsImage: frame).resizable().scaledToFit().accessibilityHidden(true)
                Color.black.opacity(0.48)
            }
            ProgressView(VL("正在载入视频…"))
                .tint(.white)
                .foregroundStyle(.white)
                .controlSize(.small)
        }
        .allowsHitTesting(false)
    }

    private var revealButton: some View {
        Button {
            store.reveal()
        } label: {
            Text(VL("在 Finder 中显示"))
        }
        .buttonStyle(.link)
        .font(.caption)
        .disabled(!store.canReveal)
        .help(VL("在 Finder 中定位原视频"))
    }

    private var markEditor: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider().overlay(LibraryPalette.rule)
            ViewThatFits(in: .horizontal) {
                markHeader
                VStack(alignment: .leading, spacing: 5) {
                    markHeaderTitle
                    markHeaderActions.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if store.seekingPreview || store.sharedPreviewInProgress {
                Text(VL("正在定位画面…")).font(.caption).foregroundStyle(.secondary)
            }
            if store.checkingPreviewIndex {
                Text(VL("正在核对原文件，完成后可使用已有标记。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if store.video?.isPending == true {
                Text(VL("这个视频正在建立索引，完成后即可标记。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.isMovingCurrentVideo {
                Text(VL("影片正在移动。")).font(.caption).foregroundStyle(.secondary)
            }
            tagSuggestions(store.markSuggestions)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    labelField
                    addMarkButton.fixedSize()
                    Spacer(minLength: 0)
                    commitMarksButton
                }
                VStack(alignment: .leading, spacing: 6) {
                    labelField
                    HStack(spacing: 8) { addMarkButton; Spacer(minLength: 0); commitMarksButton }
                }
            }
            if store.currentDraftCount > 0 {
                Text(store.isSubmittingCurrentMarks ? VL("正在保存 · \(store.currentDraftCount) 条待提交") :
                     VL("\(store.currentDraftCount) 条待提交 · 切换影片时自动保存"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var markHeader: some View {
        HStack(spacing: 7) {
            markHeaderTitle
            Spacer(minLength: 0)
            markHeaderActions
        }
    }

    private var markHeaderTitle: some View {
        HStack(spacing: 8) {
            Text(VL("手动标记")).font(.subheadline.weight(.semibold))
            SetCoverButton(store: store, title: VLStatus(ManualMark.coverLabel)) { markToDelete = $0 }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var markHeaderActions: some View {
        HStack(spacing: 10) {
            revealButton
            Button(VL("管理标签库")) { showTagLibrary = true }
                .buttonStyle(.link)
                .font(.caption)
                .help(VL("添加或修改可复用的标签"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var labelField: some View {
        LibraryInput(placeholder: VL("输入标签"), text: $markLabel, icon: "tag")
            .frame(width: 140)
            .accessibilityLabel(VL("标记标签"))
            .onSubmit { submitMark() }
            .onChange(of: markLabel) { _, _ in store.noteMarkingActivity() }
    }

    private var canAddMark: Bool {
        let value = markLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value != ManualMark.coverLabel && canMark
    }

    private var canMark: Bool { store.canSetCover && store.player != nil }

    private var addMarkButton: some View {
        Button { submitMark() } label: { LibraryActionLabel(title: VL("标记当前画面"), icon: "plus") }
            .buttonStyle(LibraryButtonStyle())
            .disabled(!canAddMark)
            .help(VL("暂存当前画面的标记"))
    }

    private var commitMarksButton: some View {
        Button { store.submitCurrentMarks() } label: {
            LibraryActionLabel(title: VL("提交保存"), icon: "check")
        }
        .buttonStyle(LibraryButtonStyle(emphasis: .primary))
        .fixedSize()
        .disabled(!store.canSubmitCurrentMarks)
        .help(VL("一次保存这部影片的暂存标记"))
        .accessibilityIdentifier("commit-video-marks")
    }

    private func submitMark(_ tag: String? = nil) {
        let submitted = (tag ?? markLabel).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submitted.isEmpty, submitted != ManualMark.coverLabel, canMark else { return }
        let originalInput = markLabel
        let videoID = store.selectedVideo
        store.addMark(submitted) {
            if store.selectedVideo == videoID && markLabel == originalInput { markLabel = "" }
        }
    }

    private func tagSuggestions(_ tags: [String]) -> some View {
        // Adaptive columns keep each shortcut wide enough for its label: a fixed
        // six-column grid squeezed them to roughly 30 pt in the narrowest
        // preview pane (230 pt), forcing the caption to shrink to fit.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 4)],
                  alignment: .leading, spacing: 4) {
            ForEach(tags, id: \.self) { tag in
                Button { submitMark(tag) } label: {
                    Text(String(tag.prefix(4))).font(.caption).lineLimit(1).minimumScaleFactor(0.55)
                        .padding(.horizontal, 3)
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(LibraryPalette.accent)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverRing(RoundedRectangle(cornerRadius: 6), enabled: canMark)
                .disabled(!canMark)
                .opacity(canMark ? 1 : 0.5)
                .help(VL("用“\(tag)”标记当前画面"))
                .accessibilityLabel(VL("用\(tag)标记当前画面"))
            }
        }
    }

    private func metadata(_ video: Video) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider().overlay(LibraryPalette.rule)
            Text(VL("视频信息"))
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(VL("时长 \(videoTime(store.duration ?? video.duration))  ·  \(video.size)  ·  \(video.date.formatted(date: .numeric, time: .shortened))"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(VL("来源 \(video.source)  ·  \(video.relativePath)"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .help(video.relativePath)
        }
    }
}

private struct SetCoverButton: View {
    @ObservedObject var store: LibraryStore
    let title: String
    let remove: (ManualMark) -> Void

    var body: some View {
        let cover = store.coverMark
        let palette = LibraryPalette.coverTag
        let shape = RoundedRectangle(cornerRadius: 6)
        HStack(spacing: 0) {
            Button {
                store.addMark(ManualMark.coverLabel) {}
            } label: {
                HStack(spacing: 4) {
                    Tabler(name: "photo", size: 12)
                    Text(title).font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 7)
                .frame(height: 23)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!store.canSetCover)
            .opacity(store.canSetCover ? 1 : 0.53)
            .help(VL("将当前画面设为列表封面"))
            .accessibilityLabel(VL("设为封面"))
            .accessibilityValue(cover.map { VL("封面时间 \(videoTime($0.time))") } ?? VL("自动封面"))
            .accessibilityIdentifier("set-video-cover")

            if let cover {
                Divider().frame(height: 11)
                Menu {
                    Button(VL("跳到封面画面")) { store.seekPreview(cover.time) }
                        .disabled(!store.canBrowseFrames)
                    Button(store.currentDraftIDs.contains(cover.id) ? VL("撤销待保存封面") : VL("恢复自动封面"),
                           role: .destructive) { remove(cover) }
                        .disabled(store.previewIndexWriteWarning != nil && !store.currentDraftIDs.contains(cover.id))
                } label: {
                    Tabler(name: "chevron-right", size: 9).rotationEffect(.degrees(90))
                        .frame(width: 20, height: 23)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(VL("封面选项"))
                .accessibilityLabel(VL("封面选项"))
            }
        }
        .foregroundStyle(palette.ink)
        .background(palette.fill, in: shape)
        .overlay { shape.strokeBorder(palette.border).allowsHitTesting(false) }
    }
}

private struct ExpandedClipPlayer: View {
    @ObservedObject var store: LibraryStore
    let close: () -> Void
    @State private var markToDelete: ManualMark?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(store.video?.name ?? VL("视频预览"))
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 10)
                SetCoverButton(store: store, title: VL("设为封面")) { markToDelete = $0 }
                Button(VL("关闭")) { close() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).frame(height: 48)
            Divider()
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if let player = store.player {
                        LibraryClipPlayer(player: player).accessibilityLabel(VL("放大视频播放器"))
                    } else if let frame = store.stillPreview {
                        StillClipPreview(frame: frame)
                    } else {
                        Text(VL("视频不可用")).foregroundStyle(.white.opacity(0.8))
                    }
                }
                .playbackWheelSeek(isEnabled: store.canUsePreviewWheel,
                                   onMove: store.movePreviewWithWheel, onEnd: store.finishPreviewWheel)
                .onDisappear(perform: store.finishPreviewWheel)
                if store.canBrowseFrames { clipControls(store) }
            }
            .clipShape(.rect(cornerRadius: 8))
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let video = store.previewVideo {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        clipTimelineDetails(store, video: video) { markToDelete = $0 }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
            }
        }
        .background(LibraryPalette.surface)
        .buttonStyle(LibraryButtonStyle())
        .frame(minWidth: 640, idealWidth: 960, minHeight: 500,
               idealHeight: max(500, min(820, (NSScreen.main?.visibleFrame.height ?? 900) - 60)))
        .confirmationDialog(markToDelete?.isCover == true ? VL("移除这次封面设置？") : VL("删除这个标记？"), isPresented: Binding(
            get: { markToDelete != nil }, set: { if !$0 { markToDelete = nil } })) {
            if let mark = markToDelete {
                Button(mark.isCover ? VL("移除封面设置") : VL("删除标记"), role: .destructive) {
                    store.deleteMark(mark); markToDelete = nil
                }
            }
        } message: { Text(VL("只删除标签，不会更改原视频。")) }
    }
}

private struct StillClipPreview: View {
    let frame: NSImage

    var body: some View {
        Image(nsImage: frame).resizable().scaledToFit()
            .accessibilityLabel(VL("视频静帧预览"))
            .overlay(alignment: .bottomLeading) {
                Text(VL("静帧预览"))
                    .font(.caption.weight(.medium)).foregroundStyle(.white)
                    .padding(5).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                    .padding(8).accessibilityHidden(true)
            }
    }
}

private struct QuickFrames: View {
    let video: Video
    let duration: Double?
    let canSeek: Bool
    var selectedTime: Double? = nil
    let nativeAsset: AVAsset?
    let select: (Double) -> Void
    @State private var frameCount = 12
    private let batchSize = 6

    private var batches: [Range<Int>] {
        stride(from: 0, to: frameCount, by: batchSize).map { $0..<min($0 + batchSize, frameCount) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(VL("快速浏览")).font(.subheadline.weight(.semibold))
                Spacer()
                Picker(VL("预览数量"), selection: $frameCount) {
                    Text("12").tag(12)
                    Text("24").tag(24)
                    Text("48").tag(48)
                }.labelsHidden().frame(width: 100)
            }
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    if let duration {
                        ForEach(batches, id: \.lowerBound) { batch in
                            QuickFrameBatch(video: video,
                                            times: batch.map { duration * ((Double($0) + 0.5) / Double(frameCount)) },
                                            selectedTime: selectedTime, nativeAsset: nativeAsset, select: select)
                        }
                        .disabled(!canSeek)
                    } else {
                        ForEach(0..<4) { _ in
                            ThumbnailImage(image: nil)
                                .frame(width: 110, height: 62)
                                .clipShape(.rect(cornerRadius: 5))
                                .accessibilityHidden(true)
                        }
                    }
                }.padding(2).background(PreviewStripWheel())
            }
            .accessibilityLabel(VL("可横向滚动的视频预览画面"))
        }
    }
}

private struct QuickFrameBatch: View {
    let video: Video
    let times: [Double]
    let selectedTime: Double?
    let nativeAsset: AVAsset?
    let select: (Double) -> Void
    @Environment(\.defersThumbnailReads) private var defersReads
    @State private var batchIdentity: String?
    @State private var thumbnails: [Double: NSImage] = [:]

    var body: some View {
        let identity = "\(video.id)-\(video.fileRevision)-\(times)-\(nativeAsset != nil)"
        HStack(spacing: 8) {
            ForEach(times, id: \.self) { at in
                Button { select(at) } label: {
                    ThumbnailImage(image: batchIdentity == identity ? thumbnails[at] : nil)
                        .frame(width: 110, height: 62)
                        .clipShape(.rect(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(selectedTime.map { abs($0 - at) < 0.05 } == true ? LibraryPalette.accent : .clear, lineWidth: 2)
                            .allowsHitTesting(false))
                        .overlay(alignment: .bottomTrailing) {
                            ClipTimeBadge(time: at)
                        }
                }
                .buttonStyle(.plain)
                .help(VL("跳转到 \(videoTime(at))"))
                .accessibilityLabel(VL("跳转到 \(videoTime(at))"))
            }
        }
        .task(id: "\(identity)-\(defersReads)", priority: .userInitiated) {
            if batchIdentity != identity {
                thumbnails = [:]
                batchIdentity = identity
            }
            await ThumbnailCache.loadStrip(video, at: times, nativeAsset: nativeAsset, allowDiskReads: !defersReads) { at, image in
                if !Task.isCancelled { thumbnails[at] = image }
            }
        }
    }
}

private struct ClipTimeBadge: View {
    let time: Double
    var body: some View {
        Text(videoTime(time))
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
            .padding(3).allowsHitTesting(false)
    }
}

private struct PreviewIndexNotice: View {
    @ObservedObject var store: LibraryStore

    var body: some View {
        if let warning = store.previewIndexWriteWarning {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(VL("素材库索引暂时无法写入。可继续播放和查看已有标记。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(VL("重试写入")) { store.retryPreviewIndex() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .fixedSize()
                    .disabled(store.checkingPreviewIndex)
            }
            .help(VLStatus(warning))
            .accessibilityIdentifier("preview-index-write-warning")
        }
    }
}

private struct VideoMoments: View {
    let video: Video
    let marks: [ManualMark]
    let draftIDs: Set<String>
    let latestDraft: ManualMark?
    let selectedTime: Double?
    let canSeek: Bool
    let canDeleteSavedMarks: Bool
    let select: (Double) -> Void
    let remove: (ManualMark) -> Void

    private struct Moment: Identifiable {
        let time: Double
        var isHit = false
        var isReview = false
        var marks: [ManualMark] = []
        var id: UInt64 { time.bitPattern }
    }

    private struct Entry {
        let time: Double
        let isHit: Bool
        let isReview: Bool
        let mark: ManualMark?
    }

    private var moments: [Moment] {
        let hitTimes = video.hitTimes.flatMap { $0.isEmpty ? nil : $0 } ?? video.hitTime.map { [$0] } ?? []
        let hits = hitTimes.map { Entry(time: $0, isHit: true,
                                       isReview: video.reviewTimes?.contains($0) == true, mark: nil) }
        let tagged = marks.map { Entry(time: $0.time, isHit: false, isReview: false, mark: $0) }
        let entries = (hits + tagged).filter { $0.time.isFinite && $0.time >= 0 }.sorted { $0.time < $1.time }
        var groups: [Moment] = []
        for entry in entries {
            if groups.isEmpty || entry.time - groups[groups.count - 1].time > 0.05 {
                groups.append(Moment(time: entry.time))
            }
            let index = groups.count - 1
            groups[index].isHit = groups[index].isHit || entry.isHit
            groups[index].isReview = groups[index].isReview || entry.isReview
            if let mark = entry.mark { groups[index].marks.append(mark) }
        }
        return groups
    }

    var body: some View {
        let groups = moments
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(video.hitTime == nil ? VL("已标记画面") : VL("命中与标记")).font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                Text(VL("\(groups.count.formatted()) 处"))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 8) {
                        ForEach(groups) { moment in
                            frame(moment)
                                .id(moment.id)
                        }
                    }
                    .padding(2)
                    .background(PreviewStripWheel())
                }
                .onAppear {
                    if let time = latestDraft?.time ?? selectedTime,
                       let group = groups.first(where: { abs($0.time - time) <= 0.05 }) {
                        reader.scrollTo(group.id, anchor: .center)
                    }
                }
                .onChange(of: draftIDs) { previous, current in
                    if let draft = latestDraft, current.contains(draft.id), !previous.contains(draft.id),
                       let group = groups.first(where: { $0.marks.contains(where: { $0.id == draft.id }) }) {
                        reader.scrollTo(group.id, anchor: .center)
                    }
                }
                .onChange(of: selectedTime) { _, time in
                    if let time, let group = groups.first(where: { abs($0.time - time) <= 0.05 }) {
                        withAnimation { reader.scrollTo(group.id, anchor: .center) }
                    }
                }
            }
            .accessibilityLabel(VL("可横向滚动的命中与标记画面"))
        }
    }

    private func frame(_ moment: Moment) -> some View {
        let isNewDraft = moment.marks.contains { $0.id == latestDraft?.id }
        let removable = canDeleteSavedMarks ? moment.marks : moment.marks.filter { draftIDs.contains($0.id) }
        let time = moment.time
        let selected = selectedTime.map { abs(time - $0) <= 0.05 } ?? false
        let shape = RoundedRectangle(cornerRadius: 5)
        return VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Button {
                    select(time)
                } label: {
                    MediaThumbnail(video: video, time: time, interactive: isNewDraft)
                        .frame(width: 110, height: 62)
                        .clipShape(shape)
                        .overlay {
                            shape.strokeBorder(selected ? LibraryPalette.accent : LibraryPalette.rule,
                                               lineWidth: selected ? 2 : 1)
                        }
                        .overlay(alignment: .topLeading) {
                            if moment.isHit {
                                Text(moment.isReview ? VL("待复核") : VL("命中"))
                                    .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 4).padding(.vertical, 2)
                                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                                    .padding(4)
                            }
                        }
                        .overlay(alignment: .bottomLeading) { watermark(moment.marks) }
                        .overlay(alignment: .bottomTrailing) {
                            ClipTimeBadge(time: time)
                        }
                }
                .buttonStyle(.plain).disabled(!canSeek)
                .help(VL("跳转到 \(videoTime(time))") +
                      (moment.marks.isEmpty ? "" : " · " + moment.marks.map(\.label).joined(separator: "、")))
                .accessibilityLabel(VL("跳转到画面 \(videoTime(time))") +
                                    (moment.marks.isEmpty ? "" : VL("，标签：") + moment.marks.map(\.label).joined(separator: "、")))
                .accessibilityAddTraits(selected ? .isSelected : [])

                if let mark = removable.first {
                    if removable.count == 1 {
                        Button { remove(mark) } label: { removeIcon }
                            .buttonStyle(.plain)
                            .help(VL("删除标记 \(mark.label)"))
                            .accessibilityLabel(VL("删除标记 \(mark.label)，\(videoTime(mark.time))"))
                    } else {
                        Menu {
                            ForEach(removable) { mark in
                                Button(VL("删除 · \(mark.label) · \(videoTime(mark.time))"), role: .destructive) {
                                    remove(mark)
                                }
                            }
                        } label: { removeIcon }
                        .menuIndicator(.hidden)
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help(VL("选择要删除的标记"))
                        .accessibilityLabel(VL("选择删除 \(videoTime(moment.time)) 的标记"))
                    }
                }
            }
        }
        .frame(width: 110, alignment: .top)
    }

    private var removeIcon: some View {
        Tabler(name: "x", size: 11)
            .foregroundStyle(.white)
            .frame(width: 21, height: 21)
            .background(.black.opacity(0.75), in: Circle())
            .contentShape(Circle())
            .padding(3)
    }

    @ViewBuilder
    private func watermark(_ marks: [ManualMark]) -> some View {
        if let first = marks.first {
            let colors = LibraryPalette.tag(first.label)
            HStack(spacing: 3) {
                Text(first.isCover ? VLStatus(first.label) : first.label)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: 54)
                if marks.count > 1 { Text("+\(marks.count - 1)").fixedSize() }
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(colors.ink)
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(colors.fill, in: Capsule())
            .padding(4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct LibraryClipPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

@MainActor
private func clipControls(_ store: LibraryStore) -> some View {
    VStack(spacing: 0) {
#if canImport(NextFramePlayerKit)
        if let session = store.sharedPlayback, session.isReady {
            ClipPlaybackControls(player: store.player, duration: store.duration, selectedTime: store.previewTime,
                                 seeking: store.seekingPreview || store.isWheelScrubbing || (store.sharedTransportBusy && !store.isScrubbing),
                                 perform: store.handleTimeline, toggleNativePlayback: store.toggleSharedPlayback,
                                 stepNativePlayback: store.stepSharedPlayback)
            SharedClipFilmstrip(store: store, session: session)
        } else {
            ClipPlaybackControls(player: store.player, duration: store.duration, selectedTime: store.previewTime,
                                 seeking: store.seekingPreview || store.isWheelScrubbing, perform: store.handleTimeline)
        }
#else
        ClipPlaybackControls(player: store.player, duration: store.duration, selectedTime: store.previewTime,
                             seeking: store.seekingPreview || store.isWheelScrubbing, perform: store.handleTimeline)
#endif
        if store.previewSeekFailed {
            Text(VL("无法定位到所选画面，请重试。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(LibraryPalette.canvas)
                .accessibilityIdentifier("clip-seek-warning")
        }
    }
}

#if canImport(NextFramePlayerKit)
private struct SharedClipFilmstrip: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var session: PlaybackSession

    var body: some View {
        let markers = store.sharedFilmstripMarkers
        let labels = Array(Set(markers.map(\.label))).sorted()
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                Text(VL("胶片预览")).font(.caption.weight(.semibold))
                Spacer(minLength: 2)
                Picker(VL("预览范围"), selection: $store.sharedFilmstripRange) {
                    Text(VL("全片")).tag(FilmstripRange.whole)
                    Text(VL("10 秒")).tag(FilmstripRange.tenSeconds)
                    Text(VL("30 秒")).tag(FilmstripRange.thirtySeconds)
                }
                .labelsHidden().controlSize(.small).fixedSize()
                .accessibilityIdentifier("shared-filmstrip-range")
                if !labels.isEmpty {
                    Menu {
                        Button(VL("显示全部标签")) { store.hiddenFilmstripLabels.removeAll() }
                        Divider()
                        ForEach(labels, id: \.self) { label in
                            Toggle(label, isOn: Binding(get: { !store.hiddenFilmstripLabels.contains(label) }, set: { visible in
                                if visible { store.hiddenFilmstripLabels.remove(label) }
                                else { store.hiddenFilmstripLabels.insert(label) }
                            }))
                        }
                    } label: { Tabler(name: "tag", size: 13) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(VL("显示标签")).accessibilityLabel(VL("显示标签"))
                    .accessibilityIdentifier("shared-filmstrip-labels")
                }
            }
            EmbeddedFilmstrip(session: session,
                              markers: markers.filter { !store.hiddenFilmstripLabels.contains($0.label) },
                              range: store.sharedFilmstripRange, timelineLabel: VL("胶片预览"),
                              timelineHelp: VL("单击缩略图跳到实际画面，拖动或滚动可浏览"),
                              nearbyLabel: VL("附近标记"), isEnabled: !store.isSwitchingLibrary && store.canBrowseFrames,
                              onActivate: store.activateSharedFilmstrip,
                              onSelectMarker: { store.seekPreview($0, allowApproximate: false) })
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(LibraryPalette.canvas)
    }
}
#endif

@MainActor
@ViewBuilder
private func clipTimelineDetails(_ store: LibraryStore, video: Video, remove: @escaping (ManualMark) -> Void) -> some View {
    PreviewIndexNotice(store: store)
    let duration = store.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    if store.loadingPreview || (store.canBrowseFrames && duration != nil) {
        QuickFrames(video: store.quickBrowseFile ?? video, duration: duration, canSeek: store.canBrowseFrames,
                    selectedTime: store.previewTime,
                    nativeAsset: store.player?.currentItem?.asset) { store.seekPreview($0) }
    }
    let marks = store.ordinaryMarks
    if !store.checkingPreviewIndex, store.previewError == nil, video.hitTime != nil || !marks.isEmpty {
        VideoMoments(video: video, marks: marks, draftIDs: store.currentDraftIDs, latestDraft: store.latestOrdinaryDraft,
                     selectedTime: store.previewTime, canSeek: store.canBrowseFrames,
                     canDeleteSavedMarks: store.previewIndexWriteWarning == nil,
                     select: { store.seekPreview($0) }, remove: remove)
    }
}
