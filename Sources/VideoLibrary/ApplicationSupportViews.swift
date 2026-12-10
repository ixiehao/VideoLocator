import AppKit
import SwiftUI

enum LibrarySupportWindow {
    static let about = "library-about"
    static let help = "library-help"
    static let dependencies = "library-dependencies"
}

struct LibrarySupportCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.libraryWorkspace) private var workspace
    @ObservedObject var store: LibraryStore
    @ObservedObject var updates: LibraryUpdates
    let localizer: LibraryLocalization

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(VL("关于 \(LibraryAppMetadata.name)")) {
                openWindow(id: LibrarySupportWindow.about)
            }
        }

        CommandGroup(replacing: .newItem) {
            Button(VL("添加文件夹…")) { store.chooseFolder(forIndex: true) }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(store.busy || !store.isReady)
        }

        CommandGroup(after: .textEditing) {
            Button(VL("聚焦搜索")) { workspace?.focusSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(workspace == nil)
        }

        CommandGroup(after: .toolbar) {
            Button(VL("显示或隐藏素材库侧栏")) { workspace?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(workspace == nil)
            Button(VL("显示或隐藏视频预览")) { workspace?.togglePreview() }.disabled(workspace == nil)
            Button(VL("标签库")) { workspace?.openTags() }.disabled(workspace == nil)
        }

        CommandMenu(VL("语言")) {
            Picker(VL("语言"), selection: Binding(get: { localizer.selection }, set: { value in
                localizer.select(value)
                LibraryNativeMenu.schedule()
            })) {
                Text(VL("跟随系统")).tag(LibraryLanguage.system)
                Divider()
                ForEach(LibraryLanguage.allCases) { language in
                    Text(language.nativeName).tag(language.rawValue)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        CommandGroup(replacing: .help) {
            Button(LibraryAppMetadata.helpTitle) {
                openWindow(id: LibrarySupportWindow.help)
            }
            Divider()
            Button(VL("检查更新…")) { updates.check(manual: true) }
            if let page = updates.newerVersion {
                Button(VL("查看新版本")) { NSWorkspace.shared.open(page) }
            }
            Button(VL("检查依赖…")) {
                openWindow(id: LibrarySupportWindow.dependencies)
            }
        }
    }
}

struct LibraryWorkspaceCommands {
    let focusSearch: () -> Void
    let toggleSidebar: () -> Void
    let togglePreview: () -> Void
    let openTags: () -> Void
}

extension FocusedValues {
    private struct LibraryWorkspaceKey: FocusedValueKey { typealias Value = LibraryWorkspaceCommands }

    var libraryWorkspace: LibraryWorkspaceCommands? {
        get { self[LibraryWorkspaceKey.self] }
        set { self[LibraryWorkspaceKey.self] = newValue }
    }
}

enum LibraryAppMetadata {
    static var name: String {
        string("CFBundleDisplayName") ?? string("CFBundleName") ?? "Video Locator"
    }

    static var helpTitle: String { VL("\(name) 帮助") }
    static var release: String { string("CFBundleShortVersionString") ?? "0.0.0" }

    static var aboutTitle: String { VL("关于 \(name)") }
    static var build: String? { string("CFBundleVersion") }

    static func versionLine(_ release: String, build: String?, language: LibraryLanguage) -> String {
        if let build, build != release { return language.text("版本 \(release)（构建 \(build)）") }
        return language.text("版本 \(release)")
    }

    private static func string(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else {
            return nil
        }
        return value
    }
}

struct LibraryAboutView: View {
    let language: LibraryLanguage

    var body: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 72, height: 72)
                .accessibilityHidden(true)
            Text(LibraryAppMetadata.name)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text(LibraryAppMetadata.versionLine(LibraryAppMetadata.release, build: LibraryAppMetadata.build,
                                               language: language))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text(VL("""
            本机查找视频文件和命中的画面。
            开发者 Xiehao。视频和索引在本机处理。
            图标采用 Tabler Icons（MIT），画面检索组件可按需安装。
            """))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
            Link(VL("开发者主页"), destination: URL(string: "https://ixiehao.github.io/")!)
            if let license = Bundle.main.url(forResource: "LICENSE", withExtension: "txt", subdirectory: "Tabler") {
                Link(VL("查看 Tabler Icons（MIT）"), destination: license)
            }
            if let source = LibraryReleaseSource(Bundle.main.object(forInfoDictionaryKey: "VideoLocatorReleaseRepository") as? String) {
                Link(VL("项目与反馈"), destination: source.site)
            }
        }
        .font(.callout)
        .padding(24)
        .frame(width: 420)
        .background(AboutWindowTitle(title: language.text("关于 \(LibraryAppMetadata.name)")))
    }
}

