import SwiftUI
import AppKit

@main
struct VideoLibraryApp: App {
    @StateObject private var store = LibraryStore()
    @StateObject private var updates = LibraryUpdates()
    @State private var localization = LibraryLocalization.shared
    @NSApplicationDelegateAdaptor(MarkDraftQuitDelegate.self) private var draftQuitDelegate

    var body: some Scene {
        Window(LibraryAppMetadata.name, id: "library") {
            LibraryView(store: store)
                .environment(\.locale, localization.language.locale)
                .buttonStyle(LibraryButtonStyle())
                .frame(minWidth: 830, minHeight: 550)
                .task {
                    draftQuitDelegate.store = store
                    store.start()
                    LibraryNativeMenu.schedule()
                    updates.check()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                    localization.refreshSystemLanguage()
                    LibraryNativeMenu.schedule()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    localization.refreshSystemLanguage()
                    LibraryNativeMenu.schedule()
                }
                .background {
                    Color.clear.alert(VL("检查更新"), isPresented: Binding(
                        get: { updates.notice != nil }, set: { if !$0 { updates.notice = nil } }
                    ), presenting: updates.notice) { result in
                        if case .available(_, let page) = result {
                            Button(VL("查看新版本")) { NSWorkspace.shared.open(page) }
                        }
                        Button(VL("好"), role: .cancel) {}
                    } message: { result in
                        Text(result.message)
                    }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
                    store.volumesChanged()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
                    store.volumesChanged(discover: false)
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in
                    store.volumesChanged()
                }
        }
        .defaultSize(width: 1280, height: 760)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            LibrarySupportCommands(store: store, updates: updates, localizer: localization)
        }

        Window(LibraryAppMetadata.aboutTitle, id: LibrarySupportWindow.about) {
            LibraryAboutView(language: localization.language)
                .environment(\.locale, localization.language.locale)
                .fixedSize()
        }
        .windowResizability(.contentSize)

        Window(LibraryAppMetadata.helpTitle, id: LibrarySupportWindow.help) {
            LibraryHelpView()
                .environment(\.locale, localization.language.locale)
                .frame(minWidth: 430, minHeight: 360)
        }
        .defaultSize(width: 540, height: 590)

        Window(VL("模型与推理库"), id: LibrarySupportWindow.dependencies) {
            LibraryDependencyView(store: store)
                .environment(\.locale, localization.language.locale)
        }

        Settings {
            LibraryStorageSettingsView(store: store)
                .environment(\.locale, localization.language.locale)
        }
    }
}

@MainActor
private final class MarkDraftQuitDelegate: NSObject, NSApplicationDelegate {
    weak var store: LibraryStore?

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let store, store.draftCount > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = VL("有 \(store.draftCount) 条标记尚未保存")
        alert.informativeText = VL("提交后标记会保存在所属素材库。")
        alert.addButton(withTitle: VL("提交并退出"))
        alert.addButton(withTitle: VL("取消"))
        if !store.isSubmittingMarks { alert.addButton(withTitle: VL("放弃未提交并退出")).hasDestructiveAction = true }
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { app.reply(toApplicationShouldTerminate: await store.submitAllMarksForQuit()) }
            return .terminateLater
        case .alertThirdButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}

private struct LibraryView: View {
    private enum WorkspacePage { case library, tags, components }
    @ObservedObject var store: LibraryStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("libraryGrid") private var gridView = false
    @State private var sidebarVisible = true
    @State private var showTagLibrary = false
    @State private var workspacePage: WorkspacePage = .library
    @State private var sourceToRemove: SourceFolder?
    @State private var videoToTrash: Video?
    @State private var dropTarget: Int?
    @FocusState private var searchFocused: Bool
    private let inset: CGFloat = 16
    private let controlHeight: CGFloat = 32
    private var markingPreviewActive: Bool {
        showsMediaPreview && store.previewVisible && scenePhase == .active && !store.isSwitchingLibrary
    }
    private var showsMediaPreview: Bool { workspacePage == .library }

