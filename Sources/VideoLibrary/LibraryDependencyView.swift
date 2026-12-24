import AppKit
import AVKit
import SwiftUI

private struct SearchComponents: Decodable {
    struct Action: Decodable {
        let supported: Bool
        let runtimeInstalled: Bool
        let modelInstalled: Bool
        let runtimeBytes: Int64
        let modelBytes: Int64
    }
    struct Model: Decodable, Identifiable {
        let id: String
        let name: String
        let detail: String
        let installed: Bool
        let requiresRuntime: Bool
        let source: URL?
        let bytes: Int64?
    }

    struct Library: Decodable, Identifiable {
        let name: String
        let version: String
        let detail: String
        let bytes: Int64
        let source: URL
        var id: String { name }
    }

    let models: [Model]
    let selected: String
    let visualEnabled: Bool
    let libraries: [Library]
    let runtimeInstalled: Bool
    let runtimeError: String?
    let runtimeBytes: Int64
    let directory: String
    let pythonVersion: String
    let pythonArchitecture: String
    let action: Action?
}

struct LibraryDependencyView: View {
    @ObservedObject var store: LibraryStore
    var startVisualSearch: (() -> Void)? = nil
    @State private var report: SearchComponents?
    @State private var pythonPath: String?
    @State private var pythonMissing = false
    @State private var message: String?
    @State private var failure: String?
    @State private var operation: Task<Void, Never>?
    @State private var operationID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(VL("模型与推理库")).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                            Text(VL("选择检索模型，管理本机运行组件。"))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 14)
                        if CatalogRuntime.supportsVisualSearch {
                            Button { refresh() } label: {
                                Label { Text(VL("重新检查")) } icon: { Tabler(name: "refresh", size: 14) }
                            }
                            .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                            .disabled(operation != nil)
                        }
                    }
                    .padding(.bottom, 4)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(VL("运行环境")).font(.headline).accessibilityAddTraits(.isHeader)
                        HStack(alignment: .top, spacing: 12) {
                            if CatalogRuntime.supportsVisualSearch {
                                section("Python") { pythonPrerequisite }
                            }
                            section(VL("媒体组件")) { mediaPrerequisite }
                        }
                    }
                    if !CatalogRuntime.supportsVisualSearch {
                        section(VL("画面检索")) {
                            Text(VL("画面检索需要 Apple Silicon。Intel 版支持素材库、视频预览和手动标签。"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else if let report {
                        if let startVisualSearch, report.visualEnabled, report.models.contains(where: {
                            $0.id == report.selected && $0.installed && (!$0.requiresRuntime || report.runtimeInstalled)
                        }) {
                            Button(VL("开始画面检索"), action: startVisualSearch)
                                .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                                .disabled(operation != nil || !store.isReady)
                        }
                        section(VL("画面检索")) { visualSwitch(report) }
                        section(VL("画面检索模型")) { models(report) }
                        section(VL("推理库")) { libraries(report) }
                        DisclosureGroup(VL("组件存储位置")) {
                            Text(report.directory)
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled).padding(.top, 5)
                        }
                        .font(.caption)
                    } else if operation != nil {
                        ProgressView(VL("正在检查组件…")).controlSize(.small)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(LibraryPalette.canvas)
            if let text = failure ?? message {
                Divider()
                HStack(spacing: 11) {
                    if operation != nil { ProgressView().controlSize(.small) }
                    Text(VLStatus(text))
                        .font(.callout).foregroundStyle(failure == nil ? Color.secondary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    if operation != nil {
                        Button(VL("取消")) { operation?.cancel() }
                    }
                }
                .padding(16)
            }
        }
        .buttonStyle(LibraryButtonStyle())
        .tint(LibraryPalette.accent)
        .frame(minWidth: 420, idealWidth: 680, minHeight: 400, idealHeight: 640)
        .onAppear { if CatalogRuntime.supportsVisualSearch && report == nil && operation == nil { refresh() } }
        .onDisappear {
            operation?.cancel()
            operation = nil
            operationID = nil
        }
    }

    private func visualSwitch(_ report: SearchComponents) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Tabler(name: "photo-spark", size: 20)
                .foregroundStyle(LibraryPalette.accent)
                .frame(width: 40, height: 40)
                .background(LibraryPalette.accentFill, in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(VL("启用画面检索")).font(.callout.weight(.semibold))
                Text(VL("关闭时使用轻量模式，手动标签与视频预览仍可使用。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle(VL("启用画面检索"), isOn: Binding(
                get: { report.visualEnabled },
                set: { enabled in run(["set-visual-enabled", enabled ? "on" : "off"], selecting: true) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(operation != nil || store.busy)
            .accessibilityLabel(VL("启用画面检索"))
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(LibraryPalette.rule).allowsHitTesting(false))
    }

    private var pythonPrerequisite: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(report.map { "\($0.pythonVersion) · \($0.pythonArchitecture)" } ?? "Python 3.14")
                .font(.callout.weight(.medium))
            Text(pythonPath ?? VL("画面检索按需安装"))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .lineLimit(2).truncationMode(.middle)
            if pythonMissing {
                state(VL("未安装或不兼容"), ready: false)
                Link(VL("下载 Python 3.14"), destination: CatalogRuntime.downloadURL).font(.caption)
            } else if pythonPath != nil {
                state(VL("就绪"), ready: true)
            } else {
                Text(VL("检查中…")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
    }

    private var mediaPrerequisite: some View {
        let worker = FileManager.default.isExecutableFile(atPath: store.catalog.worker)
        let player = NSClassFromString(NSStringFromClass(AVPlayerView.self)) != nil
        return VStack(alignment: .leading, spacing: 6) {
            Text(VL("AVKit 与取帧组件")).font(.callout.weight(.medium))
            Text(VL("用于视频播放和画面预览"))
                .font(.caption).foregroundStyle(.secondary)
            state(worker && player ? VL("就绪") : VL("组件不可用"), ready: worker && player)
        }
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
    }

    private func models(_ report: SearchComponents) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                LazyVGrid(columns: [GridItem(.flexible(minimum: 250)), GridItem(.flexible(minimum: 250))], spacing: 10) {
                    ForEach(report.models) { model in modelCard(model, report: report) }
                }
                VStack(spacing: 10) {
                    ForEach(report.models) { model in modelCard(model, report: report) }
                }
            }
            Text(VL("切换模型后，为需要搜索的素材补建该模型的索引。切回原模型可复用已有索引。"))
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup(VL("自定义模型格式")) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(VL("选择包含 image.onnx、text.onnx、tokenizer.model 的文件夹。支持自包含的 SigLIP 2 224 图像、文本双塔，应用会分别试运行并检查向量尺寸。"))
                    Text(VL("可附 profile.json 自定义 name 和 minimum_cosine（0–1）；未填写时使用文件夹名称和默认阈值。请仅导入信任来源的模型。"))
                }
                .padding(.top, 6)
                .font(.caption).foregroundStyle(.secondary)
            }
            Button { choose("import-model", folderOnly: true) } label: {
                LibraryActionLabel(title: VL("导入自定义模型…"), icon: "folder-down")
            }
                .disabled(!report.runtimeInstalled)
            if !report.runtimeInstalled {
                Text(VL("先安装推理库，即可运行 SigLIP 2 和验证自定义模型。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(operation != nil)
    }

    private func modelCard(_ model: SearchComponents.Model, report: SearchComponents) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.name).font(.callout.weight(.semibold))
                Spacer(minLength: 4)
                if report.visualEnabled && report.selected == model.id && model.installed {
                    let ready = !model.requiresRuntime || report.runtimeInstalled
                    state(ready ? VL("使用中") : VL("需要推理库"), ready: ready)
                } else {
                    state(model.installed ? VL("已安装") : VL("未安装"), ready: model.installed)
                }
                Toggle(VL("使用 \(model.name)"), isOn: Binding(
                    get: { report.visualEnabled && report.selected == model.id },
                    set: { enabled in
                        run(enabled ? ["use-model", model.id] : ["set-visual-enabled", "off"], selecting: true)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!model.installed || (model.requiresRuntime && !report.runtimeInstalled) || store.busy)
                .accessibilityLabel(VL("使用 \(model.name)"))
                .help(!model.installed ? VL("请先安装模型") : model.requiresRuntime && !report.runtimeInstalled ? VL("请先安装推理库") : VL("启用或关闭此模型"))
            }
            Text(modelDescription(model) + (model.bytes.map { " · " + size($0) } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if !model.installed {
                    Button { run(["install-model"], progress: "正在下载 SigLIP 2…") } label: {
                        LibraryActionLabel(title: VL("下载模型"), icon: "download")
                    }
                        .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                    Button { choose("install-model", folderOnly: false) } label: {
                        LibraryActionLabel(title: VL("离线导入…"), icon: "file-import")
                    }
                }
                if let link = model.source {
                    Link(VL("来源与许可"), destination: link).font(.caption)
                }
            }
            if model.installed && report.selected != model.id && model.requiresRuntime && !report.runtimeInstalled {
                Text(VL("安装下方推理库后可使用此模型。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(LibraryPalette.canvas, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(LibraryPalette.rule).allowsHitTesting(false))
    }

    private func libraries(_ report: SearchComponents) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(VL("SigLIP 2 和自定义模型所需组件")).font(.callout)
                Spacer()
                state(report.runtimeInstalled ? VL("已安装") : VL("未安装"), ready: report.runtimeInstalled)
            }
            DisclosureGroup(VL("查看组件与版本")) {
                VStack(spacing: 10) {
                    ForEach(report.libraries) { library in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Link(library.name, destination: library.source)
                                    .font(.callout.weight(.medium))
                                Text(VLStatus(library.detail)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Text(library.version).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(size(library.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(minWidth: 65, alignment: .trailing)
                        }
                    }
                }
                .padding(.top, 9)
            }
            if !report.runtimeInstalled {
                if let error = report.runtimeError {
                    Text(VLStatus(error)).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                HStack {
                    Button {
                        run(["install-runtime"], progress: "正在下载推理库…")
                    } label: {
                        LibraryActionLabel(title: "\(report.runtimeError == nil ? VL("下载推理库") : VL("重新安装"))（\(size(report.runtimeBytes))）", icon: "download")
                    }
                    .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                    Button { choose("install-runtime", folderOnly: false) } label: {
                        LibraryActionLabel(title: VL("离线导入…"), icon: "file-import")
                    }
                }
                Text(VL("可在线下载，或导入已下载的推理库组件包。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(operation != nil)
    }

    private func actionComponents(_ action: SearchComponents.Action) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(VL("按需安装本机动作模型。结果为候选片段，遮挡和相似画面可能导致漏检或误判。"))
                .font(.callout).foregroundStyle(.secondary)
            if !action.supported {
                Text(VL("需要 Apple Silicon 和 macOS 26 或更新版本。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    Text(VL("本机推理库 · \(size(action.runtimeBytes))")).font(.callout)
                    Spacer()
                    if action.runtimeInstalled { state(VL("已安装"), ready: true) }
                    else {
                        Button(VL("下载")) { run(["install-action-runtime"], progress: "正在安装动作推理库…") }
                        Button(VL("离线导入…")) { choose("install-action-runtime", folderOnly: false) }
                    }
                }
                HStack {
                    Text("Qwen3-VL 2B · \(size(action.modelBytes))").font(.callout)
                    Spacer()
                    if action.modelInstalled { state(VL("已安装"), ready: true) }
                    else {
                        Button(VL("下载")) { run(["install-action-model"], progress: "正在安装动作模型…") }
                        Button(VL("离线导入…")) { choose("install-action-model", folderOnly: false) }
                    }
                }
                Link(VL("模型来源与许可"), destination: URL(string: "https://huggingface.co/mlx-community/Qwen3-VL-2B-Instruct-4bit")!)
                    .font(.caption)
                Text(VL("动作索引保存在视频目录的 VideoLocator.sqlite3；如果该目录由其他软件同步，索引也可能被同步。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(operation != nil)
    }

    private func modelDescription(_ model: SearchComponents.Model) -> String {
        switch model.id {
        case "vision": return VL("系统自带，适合搜索常见场景和物体。")
        case "siglip2-base": return VL("支持中文描述画面，需安装下方推理库。")
        default: return VLStatus(model.detail)
        }
    }

    private func state(_ title: String, ready: Bool) -> some View {
        HStack(spacing: 4) {
            if ready { Tabler(name: "circle-check", size: 13) }
            Text(title).font(.caption.weight(.medium))
        }
        .foregroundStyle(ready ? Color.green : Color.secondary)
    }

    private func size(_ bytes: Int64) -> String {
        if bytes < 1_048_576 { return "\((Double(bytes) / 1024).formatted(.number.precision(.fractionLength(0)))) KiB" }
        return "\((Double(bytes) / 1_048_576).formatted(.number.precision(.fractionLength(1)))) MiB"
    }

    private func choose(_ command: String, folderOnly: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = !folderOnly
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = VL("导入")
        panel.message = folderOnly ? VL("请选择自定义模型文件夹。") : VL("请选择组件 ZIP 或已解包的组件文件夹。")
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            run([command, folderOnly ? "--folder" : "--location", url.path], progress: "正在验证本地组件…")
        }
    }

    private func refresh() { run(["components"]) }

    private func run(_ args: [String], progress: String? = nil, selecting: Bool = false) {
        guard operation == nil, !selecting || !store.busy else { return }
        failure = nil
        message = progress
        let job = UUID()
        operationID = job
        let reportsProgress: (@Sendable (String) -> Void)?
        if progress != nil {
            reportsProgress = { text in
                Task { @MainActor in
                    guard operationID == job, let operation, !operation.isCancelled else { return }
                    message = text
                }
            }
        } else {
            reportsProgress = nil
        }
        operation = Task {
            defer {
                if operationID == job {
                    operationID = nil
                    operation = nil
                }
            }
            do {
                let catalog = store.catalog
                let interpreter = try await Task.detached { try catalog.pythonForModels() }.value
                try Task.checkCancellation()
                guard operationID == job else { return }
                pythonPath = interpreter
                pythonMissing = false
                let value: SearchComponents = try await store.catalog.run(args, progress: reportsProgress)
                guard operationID == job else { return }
                report = value
                store.updateVisualState(value.visualEnabled)
                message = progress == nil ? nil : "操作完成。"
                if selecting { store.load(page: 0) }
            } catch is CancellationError {
                if operationID == job { message = "操作已取消。" }
            } catch is PythonRequired {
                guard operationID == job else { return }
                pythonMissing = true
                pythonPath = nil
                report = nil
                message = CatalogRuntime.installationMessage
            } catch {
                if operationID == job { failure = error.localizedDescription }
            }
        }
    }
}