// SwiftUI reads the scene title when it first creates the macOS window.
private struct AboutWindowTitle: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> TitleView { TitleView() }
    func updateNSView(_ view: TitleView, context: Context) { view.localizedTitle = title }

    final class TitleView: NSView {
        var localizedTitle = "" { didSet { applyTitle() } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyTitle()
        }

        private func applyTitle() {
            if let window, !localizedTitle.isEmpty, window.title != localizedTitle {
                window.title = localizedTitle
            }
        }
    }
}

struct LibraryHelpView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 21) {
                Text(LibraryAppMetadata.helpTitle)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)

                topic(VL("查找画面")) {
                    Text(VL("1. 添加视频文件夹，在左侧选中文件夹并点击「建立画面索引」。"))
                    Text(VL("2. 切换到「画面」，输入画面描述，例如「飞龙」或「一大片沙丘」。"))
                    Text(VL("3. 选中结果，在右侧点击命中缩略图跳转到相应时间。文件名旁的对勾表示已有画面索引。"))
                    Text(VL("切换到「文件名」可按名称或路径查找。移动或重命名视频后，重新扫描文件夹即可刷新位置。"))
                }

                topic(VL("索引和隐私")) {
                    Text(VL("取帧、检索和预览都在本机完成。索引、标签和标记保存在各素材库文件夹，随目录和移动硬盘携带。"))
                    Text(VL("重新添加文件夹时，VideoLocator.sqlite3 可恢复画面索引和手动标记。移除素材库登记时，保留索引和原视频。第三方同步工具可能同步这些索引。"))
                }

                topic(VL("快速浏览与手动标记")) {
                    Text(VL("选中视频后，可在右侧调整快速浏览的缩略图数量，点击画面跳转；点击「放大观看」可使用更大的播放器。"))
                    Text(VL("点击已有标签可直接标记当前画面；输入新标签后可点击「标记当前画面」。搜索栏下方的标签可直接查找相应标记。命中和手动标记集中显示在同一条画面带。"))
                    Text(VL("标签按素材库分别保存。点击「标签库」可搜索、添加、修改、导入、导出或复制标签到其他库；标签文件不包含视频与时间标记。"))
                }

                topic(VL("模型与推理库")) {
                    Text(VL("素材库、快速预览、手动标签及搜索无需 Python，可在安装应用后直接使用。"))
                    Text(VL("使用画面检索时才需要 Python 3.14。需要中文图文检索时，再到「模型与推理库」安装 SigLIP 2 和推理库，选择模型后建立画面索引。"))
                    Link(VL("下载 Python 3.14"), destination: CatalogRuntime.downloadURL)
                    Button(VL("模型与推理库…")) { openWindow(id: LibrarySupportWindow.dependencies) }
                }

                topic(VL("键盘快捷键")) {
                    Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 7) {
                        shortcut(VL("添加文件夹"), "⌘O")
                        shortcut(VL("聚焦搜索"), "⌘F")
                        shortcut(VL("显示或隐藏素材库侧栏"), "⌥⌘S")
                        shortcut(VL("索引设置"), "⌘,")
                    }
                }

                topic(VL("版本与更新")) {
                    Text(VL("在「帮助 → 检查更新…」查看发布信息，在「关于 Video Locator」查看当前版本。"))
                    Text(VL("在「帮助」中检查更新和依赖，在「语言」中切换界面语言。"))
                }

                topic(VL("第三方组件许可")) {
                    Text(VL("随包的第三方组件各自适用其许可证。"))
                    licenseButton(VL("查看 Tabler Icons（MIT）"), name: "LICENSE", suffix: "txt", directory: "Tabler")
                    licenseButton(VL("查看可选模型声明"), name: "NOTICE", suffix: "md", directory: "SemanticModel")
                    Text(VL("「模型与推理库」列出各组件的来源与版本。安装后的推理库许可位于各分发包的元数据中。"))
                }
            }
            .frame(maxWidth: 575, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(LibraryPalette.surface)
        .buttonStyle(LibraryButtonStyle())
        .tint(LibraryPalette.accent)
    }

    private func topic<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            content()
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func shortcut(_ action: String, _ keys: String) -> some View {
        GridRow {
            Text(action)
            Text(keys).font(.callout.monospaced()).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func licenseButton(_ title: String, name: String, suffix: String?, directory: String) -> some View {
        if let url = Bundle.main.url(forResource: name, withExtension: suffix, subdirectory: directory) {
            Button(title) { NSWorkspace.shared.open(url) }
        }
    }
}

struct LibraryStorageSettingsView: View {
    @ObservedObject var store: LibraryStore
    @State private var pendingCleanup: Cleanup?

    private enum Cleanup: String, CaseIterable {
        case previews, libraries, actions

        var title: String {
            switch self {
            case .previews: VL("清除预览缓存")
            case .libraries: VL("移除全部素材库")
            case .actions: VL("清除动作索引")
            }
        }

        var icon: String {
            switch self {
            case .previews: "photo"
            case .libraries: "folder"
            case .actions: "movie"
            }
        }

        var effect: String {
            switch self {
            case .previews: VL("清除本机的缩略图和预览缓存。下次浏览时按需重建，保留原视频和标记。")
            case .libraries: VL("清空应用中的素材库列表。保留原视频、标签、标记和文件夹内的索引，可重新添加。")
            case .actions: VL("清除已连接素材库及其备份中的动作分析结果。保留原视频、画面索引和手动标记。")
            }
        }

        var button: String {
            switch self {
            case .previews: VL("清除缓存")
            case .libraries: VL("移除全部")
            case .actions: VL("清除索引")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(VL("索引设置"))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if store.supportsStorageSettings {
                indexLocation
                VStack(alignment: .leading, spacing: 8) {
                    Text(VL("清理")).font(.headline).accessibilityAddTraits(.isHeader)
                    VStack(spacing: 0) {
                        ForEach(Cleanup.allCases, id: \.self) { action in
                            if action != .previews { Divider().overlay(LibraryPalette.rule) }
                            cleanupRow(action)
                        }
                    }
                    .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(LibraryPalette.rule).allowsHitTesting(false))
                }
            } else {
                Text(VL("当前使用旧版测试数据库。索引设置适用于按素材库分开的索引。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 546, alignment: .leading)
        .background(LibraryPalette.canvas)
        .buttonStyle(LibraryButtonStyle())
        .tint(LibraryPalette.accent)
        .alert(pendingCleanup.map { "\($0.title)？" } ?? "", isPresented: Binding(
            get: { pendingCleanup != nil }, set: { if !$0 { pendingCleanup = nil } }),
            presenting: pendingCleanup) { action in
            Button(VL("取消"), role: .cancel) { pendingCleanup = nil }
            Button(action.title, role: .destructive) {
                pendingCleanup = nil
                switch action {
                case .previews: store.clearPreviews()
                case .libraries: store.clearIndex()
                case .actions: store.clearActions()
                }
            }
        } message: { action in
            Text(action.effect)
        }
    }

    private var indexLocation: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(VL("素材库索引位置")).font(.headline)
            if let storage = store.storage {
                Text(VLStatus(storage.database)).font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(VL("索引、标签和标记随素材库文件夹保存。移动文件夹时请保留索引文件。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 10))
    }

    private func cleanupRow(_ action: Cleanup) -> some View {
        HStack(spacing: 11) {
            Tabler(name: action.icon, size: 17)
                .foregroundStyle(LibraryPalette.accent)
                .frame(width: 33, height: 33)
                .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(action.title).font(.callout.weight(.semibold))
                Text(action.effect).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if action == .actions {
                    Text(VL("此操作需要 Python 3.14。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(role: action == .previews ? nil : .destructive) { pendingCleanup = action } label: {
                Text("\(action.button)…").fixedSize(horizontal: true, vertical: false)
            }
            .controlSize(.small)
            .accessibilityLabel(action.title)
            .accessibilityIdentifier("index-cleanup-\(action.rawValue)")
            .disabled(store.busy || !store.isReady)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 12)
    }
}