    var body: some View {
        VStack(spacing: 0) {
        GeometryReader { window in
            let previewMinimum = min(320, max(230, window.size.width * 0.25))
            let previewIdeal = min(560, max(320, window.size.width * 0.39))
            HSplitView {
                if sidebarVisible {
                    sidebar
                        .frame(minWidth: 160, idealWidth: 205, maxWidth: 270, maxHeight: .infinity)
                }
                if workspacePage == .tags {
                    TagLibraryView(store: store, onDone: { workspacePage = .library })
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                } else if workspacePage == .components {
                    VStack(spacing: 0) {
                        if !sidebarVisible {
                            HStack {
                                Button(VL("返回素材")) { workspacePage = .library }
                                Spacer()
                            }.padding(.horizontal, 16).padding(.top, 8)
                        }
                        LibraryDependencyView(store: store) {
                            workspacePage = .library
                            store.searchMode = .visual
                            searchFocused = true
                        }
                    }
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    resultsPane
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                }
                if showsMediaPreview && store.previewVisible {
                    LibraryPreviewPane(store: store, showTagLibrary: $showTagLibrary)
                        .allowsHitTesting(!store.isSwitchingLibrary)
                        .accessibilityHidden(store.isSwitchingLibrary)
                        .frame(minWidth: previewMinimum, idealWidth: previewIdeal,
                               maxWidth: max(previewIdeal, min(650, window.size.width * 0.43)), maxHeight: .infinity)
                        .layoutPriority(1)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .layoutPriority(0)
        statusBar.fixedSize(horizontal: false, vertical: true)
        }
        .tint(LibraryPalette.accent)
        .focusedSceneValue(\.libraryWorkspace, LibraryWorkspaceCommands(
            focusSearch: { workspacePage = .library; searchFocused = true },
            toggleSidebar: { sidebarVisible.toggle() },
            togglePreview: { workspacePage = .library; store.previewVisible.toggle() },
            openTags: { workspacePage = .tags }
        ))
        .environment(\.defersThumbnailReads,
                      store.isSwitchingLibrary || store.loadingPreview || store.seekingPreview || store.isScrubbing || store.sharedPreviewInProgress)
        .onChange(of: markingPreviewActive, initial: true) { _, active in
            store.setMarkingPreviewActive(active)
        }
        .onDisappear { store.setMarkingPreviewActive(false) }
        .toolbar {
            if #available(macOS 26, *) {
                titleItem.sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                actionsItem.sharedBackgroundVisibility(.hidden)
            } else {
                titleItem
                actionsItem
            }
        }
        .onChange(of: showTagLibrary) { _, showing in
            if showing { workspacePage = .tags; showTagLibrary = false }
        }
        .alert(VL("操作未完成"), isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button(VL("好")) { store.errorMessage = nil }
        } message: {
            Text(VLStatus(store.errorMessage ?? ""))
        }
    }

    private var titleItem: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 7) {
                if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                   let image = NSImage(contentsOf: icon) {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(width: 23, height: 23)
                        .accessibilityHidden(true)
                }
                Text(LibraryAppMetadata.name).font(.headline)
            }
            .fixedSize()
        }
    }

    private var actionsItem: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            HStack(spacing: 8) {
                Button { workspacePage = .tags } label: { toolbarIcon("tag") }
                    .help(VL("查看和管理自定义标签"))
                    .accessibilityLabel(VL("标签库"))
                Button { workspacePage = .components } label: { toolbarIcon("stack-2") }
                    .help(VL("模型与推理库"))
                    .accessibilityLabel(VL("模型与推理库"))
                Button { store.previewVisible.toggle() } label: {
                    toolbarIcon(store.previewVisible ? "layout-sidebar-right-collapse" : "layout-sidebar-right-expand")
                }
                    .help(store.previewVisible ? VL("隐藏视频预览") : VL("显示视频预览"))
                    .accessibilityLabel(store.previewVisible ? VL("隐藏预览") : VL("显示预览"))
                    .accessibilityIdentifier("toggle-preview")
                if store.supportsStorageSettings {
                    SettingsLink { toolbarIcon("adjustments-horizontal") }
                        .help(VL("索引设置（⌘,）"))
                        .accessibilityLabel(VL("索引设置"))
                }
                Button { store.chooseFolder(forIndex: true) } label: { toolbarIcon("folder-plus") }
                    .disabled(store.busy || !store.isReady)
                    .help(VL("添加视频文件夹（⌘O）"))
                    .accessibilityLabel(VL("添加文件夹"))
                    .foregroundStyle(LibraryPalette.accent)
            }
            .buttonStyle(WorkbenchToolbarButtonStyle())
            .fixedSize()
        }
    }

    private func toolbarIcon(_ name: String) -> some View { Tabler(name: name, size: 17) }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text(VL("素材库"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button {
                    store.chooseFolder(forIndex: true)
                } label: {
                    Tabler(name: "folder-plus", size: 16)
                        .frame(width: controlHeight, height: controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(LibraryPalette.accent)
                .disabled(store.busy || !store.isReady)
                .help(VL("添加文件夹"))
                .accessibilityLabel(VL("添加文件夹"))
            }
            .padding(.horizontal, inset)
            .frame(minHeight: controlHeight)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(store.results.sources) { source in
                        sourceRow(source)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, inset)
            }
            .frame(maxHeight: .infinity)
            .accessibilityIdentifier("catalog-folders")

            VStack(alignment: .leading, spacing: 8) {
                Divider().padding(.horizontal, inset)
                sidebarPage(VL("标签管理"), icon: "tag", page: .tags)
                sidebarPage(VL("模型与推理库"), icon: "stack-2", page: .components)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, inset)
        }
        .padding(.top, inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(LibraryPalette.canvas)
        .accessibilityIdentifier("catalog-sidebar")
        .alert(VL("从素材库移除？"), isPresented: Binding(
            get: { sourceToRemove != nil },
            set: { if !$0 { sourceToRemove = nil } }
        ), presenting: sourceToRemove) { source in
            Button(VL("移除"), role: .destructive) { store.removeSource(source) }
            Button(VL("取消"), role: .cancel) { }
        } message: { source in
            Text(VL("将从素材库移除「\(source.name)」。标签和标记会备份到文件夹中的 VideoLocator.sqlite3，再次添加时可恢复；原视频不会被删除。"))
        }
    }

    private func sidebarPage(_ title: String, icon: String, page: WorkspacePage) -> some View {
        Button { workspacePage = page } label: {
            HStack(spacing: 9) {
                Tabler(name: icon, size: 15)
                Text(title).font(.callout.weight(workspacePage == page ? .semibold : .regular))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(workspacePage == page ? LibraryPalette.accentFill : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(workspacePage == page ? LibraryPalette.accent : Color.primary)
        .hoverRowBackground(enabled: workspacePage != page)
        .padding(.horizontal, 10)
        .accessibilityAddTraits(workspacePage == page ? .isSelected : [])
    }

    private var libraryCount: Int {
        store.results.sources.reduce(0) { $0 + $1.count }
    }

    private var scopedIndexedCount: Int {
        if let folder = store.selectedFolder {
            return store.results.sources.first { $0.id == folder }?.indexedCount ?? 0
        }
        return store.results.indexedAssets ?? 0
    }

    private var scopedVideoCount: Int {
        if let folder = store.selectedFolder {
            return store.results.sources.first { $0.id == folder }?.count ?? 0
        }
        return libraryCount
    }

    private func sourceRow(_ source: SourceFolder?) -> some View {
        let id = source?.id
        let title = source?.name ?? VL("全部视频")
        let count = source?.count ?? libraryCount
        let indexed = source?.indexedCount ?? store.results.sources.reduce(0) { $0 + $1.indexedCount }
        let upgrades = source?.pictureUpgradeCount ?? (source == nil
            ? store.results.sources.reduce(0) { $0 + ($1.pictureUpgradeCount ?? 0) } : 0)
        let scanPaused = source.map { store.pausedScanFolders.contains($0.root) } ?? false
        let canIndex = (indexed < count || upgrades > 0) && store.isReady && !store.busy && store.visualEnabled
        let active = store.pictureIndexScope == (id.map { .folder($0) } ?? .library)
        let selected = showsMediaPreview && store.selectedFolder == id
        let action = upgrades > 0 && indexed == count ? VL("更新画面索引")
            : source.map { VL("为「\($0.name)」建立画面索引") } ?? VL("为全部视频建立画面索引")
        let shape = RoundedRectangle(cornerRadius: 8)
        let dropping = id != nil && dropTarget == id && !store.busy
        return HStack(spacing: 2) {
            folderButton(title, count: count, indexed: indexed, id: id, selected: selected)
            if scanPaused, let source {
                Button { store.scan(URL(fileURLWithPath: source.root, isDirectory: true)) } label: {
                    Tabler(name: "scan", size: 14)
                        .frame(width: 26, height: controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(LibraryPalette.accent)
                .disabled(store.busy)
                .help(VL("继续扫描 \(source.name)"))
                .accessibilityLabel(VL("继续扫描 \(source.name)"))
            }
            if store.visualEnabled && (selected || active) {
                if active {
                    ProgressView().controlSize(.small)
                        .frame(width: 26, height: controlHeight)
                        .accessibilityLabel(VL("正在建立画面索引"))
                } else if count > 0 && indexed == count && upgrades == 0 {
                    Tabler(name: "circle-check", size: 15)
                        .foregroundStyle(LibraryPalette.accent)
                        .frame(width: 26, height: controlHeight)
                        .help(VL("所有视频均已建立画面索引"))
                } else if count > 0 {
                    Button { store.indexPictures(in: source) } label: {
                        Tabler(name: "photo-spark", size: 16)
                            .frame(width: 26, height: controlHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(LibraryPalette.accent)
                    .disabled(!canIndex)
                    .help(action)
                    .accessibilityLabel(action)
                }
            }
            if selected, let source {
                Button { sourceToRemove = source } label: {
                    Tabler(name: "folder-minus", size: 14)
                        .frame(width: 26, height: controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(VL("从素材库移除 \(source.name)"))
                .help(VL("从素材库移除…"))
                .disabled(store.busy)
            }
        }
        .padding(.trailing, selected || active ? 3 : 0)
        .background(selected || dropping ? LibraryPalette.accentFill : .clear, in: shape)
        .overlay(shape.strokeBorder(dropping ? LibraryPalette.accent : .clear).allowsHitTesting(false))
        .contentShape(Rectangle())
        .dropDestination(for: CatalogVideoDrag.self) { items, _ in
            guard let source else { return false }
            return store.moveDroppedVideo(items, to: source)
        } isTargeted: { active in
            if active && !store.busy { dropTarget = id }
            if !active && dropTarget == id { dropTarget = nil }
        }
        .help(source?.root ?? title)
        .contextMenu {
            Button { store.indexPictures(in: source) } label: {
                LibraryActionLabel(title: action, icon: "photo-spark")
            }
            .disabled(!canIndex)
            if let source {
                Button {
                    store.scan(URL(fileURLWithPath: source.root, isDirectory: true))
                } label: {
                    LibraryActionLabel(title: scanPaused ? VL("继续扫描") : VL("快速重新扫描"), icon: "scan")
                }
                .disabled(store.busy || !store.isReady)
                Button(role: .destructive) { sourceToRemove = source } label: {
                    LibraryActionLabel(title: VL("从素材库移除…"), icon: "folder-minus")
                }
                .disabled(store.busy)
            }
        }
    }

    private func folderButton(_ title: String, count: Int, indexed: Int, id: Int?, selected: Bool) -> some View {
        Button {
            workspacePage = .library
            store.selectFolder(id)
        } label: {
            // A narrow sidebar, or a row that also carries its action buttons,
            // can leave no room for both the name and the count pill. Drop the
            // pill there so the library name stays readable; the count remains
            // in the results header and the accessibility value.
            ViewThatFits(in: .horizontal) {
                folderLabel(title, count: count, id: id, selected: selected)
                folderLabel(title, count: nil, id: id, selected: selected)
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 34)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .hoverRowBackground(enabled: !selected)
        .accessibilityLabel(title)
        .accessibilityValue(VL("\(count.formatted()) 个视频，\(indexed.formatted()) 个画面已索引"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func folderLabel(_ title: String, count: Int?, id: Int?, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Tabler(name: id == nil ? "movie" : "folder")
                .foregroundStyle(selected ? LibraryPalette.accent : .secondary)
            Text(title)
                .font(.callout.weight(selected ? .semibold : .regular))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 2)
            if let count {
                Text(count, format: .number)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(LibraryPalette.surface, in: Capsule())
                    .fixedSize()
                    .accessibilityHidden(true)
            }
        }
    }

    private var resultsPane: some View {
        VStack(spacing: 0) {
            header
            LibraryRule()
            if store.searchMode == .visual && !store.hasVisualQuery && needsFirstVisualIndex {
                HStack(spacing: 12) {
                    Text(VL("先为当前素材范围建立画面索引，再搜索视频中的画面。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    buildVisualIndexButton
                }
                .padding(.horizontal, inset)
                .padding(.vertical, 8)
                LibraryRule()
            }
            resultsScroll
            if !store.results.videos.isEmpty && store.results.lastPage > 0 {
                pagination
                    .allowsHitTesting(!store.isSwitchingLibrary)
                    .accessibilityHidden(store.isSwitchingLibrary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LibraryPalette.surface)
        .alert(VL("将影片移到废纸篓？"), isPresented: Binding(
            get: { videoToTrash != nil },
            set: { if !$0 { videoToTrash = nil } }
        ), presenting: videoToTrash) { video in
            Button(VL("移到废纸篓"), role: .destructive) { store.trashVideo(video) }
            Button(VL("取消"), role: .cancel) { }
        } message: { video in
            Text(VL("\(video.source)／\(video.relativePath)\n\n你可以从废纸篓将这部影片放回原处。"))
        }
    }

    private var resultsScroll: some View {
        let hasRows = !store.results.videos.isEmpty
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1).id("library-start").accessibilityHidden(true)
                    if showsSearchTags {
                        searchTagStrip
                        LibraryRule()
                    }
                    Color.clear.frame(height: 1).id("results-start").accessibilityHidden(true)
                    if !hasRows && showsSearchTags {
                        resultsPlaceholder
                    } else if hasRows {
                        Group {
                            if gridView {
                                LibraryGallery(store: store, confirmTrash: { videoToTrash = $0 })
                            } else {
                                resultsTable
                            }
                        }
                    }
                }
            }
            .onChange(of: store.results.page) { _, _ in proxy.scrollTo("results-start", anchor: .top) }
            .onChange(of: store.results.displayedFolder) { _, _ in proxy.scrollTo("library-start", anchor: .top) }
            .allowsHitTesting(!store.isSwitchingLibrary)
            .accessibilityHidden(store.isSwitchingLibrary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .layoutPriority(-1)
        .background(gridView || !hasRows ? LibraryPalette.canvas : LibraryPalette.surface)
        .overlay {
            if !hasRows && !showsSearchTags { resultsPlaceholder }
        }
    }

    @ViewBuilder
    private var resultsPlaceholder: some View {
        if store.isLoadingResults {
            ProgressView(VL("正在查找…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 16)
                .background(LibraryPalette.canvas)
        } else {
            emptyResults
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                sidebarToggle
                if store.searchMode == .action { actionControls } else { searchField }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(store.results.sources.first(where: { $0.id == store.results.displayedFolder }).map { "\($0.name) · \(resultsSummary)" } ?? resultsSummary)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if !store.results.videos.isEmpty && (store.isSwitchingLibrary || (store.isLoadingResults && !store.scanning)) {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 13, height: 13)
                        .accessibilityLabel(VL("正在更新结果"))
                        .allowsHitTesting(false)
                }
                if store.searchMode == .action || store.hasVisualQuery || !store.supportsStorageSettings {
                    Text(store.searchMode == .action ? VL("候选优先 · 待复核靠后")
                         : store.hasVisualQuery ? VL("按相关度排序") : VL("按修改时间排序"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    fileSortMenu
                }
            }
            filters
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 8)
        .background(LibraryPalette.surface)
    }

    private var fileSortMenu: some View {
        let sort = store.fileSort
        let order = sort.descending ? VL("降序") : VL("升序")
        return Menu {
            Picker(VL("排序依据"), selection: Binding(get: { store.fileSort.field }, set: { field in
                if field != store.fileSort.field { store.setFileSort(LibraryFileSort(field: field)) }
            })) {
                ForEach(LibraryFileSort.Field.allCases, id: \.self) { field in
                    Text(VL(field.title)).tag(field)
                }
            }
            Divider()
            Picker(VL("排序方向"), selection: Binding(get: { store.fileSort.descending }, set: { descending in
                store.setFileSort(LibraryFileSort(field: store.fileSort.field, descending: descending))
            })) {
                Text(VL("升序")).tag(false)
                Text(VL("降序")).tag(true)
            }
        } label: {
            HStack(spacing: 4) {
                Text(VL(sort.field.title))
                Image(systemName: sort.descending ? "arrow.down" : "arrow.up")
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(store.busy && !store.scanning)
        .help(VL("排序"))
        .accessibilityLabel(VL("排序"))
        .accessibilityValue("\(VL(sort.field.title)), \(order)")
        .accessibilityIdentifier("library-sort")
    }

    private var showsSearchTags: Bool { !store.searchTags.isEmpty && store.searchMode != .action }

    private var searchTagStrip: some View {
        SearchTagFlow {
            Text(VL("标签")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.trailing, 2)
            ForEach(store.searchTags, id: \.self) { tag in
                let selected = store.selectedSearchTag == tag && store.searchMode == .marks
                Button { store.selectSearchTag(tag) } label: {
                    Text(tag).font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background(selected ? LibraryPalette.primaryAction : LibraryPalette.surface, in: .rect(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(selected ? LibraryPalette.primaryAction : LibraryPalette.rule).allowsHitTesting(false))
                }
                .buttonStyle(.plain)
                .hoverRing(RoundedRectangle(cornerRadius: 8), enabled: !selected)
                .help(VL("搜索标签 \(tag)"))
                .accessibilityLabel(VL("搜索标签 \(tag)"))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LibraryPalette.surface)
    }

    private var resultsSummary: String {
        let videos = store.results.total.formatted()
        if let hits = store.results.matchedFrames {
            return VL("\(videos) 个视频 · \(hits.formatted()) 处\(store.searchMode == .action ? VL("候选") : VL("命中"))")
        }
        return VL("\(videos) 个视频")
    }

    private var actionControls: some View {
        HStack(spacing: 8) {
            Picker(VL("动作类别"), selection: $store.actionKind) {
                ForEach(ActionKind.allCases, id: \.self) { kind in Text(VLStatus(kind.title)).tag(kind) }
            }
            .labelsHidden()
            .accessibilityLabel(VL("动作类别"))
            .disabled(store.busy)
            Button(VL("分析并筛选")) { store.indexActions() }
                .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                .disabled(store.busy || !store.isReady)
                .help(VL("按当前素材范围在本机分析；结果是候选片段"))
            Toggle(VL("包含待复核"), isOn: $store.includeUncertainActions)
                .toggleStyle(.checkbox)
                .disabled(store.busy)
            Spacer(minLength: 0)
        }
    }

    private var sidebarToggle: some View {
        let title = sidebarVisible ? VL("隐藏素材库侧栏") : VL("显示素材库侧栏")
        return Button {
            sidebarVisible.toggle()
        } label: {
            Tabler(name: sidebarVisible ? "layout-sidebar-left-collapse" : "layout-sidebar-left-expand", size: 17)
                .foregroundStyle(sidebarVisible ? LibraryPalette.accent : .secondary)
                .frame(width: controlHeight, height: controlHeight)
                .background(sidebarVisible ? LibraryPalette.accentFill : LibraryPalette.canvas,
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("toggle-sidebar")
    }

    private var searchField: some View {
        let visual = store.searchMode == .visual
        let marked = store.searchMode == .marks
        let border = RoundedRectangle(cornerRadius: 8)
        return HStack(spacing: 8) {
            Tabler(name: "search", size: 16)
                .foregroundStyle(.secondary)
            TextField(marked ? VL("搜索自定义标签") : visual ? VL("描述画面，例如「海边日落」") : VL("搜索文件名或文件夹路径"),
                      text: $store.query)
                .textFieldStyle(.plain)
                .font(.body)
                .focused($searchFocused)
                .accessibilityLabel(marked ? VL("搜索自定义标签") : visual ? VL("搜索画面") : VL("搜索文件名或文件夹路径"))
                .accessibilityIdentifier("catalog-search")
            if !store.query.isEmpty {
                Button {
                    store.query = ""
                    searchFocused = true
                } label: {
                    Tabler(name: "x", size: 12)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(LibraryPalette.canvas, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(VL("清除搜索"))
                .accessibilityLabel(VL("清除搜索"))
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .frame(minHeight: controlHeight)
        .background {
            border.fill(LibraryPalette.surface)
                .onTapGesture { searchFocused = true }
        }
        .overlay {
            border.strokeBorder(searchFocused ? LibraryPalette.accent : LibraryPalette.rule,
                                lineWidth: searchFocused ? 2 : 1)
                .allowsHitTesting(false)
        }
    }

    private var filters: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                searchMode
                if store.searchMode != .action && store.searchMode != .marks { dateFilter; indexFilter }
                Spacer(minLength: 2)
                favoriteFilter
                viewMode
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    searchMode
                    Spacer(minLength: 2)
                    viewMode
                }
                HStack(spacing: 8) {
                    favoriteFilter
                    if store.searchMode != .action && store.searchMode != .marks { dateFilter; indexFilter }
                }
            }
        }
        .controlSize(.regular)
    }

    @ViewBuilder
    private var favoriteFilter: some View {
        if store.supportsStorageSettings {
            Toggle(VL("查看精品"), isOn: $store.favoritesOnly)
                .toggleStyle(.checkbox)
                .font(.callout)
                .fixedSize()
                .help(VL("只显示当前素材库中设为精品的影片"))
                .accessibilityIdentifier("favorites-only")
        }
    }

    private var searchMode: some View {
        HStack(spacing: 2) {
            ForEach(SearchMode.allCases, id: \.self) { mode in
                let needsSetup = mode == .visual && !store.visualEnabled
                Button {
                    if needsSetup { workspacePage = .components }
                    else { store.searchMode = mode }
                } label: {
                    Text(VLStatus(mode.rawValue))
                        .font(.callout.weight(store.searchMode == mode ? .semibold : .regular))
                        .foregroundStyle(store.searchMode == mode ? LibraryPalette.accent : Color.secondary)
                        .frame(minWidth: 52, minHeight: 25)
                        .background(store.searchMode == mode ? LibraryPalette.accentFill : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverRowBackground(cornerRadius: 5, enabled: store.searchMode != mode)
                .help(needsSetup ? VL("设置画面检索") :
                      mode == .visual ? VL("按画面描述搜索") : mode == .marks ? VL("搜索手动标签") : mode == .action ? VL("按动作类别筛选") : VL("按文件名或路径搜索"))
                .accessibilityLabel(needsSetup ? VL("设置画面检索") : mode == .visual ? VL("搜索画面") :
                                    mode == .marks ? VL("搜索手动标签") : mode == .action ? VL("搜索动作") : VL("搜索文件名"))
                .accessibilityAddTraits(store.searchMode == mode ? .isSelected : [])
            }
        }
        .padding(3)
        .background(LibraryPalette.canvas, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(LibraryPalette.rule))
        .fixedSize()
        .accessibilityIdentifier("search-mode")
    }

    private var dateFilter: some View {
        let titles = [0: VL("全部日期"), 7: VL("近 7 天"), 30: VL("近 30 天")]
        return Menu {
            Picker(VL("修改日期"), selection: $store.days) {
                ForEach([0, 7, 30], id: \.self) { day in
                    Text(titles[day, default: VL("全部日期")]).tag(day)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label {
                Text(titles[store.days, default: VL("全部日期")])
            } icon: {
                Tabler(name: "calendar", size: 14)
            }
        }
        .menuStyle(.borderedButton)
        .fixedSize()
        .accessibilityLabel(VL("修改日期"))
        .accessibilityValue(titles[store.days, default: VL("全部日期")])
    }

    private var indexFilter: some View {
        Toggle(VL("已索引"), isOn: $store.indexedOnly)
            .toggleStyle(.button)
            .fixedSize()
            .disabled(store.hasVisualQuery)
            .help(store.hasVisualQuery ? VL("画面检索仅使用已索引素材") : VL("仅查看已建立画面索引的视频"))
    }

    private var viewMode: some View {
        HStack(spacing: 2) {
            viewModeButton(VL("列表"), icon: "list", grid: false)
            viewModeButton(VL("网格"), icon: "layout-grid", grid: true)
        }
        .padding(3)
        .background(LibraryPalette.canvas, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(LibraryPalette.rule))
        .accessibilityIdentifier("library-view-mode")
    }

    private func viewModeButton(_ title: String, icon: String, grid: Bool) -> some View {
        let selected = gridView == grid
        return Button { gridView = grid } label: {
            Tabler(name: icon, size: 16)
                .foregroundStyle(selected ? LibraryPalette.accent : Color.secondary)
                .frame(width: 31, height: 25)
                .background(selected ? LibraryPalette.accentFill : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverRowBackground(cornerRadius: 5, enabled: !selected)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var emptyResults: some View {
        let noLibrary = store.results.sources.isEmpty
        return VStack(spacing: 10) {
            if noLibrary, let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
               let image = NSImage(contentsOf: icon) {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: 58, height: 58)
                    .accessibilityHidden(true)
            } else {
                Tabler(name: store.hasVisualQuery ? "photo" : "search", size: 26)
                    .foregroundStyle(LibraryPalette.accent)
                    .frame(width: 56, height: 56)
                    .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 13))
            }
            Text(noLibrary ? VL("添加视频文件夹") : store.favoritesOnly ? VL("没有匹配的精品影片") :
                 store.query.isEmpty ? VL("没有视频") : VL("没有匹配结果"))
                .font(.title3.weight(.semibold))
            Text(emptyMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if !store.isReady && !store.busy {
                Button(VL("重新打开索引")) { store.start() }
                    .buttonStyle(LibraryButtonStyle())
            } else if noLibrary {
                Button(VL("添加文件夹")) { store.chooseFolder(forIndex: true) }
                    .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                    .tint(LibraryPalette.primaryAction)
                    .disabled(store.busy)
            } else if store.searchMode == .action {
                Button(VL("分析并筛选")) { store.indexActions() }
                    .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                    .disabled(store.busy)
                Button(VL("模型与推理库")) { openWindow(id: LibrarySupportWindow.dependencies) }
            } else if store.hasVisualQuery && needsFirstVisualIndex {
                buildVisualIndexButton
            } else if store.searchMode != .marks && (store.days != 0 || store.indexedOnly) {
                Button(VL("清除筛选条件")) {
                    store.days = 0
                    store.indexedOnly = false
                }
                .buttonStyle(LibraryButtonStyle())
            }
        }
        .frame(maxWidth: 320)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LibraryPalette.canvas)
    }

    private var needsFirstVisualIndex: Bool {
        store.isReady && !store.isSwitchingLibrary && scopedIndexedCount == 0 && scopedVideoCount > 0
    }

    private var buildVisualIndexButton: some View {
        Button(VL("建立画面索引")) {
            let source = store.results.sources.first { $0.id == store.selectedFolder }
            store.indexPictures(in: source)
        }
        .buttonStyle(LibraryButtonStyle(emphasis: .primary))
        .tint(LibraryPalette.primaryAction)
        .disabled(store.busy)
    }

    private var emptyMessage: String {
        if !store.isReady { return store.busy ? VL("正在打开本机索引。") : VL("重新打开索引后即可查看素材。") }
        if store.results.sources.isEmpty {
            return VL("扫描本机文件夹后即可搜索文件名和常见场景。中文图文检索组件可在「模型与推理库」按需安装。")
        }
        if store.favoritesOnly { return VL("在影片上点右键，可以将它设为精品。") }
        if store.searchMode == .action { return VL("选择动作类别，分析当前素材范围。候选和待复核片段可点击跳转。") }
        if store.searchMode == .marks { return VL("选择视频，在右侧预览中为当前画面添加自定义标签。") }
        if store.query.isEmpty { return VL("试试切换素材文件夹或调整筛选条件。") }
        if !store.hasVisualQuery { return VL("试试文件名、扩展名或文件夹名称。") }
        if scopedIndexedCount == 0 && scopedVideoCount > 0 { return VL("先为当前素材范围建立画面索引，再搜索视频中的画面。") }
        return VL("试试更短的物体或场景描述，例如「雪山」或「海边日落」。")
    }

    private var resultsTable: some View {
        LazyVStack(spacing: 3) {
            ForEach(store.results.videos) { video in
                WorkbenchRow(store: store, video: video,
                             selected: store.selectedVideo == video.id,
                             confirmTrash: { videoToTrash = $0 })
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(LibraryPalette.surface)
        .accessibilityIdentifier("catalog-table")
    }

    private var pagination: some View {
        let page = store.results.page
        let last = store.results.lastPage
        let pages = Set([0, page - 1, page, page + 1, last]).filter { (0...last).contains($0) }.sorted()
        return VStack(spacing: 0) {
            LibraryRule()
            HStack(spacing: 5) {
                pageButton(VL("上一页"), icon: "chevron-left", page: page - 1, disabled: page == 0)
                ForEach(Array(pages.enumerated()), id: \.element) { position, number in
                    if position > 0 && number - pages[position - 1] > 1 {
                        Text("…").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    Button {
                        if number != page { store.load(page: number) }
                    } label: {
                        Text((number + 1).formatted())
                            .font(.caption.monospacedDigit().weight(number == page ? .semibold : .regular))
                            .foregroundStyle(number == page ? LibraryPalette.accent : Color.primary)
                            .padding(.horizontal, 6)
                            .frame(minWidth: 27, minHeight: 25)
                            .background(number == page ? LibraryPalette.accentFill : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverRowBackground(cornerRadius: 5, enabled: number != page)
                    .disabled(store.busy && !store.scanning)
                    .accessibilityLabel(VL("第 \(number + 1) 页，共 \(last + 1) 页"))
                    .accessibilityAddTraits(number == page ? .isSelected : [])
                }
                pageButton(VL("下一页"), icon: "chevron-right", page: page + 1, disabled: page == last)
            }
            .padding(.horizontal, inset)
            .frame(maxWidth: .infinity, minHeight: 40)
        }
        .background(LibraryPalette.surface)
    }

    private func pageButton(_ title: String, icon: String, page: Int, disabled: Bool) -> some View {
        Button {
            store.load(page: page)
        } label: {
            Tabler(name: icon, size: 13).frame(width: 16)
        }
        .buttonStyle(LibraryButtonStyle())
        .controlSize(.small)
        .disabled(disabled || (store.busy && !store.scanning))
        .help(title)
        .accessibilityLabel(title)
    }

    private var statusBar: some View {
        VStack(spacing: 0) {
            LibraryRule()
            HStack(spacing: 10) {
                if store.busy {
                    ProgressView().controlSize(.small).accessibilityLabel(VL("正在处理"))
                } else {
                    Tabler(name: "info-circle", size: 15)
                        .foregroundStyle(.secondary)
                }

                Text(VLStatus(store.status))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(VLStatus(store.status))
                Spacer(minLength: 10)
                if store.hasFailedMarkSubmission {
                    Button(VL("重试保存")) { store.retryFailedMarkSubmissions() }
                        .buttonStyle(LibraryButtonStyle())
                }
                if store.draftCount > 0 {
                    Text(store.isSubmittingMarks ? VL("标记保存中") : VL("\(store.draftCount) 条标记待提交"))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(VL("已索引 \((store.results.indexedAssets ?? 0).formatted()) 个视频"))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if store.isDiscovering {
                    Button(VL("暂停扫描")) { store.pauseScan() }
                        .buttonStyle(LibraryButtonStyle())
                        .disabled(!store.scanCanPause)
                } else if store.scanning {
                    Button(VL("停止")) { store.cancelScan() }
                        .buttonStyle(LibraryButtonStyle())
                } else if let folder = store.pausedScanFolders.first, !store.busy {
                    let url = URL(fileURLWithPath: folder, isDirectory: true)
                    Button(VL("继续扫描")) { store.scan(url) }
                        .buttonStyle(LibraryButtonStyle())
                        .help(VL("继续扫描 \(url.lastPathComponent)"))
                }
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, inset)
            .frame(minHeight: 42)
            .background(LibraryPalette.canvas)
        }
    }

}

private struct WorkbenchToolbarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        WorkbenchToolbarButton(label: configuration.label, enabled: isEnabled, pressed: configuration.isPressed)
    }
}

private struct WorkbenchToolbarButton<Label: View>: View {
    let label: Label
    let enabled: Bool
    let pressed: Bool
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        label
            .frame(width: 32, height: 30)
            .background(enabled && (hovered || pressed) ? LibraryPalette.accentFill : .clear, in: shape)
            .opacity(enabled ? (pressed ? 0.7 : 1) : 0.45)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

private struct SearchTagFlow: Layout {
    private let horizontalSpacing: CGFloat = 5
    private let verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? subviews.reduce(CGFloat.zero) { total, view in
            total + view.sizeThatFits(.unspecified).width + horizontalSpacing
        }
        let positions = frames(for: subviews, width: width)
        return CGSize(width: width, height: positions.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(for: subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let ideal = view.sizeThatFits(.unspecified)
            let itemWidth = min(ideal.width, max(1, width))
            let height = itemWidth == ideal.width ? ideal.height
                : view.sizeThatFits(ProposedViewSize(width: itemWidth, height: nil)).height
            if x > 0 && x + itemWidth > width {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: itemWidth, height: height))
            x += itemWidth + horizontalSpacing
            rowHeight = max(rowHeight, height)
        }
        return frames
    }
}

private struct WorkbenchRow: View {
    let store: LibraryStore
    let video: Video
    let selected: Bool
    let confirmTrash: (Video) -> Void
    @State private var hovering = false

    private var marks: [ManualMark] {
        (video.manualMarks ?? []).filter { !$0.isCover }.sorted {
            if $0.label == $1.label { return ($0.time, $0.id) < ($1.time, $1.id) }
            return TagOrder.precedes($0.label, $1.label)
        }
    }

    var body: some View {
        let tags = marks
        let row = HStack(alignment: .center, spacing: 10) {
            Button { store.selectVideo(video) } label: {
                MediaThumbnail(video: video, allowDiskReads: store.allowsListingThumbnailReads(video))
                    .frame(width: 92, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(alignment: .bottomTrailing) {
                        if let time = video.duration {
                            Text(videoTime(time)).font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 2)
                                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
                                .padding(3)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(VL("选择视频 \(video.name)"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            VStack(alignment: .leading, spacing: 5) {
                Button { store.selectVideo(video) } label: {
                    HStack(spacing: 5) {
                        Text(video.name).font(.callout.weight(.semibold))
                            .lineLimit(1).truncationMode(.middle)
                        if video.isFavorite { FavoriteBadge() }
                        if video.isPending {
                            Text(VL("索引中")).font(.caption2).foregroundStyle(.secondary)
                        } else if video.isIndexed {
                            Tabler(name: "circle-check", size: 13)
                                .foregroundStyle(LibraryPalette.accent).help(VL("画面已索引"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(video.relativePath)
                HStack(spacing: 4) {
                    ForEach(Array(tags.prefix(3))) { mark in
                        let colors = LibraryPalette.tag(mark.label)
                        Button { store.selectHit(mark.time, in: video) } label: {
                            Text(mark.label).font(.caption).lineLimit(1)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(colors.fill, in: Capsule())
                                .foregroundStyle(colors.ink)
                                .overlay(Capsule().strokeBorder(colors.border).allowsHitTesting(false))
                        }
                        .buttonStyle(.plain)
                        .hoverRing(Capsule())
                        .help(VL("\(mark.label) · 跳到 \(videoTime(mark.time))"))
                    }
                    if tags.count > 3 {
                        Menu {
                            ForEach(tags) { mark in
                                Button("\(mark.label) · \(videoTime(mark.time))") { store.selectHit(mark.time, in: video) }
                            }
                        } label: { Text("+\(tags.count - 3)").font(.caption) }
                        .menuStyle(.borderlessButton).fixedSize()
                    }
                    if tags.isEmpty { Text(VL("暂无标签")).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 5) {
                if let time = video.hitTime {
                    Button(videoTime(time)) { store.selectHit(time, in: video) }
                        .buttonStyle(.plain).foregroundStyle(LibraryPalette.accent)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .help(VL("跳到命中画面"))
                    if let times = video.hitTimes, times.count > 1 {
                        Menu {
                            ForEach(times, id: \.self) { at in
                                Button(videoTime(at)) { store.selectHit(at, in: video) }
                            }
                        } label: { Text("+\(times.count - 1)").font(.caption2) }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel(VL("查看全部 \(times.count) 处命中"))
                    }
                }
                Text(video.size).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(6)
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .background(selected ? LibraryPalette.accentFill : (hovering ? LibraryPalette.hoverFill : LibraryPalette.surface),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(selected ? LibraryPalette.accent : (hovering ? LibraryPalette.accent.opacity(0.35) : .clear))
            .allowsHitTesting(false))
        .overlay(alignment: .bottom) {
            if !selected && !hovering {
                LibraryPalette.rule.opacity(0.7).frame(height: 1).padding(.horizontal, 4).allowsHitTesting(false)
            }
        }
        Group {
            if !video.isPending && !store.busy {
                row.contentShape(Rectangle())
                    .draggable(store.dragPayload(for: video))
            } else {
                row
            }
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .contextMenu {
            FavoriteMenuButton(store: store, video: video)
            Button(VL("移到废纸篓…"), role: .destructive) { confirmTrash(video) }
                .disabled(!store.canTrash(video))
        }
    }
}

struct LibraryRule: View {
    var body: some View {
        Rectangle()
            .fill(LibraryPalette.rule)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}
