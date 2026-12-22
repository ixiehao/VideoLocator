import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TagLibraryView: View {
    private struct TagDeletion {
        let source: Int
        let name: String
    }

    @ObservedObject var store: LibraryStore
    var onDone: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var newName = ""
    @State private var editingName: String?
    @State private var replacement = ""
    @State private var deletion: TagDeletion?
    @State private var chosenSource: Int?
    @State private var destination: Int?
    @State private var selectedTags: Set<String> = []
    private let tagColumns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 6), count: 4)

    private var source: Int? {
        let available = store.registeredSources
        if let chosenSource, available.contains(where: { $0.id == chosenSource }) { return chosenSource }
        if let current = store.currentTagSource, available.contains(where: { $0.id == current }) { return current }
        return available.first?.id
    }

    private var sourceTags: [String] { store.tagsSource == source ? store.tags : [] }
    private var tagsReady: Bool {
        source != nil && store.tagsSource == source && !store.loadingTags && store.tagLoadError == nil
    }

    private var visibleTags: [String] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return sourceTags.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
    }

    private func duplicate(_ name: String, excluding current: String? = nil) -> Bool {
        let value = NativeCatalog.normalize(name.trimmingCharacters(in: .whitespacesAndNewlines))
        return sourceTags.contains { $0 != current && NativeCatalog.normalize($0) == value }
    }

    private func validLabel(_ name: String) -> Bool {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        return !value.isEmpty && value != ManualMark.coverLabel && value.unicodeScalars.count <= 80 &&
            !value.unicodeScalars.contains { $0.value < 32 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(VL("标签库")).font(.title2.weight(.semibold))
                    Text(VL("标签按素材库独立保存，可按需复制。"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(onDone == nil ? VL("完成") : VL("返回素材")) {
                    if let onDone { onDone() } else { dismiss() }
                }
                    .buttonStyle(LibraryButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                tagManagement
                HStack {
                    Text(VL("已有标签")).font(.headline)
                    Text(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? VL("\(sourceTags.count) 个") : VL("\(visibleTags.count) / \(sourceTags.count) 个"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    LibraryInput(placeholder: VL("搜索标签"), text: $search, icon: "search")
                        .frame(maxWidth: 200)
                }
                HStack(spacing: 12) {
                    Button(VL("全选当前结果")) { selectedTags.formUnion(visibleTags) }
                        .buttonStyle(.link).font(.caption)
                        .disabled(!tagsReady || visibleTags.isEmpty || store.savingMark)
                    if !selectedTags.isEmpty {
                        Button(VL("清空选择")) { selectedTags.removeAll() }
                            .buttonStyle(.link).font(.caption)
                            .disabled(store.savingMark)
                    }
                    Spacer(minLength: 0)
                }
                if let editingName {
                    renameEditor(editingName)
                }
                tagList
                Divider()
                copyControls
                if store.legacyTagCount > 0 {
                    Button(VL("导入旧版未关联标签（\(store.legacyTagCount)）")) {
                        if let source { store.copyTags(from: nil, to: source) }
                    }.disabled(source == nil || store.savingMark)
                }
                if let notice = store.tagNotice {
                    Text(VLStatus(notice)).font(.caption).foregroundStyle(LibraryPalette.accent)
                }
                Text(VL("勾选标签后可复制或导出；不勾选时处理全部。使用标签旁的按钮修改或删除。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollIndicators(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LibraryPalette.canvas)
        }
        .background(LibraryPalette.surface)
        .buttonStyle(LibraryButtonStyle())
        .tint(LibraryPalette.accent)
        .frame(minWidth: 420, idealWidth: 720, minHeight: 420, idealHeight: 590)
        .onAppear { store.refreshLegacyTags() }
        .onDisappear { store.setTagLibrarySource(nil) }
        .onChange(of: source, initial: true) { _, value in
            destination = nil; editingName = nil; replacement = ""; newName = ""; search = ""; selectedTags = []
            deletion = nil
            store.setTagLibrarySource(value)
        }
        .onChange(of: store.tags) { _, tags in
            if let editingName, !tags.contains(editingName) {
                let newName = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                if selectedTags.contains(editingName) && tags.contains(newName) {
                    selectedTags.remove(editingName)
                    selectedTags.insert(newName)
                }
                self.editingName = nil; replacement = ""
            }
            selectedTags.formIntersection(tags)
            if tags.contains(newName.trimmingCharacters(in: .whitespacesAndNewlines)) { newName = "" }
        }
        .alert(VL("删除标签？"), isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }), presenting: deletion) { target in
            Button(VL("取消"), role: .cancel) { deletion = nil }
            Button(VL("删除"), role: .destructive) {
                if source == target.source { store.deleteTag(target.name, source: target.source) }
                deletion = nil
            }
        } message: { _ in
            Text(VL("仅未用于现有标记的标签可以删除，不会删除视频。"))
        }
        .alert(VL("操作未完成"), isPresented: Binding(
            get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button(VL("好")) { store.errorMessage = nil }
        } message: { Text(VLStatus(store.errorMessage ?? "")) }
    }

    private var tagManagement: some View {
        VStack(alignment: .leading, spacing: 9) {
            sourcePicker
            Divider().overlay(LibraryPalette.rule)
            HStack(spacing: 7) {
                LibraryInput(placeholder: VL("新标签名称"), text: $newName, icon: "tag")
                    .font(.system(size: 12))
                    .frame(minWidth: 92, idealWidth: 144, maxWidth: 158)
                    .accessibilityIdentifier("tag-add-field")
                    .onSubmit { addTag() }
                Button { addTag() } label: { LibraryActionLabel(title: VL("添加"), icon: "plus") }
                    .buttonStyle(LibraryButtonStyle(emphasis: .primary))
                    .fixedSize()
                    .disabled(!canAdd)
                    .help(VL("添加标签到当前素材库"))
                    .accessibilityLabel(VL("添加标签"))
                    .accessibilityIdentifier("tag-add-button")
                Spacer(minLength: 8)
                transferButtons
            }
            .controlSize(.small)
            if !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if duplicate(newName) {
                    Text(VL("该标签已存在。")).font(.caption).foregroundStyle(.secondary)
                } else if !validLabel(newName) {
                    Text(VL("标签最多 80 个字符，不能包含换行或控制字符。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(LibraryPalette.rule).allowsHitTesting(false))
    }

    private var sourcePicker: some View {
        HStack(spacing: 6) {
            Text(VL("素材库")).font(.callout.weight(.medium)).fixedSize()
            Picker(VL("当前素材库"), selection: Binding(get: { source }, set: { chosenSource = $0 })) {
                if store.registeredSources.isEmpty { Text(VL("请选择素材库")).tag(Optional<Int>.none) }
                ForEach(store.registeredSources) { folder in
                    Text(folder.name).tag(Optional(folder.id))
                }
            }
            .labelsHidden().frame(minWidth: 120, maxWidth: 240)
            .disabled(store.savingMark)
        }
    }

    private var transferButtons: some View {
        HStack(spacing: 6) {
            Button { importTags() } label: { LibraryActionLabel(title: VL("导入…"), icon: "file-import") }
                .disabled(source == nil || store.savingMark)
                .help(VL("导入标签 JSON，跳过已有标签"))
                .accessibilityLabel(VL("导入标签"))
                .accessibilityIdentifier("tag-import-button")
            Button { exportTags() } label: {
                LibraryActionLabel(title: selectedTags.isEmpty ? VL("导出…") : VL("导出选中…"), icon: "file-export")
            }
                .disabled(!tagsReady || store.tags.isEmpty || store.savingMark)
                .help(selectedTags.isEmpty ? VL("导出当前素材库的全部标签") : VL("导出选中的 \(selectedTags.count) 个标签"))
                .accessibilityLabel(selectedTags.isEmpty ? VL("导出标签") : VL("导出选中标签"))
                .accessibilityIdentifier("tag-export-button")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var copyControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(VL("已选择 \(selectedTags.count) 个")).font(.caption).foregroundStyle(.secondary)
                Divider().frame(height: 20)
                Text(VL("复制到素材库")).font(.caption.weight(.medium)).fixedSize()
                destinationPicker
                copyButton
                Spacer(minLength: 0)
            }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) {
                Text(VL("已选择 \(selectedTags.count) 个 · 复制到素材库")).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) { destinationPicker; copyButton }
            }
        }
    }

    private var destinationPicker: some View {
        Picker(VL("复制到"), selection: $destination) {
            Text(VL("选择目标素材库")).tag(Optional<Int>.none)
            ForEach(store.registeredSources.filter { $0.id != source }) { folder in
                Text(folder.name).tag(Optional(folder.id))
            }
        }
        .labelsHidden().frame(minWidth: 100, maxWidth: 220).disabled(source == nil || store.savingMark)
    }

    private var copyButton: some View {
        Button {
            if let source, let destination { store.copyTags(from: source, to: destination, labels: Array(selectedTags)) }
        } label: {
            LibraryActionLabel(title: selectedTags.isEmpty ? VL("复制全部标签") : VL("复制选中（\(selectedTags.count)）"), icon: "copy")
        }
        .buttonStyle(LibraryButtonStyle(emphasis: .primary))
        .disabled(!tagsReady || destination == nil || source == destination || store.tags.isEmpty || store.savingMark)
    }

    private var canAdd: Bool {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        return tagsReady
            && validLabel(name) && !duplicate(name) && !store.savingMark
    }

    private func addTag() {
        if canAdd, let source { store.saveTag(newName, source: source) }
    }

    private var tagList: some View {
        Group {
            if let error = store.tagLoadError, let source, store.tagsSource == source {
                VStack(alignment: .leading, spacing: 6) {
                    Text(VL("无法读取标签库")).font(.callout.weight(.semibold))
                    Text(VLStatus(error)).font(.caption).foregroundStyle(.secondary)
                    Button(VL("重试")) { store.setTagLibrarySource(source) }.buttonStyle(.link)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            } else if visibleTags.isEmpty {
                Text(store.loadingTags ? VL("正在读取标签…") : source == nil ? VL("请先添加素材库。") : sourceTags.isEmpty ? VL("当前素材库还没有标签，可在上方添加。") : VL("没有找到匹配的标签。"))
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            } else {
                LazyVGrid(columns: tagColumns, alignment: .leading, spacing: 6) {
                    ForEach(visibleTags, id: \.self) { tag in tagCell(tag) }
                }
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityIdentifier("tag-library-grid")
    }

    private func tagCell(_ tag: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                tagToggle(tag).frame(minWidth: 98, idealWidth: 98, maxWidth: .infinity)
                tagActions(tag)
            }
            VStack(alignment: .leading, spacing: 1) {
                tagToggle(tag)
                tagActions(tag).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.vertical, 3)
        }
        .padding(.leading, 6).padding(.trailing, 2).frame(minHeight: 34)
        .modifier(TagCellSurface(selected: selectedTags.contains(tag)))
    }

    private func tagToggle(_ tag: String) -> some View {
        let count = (store.tagMarkCounts[tag] ?? 0).formatted()
        return Toggle(isOn: Binding(
            get: { selectedTags.contains(tag) },
            set: { if $0 { selectedTags.insert(tag) } else { selectedTags.remove(tag) } })) {
                HStack(spacing: 1) {
                    Text(tag).lineLimit(1).truncationMode(.tail)
                    Text("（\(count)）").foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
            }
            .toggleStyle(.checkbox)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(VL("\(tag) · \(count) 处已标记画面"))
            .accessibilityLabel(VL("\(tag)，\(count) 处已标记画面"))
            .disabled(store.savingMark)
            .controlSize(.small)
    }

    private func tagActions(_ tag: String) -> some View {
        HStack(spacing: 2) {
            Button {
                replacement = tag
                editingName = tag
            } label: {
                Tabler(name: "edit", size: 14)
                    .foregroundStyle(LibraryPalette.accent)
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverRowBackground(cornerRadius: 5, enabled: !store.savingMark)
            .disabled(store.savingMark)
            .help(VL("修改标签 \(tag)"))
            .accessibilityLabel(VL("修改标签 \(tag)"))
            Button {
                if let source { deletion = TagDeletion(source: source, name: tag) }
            } label: {
                Tabler(name: "trash", size: 14)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverRowBackground(cornerRadius: 5, enabled: !store.savingMark)
            .disabled(store.savingMark)
            .help(VL("删除标签 \(tag)"))
            .accessibilityLabel(VL("删除标签 \(tag)"))
        }
    }

    private func renameEditor(_ tag: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(VL("修改标签：\(tag)")).font(.caption.weight(.medium)).lineLimit(1).help(tag)
            HStack(spacing: 8) {
                LibraryInput(placeholder: VL("标签名称"), text: $replacement, icon: "tag")
                    .onSubmit { rename(tag) }
                Button { rename(tag) } label: { LibraryActionLabel(title: VL("保存修改"), icon: "check") }
                    .buttonStyle(LibraryButtonStyle(emphasis: .primary)).disabled(!canRename(tag))
                Button(VL("取消")) { editingName = nil; replacement = "" }
                    .disabled(store.savingMark)
            }
            if duplicate(replacement, excluding: tag) {
                Text(VL("该名称已存在。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !validLabel(replacement) {
                Text(VL("标签最多 80 个字符，不能包含换行或控制字符。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(LibraryPalette.accent.opacity(0.35)).allowsHitTesting(false))
    }

    private func canRename(_ old: String) -> Bool {
        let value = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        return tagsReady && validLabel(value) && value != old && !duplicate(value, excluding: old) && !store.savingMark
    }

    private func rename(_ old: String) {
        if canRename(old), let source { store.saveTag(replacement, source: source, replacing: old) }
    }

    private func exportTags() {
        let tags = selectedTags.isEmpty ? sourceTags : sourceTags.filter { selectedTags.contains($0) }
        guard tagsReady, !tags.isEmpty, !store.savingMark else { return }
        let panel=NSSavePanel()
        panel.allowedContentTypes=[.json]
        panel.nameFieldStringValue=VL("VideoLocator-标签.json")
        panel.message=VL("只导出当前素材库的标签名称，不包含视频或时间标记。")
        guard panel.runModal() == .OK, let url=panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(TagArchive(tags: tags)).write(to: url, options: .atomic)
        } catch { store.errorMessage="导出标签失败：\(error.localizedDescription)" }
    }

    private func importTags() {
        guard let source else { return }
        let panel=NSOpenPanel()
        panel.allowedContentTypes=[.json]
        panel.canChooseFiles=true
        panel.canChooseDirectories=false
        panel.allowsMultipleSelection=false
        panel.prompt=VL("导入")
        panel.message=VL("选择 Video Locator 导出的标签 JSON。已有标签会保留并跳过。")
        guard panel.runModal() == .OK, let url=panel.url else { return }
        store.importTags(from:url,to:source)
    }
}

/// Selected tags keep their accent fill; unselected tags pick up the shared
/// hover fill so pointer movement stays local to the cell under it.
private struct TagCellSurface: ViewModifier {
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        content
            .background(selected ? LibraryPalette.accentFill
                        : (hovering ? LibraryPalette.hoverFill : LibraryPalette.surface), in: shape)
            .overlay(shape.strokeBorder(selected ? LibraryPalette.accent
                                              : (hovering ? LibraryPalette.accent.opacity(0.35) : LibraryPalette.rule))
                .allowsHitTesting(false))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}
