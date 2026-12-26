import AppKit
import SwiftUI

enum LibraryAboutLinks {
    static let source = URL(string: "https://github.com/ixiehao/VideoLocator")!
    static let feedback = source.appendingPathComponent("issues/new/choose")
    static let developer = URL(string: "https://github.com/ixiehao")!

    static func website(for language: LibraryLanguage) -> URL {
        let home = URL(string: "https://ixiehao.github.io/VideoLocator/")!
        return switch language {
        case .simplified: home.appendingPathComponent("zh", isDirectory: true)
        case .japanese: home.appendingPathComponent("ja", isDirectory: true)
        case .english, .traditional: home
        }
    }
}

struct LibraryAboutView: View {
    let language: LibraryLanguage
    @State private var copied = false
    @State private var showingLicenses = false

    var body: some View {
        VStack(spacing: 15) {
            VStack(spacing: 6) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                Text(LibraryAppMetadata.name)
                    .font(.system(size: 24, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let version = LibraryAppMetadata.aboutVersion {
                    versionRow(version)
                }
            }

            Text(language.text("免费开源的视频画面检索与时间点标记工具。"))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 15) {
                Link(language.text("官网"), destination: LibraryAboutLinks.website(for: language))
                Link(language.text("源代码"), destination: LibraryAboutLinks.source)
                Link(language.text("报告问题"), destination: LibraryAboutLinks.feedback)
            }

            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text(language.text("开发者"))
                        .foregroundStyle(.secondary)
                    Link("ixiehao", destination: LibraryAboutLinks.developer)
                }
                Button(language.text("许可与致谢")) { showingLicenses = true }
                    .buttonStyle(.link)
            }
        }
        .font(.callout)
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(width: 380)
        .background(AboutWindowTitle(title: language.text("关于 \(LibraryAppMetadata.name)")))
        .sheet(isPresented: $showingLicenses) { LibraryAboutLicensesView(language: language) }
    }

    private func versionRow(_ version: String) -> some View {
        let build = LibraryAppMetadata.build
        return HStack(spacing: 8) {
            Text(LibraryAppMetadata.versionLine(version, build: build, language: language))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Button(language.text(copied ? "版本已复制" : "复制版本")) {
                let value = LibraryAppMetadata.versionClipboardText(name: LibraryAppMetadata.name,
                                                                    version: version, build: build)
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                copied = pasteboard.setString(value, forType: .string)
            }
            .controlSize(.small)
            .accessibilityLabel(language.text("复制版本"))
            .accessibilityValue(copied ? language.text("版本已复制") : "")
        }
        .task(id: copied) {
            if copied, (try? await Task.sleep(for: .seconds(2))) != nil {
                copied = false
            }
        }
    }
}

private struct LibraryAboutLicensesView: View {
    let language: LibraryLanguage
    @Environment(\.dismiss) private var dismiss
    @State private var document: LicenseDocument?

    private struct LicenseDocument {
        let title: String
        let text: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(document?.title ?? language.text("许可与致谢"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            if let document {
                ScrollView {
                    Text(verbatim: document.text)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 235)
            } else {
                license(LibraryAppMetadata.name, label: "MIT", resource: "VideoLocator-LICENSE.txt")
                license("NextFramePlayerKit", label: "MIT", resource: "NextFramePlayerKit-LICENSE.txt")
                license("MediaPlayback", label: "MIT", resource: "MediaPlayback-LICENSE.txt")
                license("Tabler Icons", label: "MIT", resource: "Tabler/LICENSE.txt")
                license("SigLIP 2", label: language.text("组件许可声明"), resource: "SemanticModel/NOTICE.md")
                license("Qwen3-VL / MLX", label: language.text("组件许可声明"), resource: "ActionModel/NOTICE.md")
                Text(language.text("选装模型和推理库的许可随各自组件提供。"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                if document != nil {
                    Button(language.text("返回许可列表")) { document = nil }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button(language.text("关闭")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .font(.callout)
        .padding(20)
        .frame(width: 370)
    }

    private func license(_ title: String, label: String, resource: String) -> some View {
        let url = Bundle.main.resourceURL?.appendingPathComponent(resource)
        let text = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return HStack {
            Text(title)
            Spacer()
            if let text {
                Button(label) { document = LicenseDocument(title: title, text: text) }
                    .buttonStyle(.link)
                    .accessibilityLabel("\(title) · \(label)")
            } else {
                Text(label).foregroundStyle(.secondary)
            }
        }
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
