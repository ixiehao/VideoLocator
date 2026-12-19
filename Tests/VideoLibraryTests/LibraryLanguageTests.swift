import XCTest
@testable import VideoLibrary

final class LibraryLanguageTests: XCTestCase {
    func testAboutVersionFollowsTheAppLanguage() {
        let expected: [LibraryLanguage: String] = [
            .english: "Version 0.3.68 (Build 71)",
            .simplified: "版本 0.3.68（构建 71）",
            .traditional: "版本 0.3.68（組建 71）",
            .japanese: "バージョン 0.3.68（ビルド 71）",
        ]
        for (language, line) in expected {
            XCTAssertEqual(LibraryAppMetadata.versionLine("0.3.68", build: "71", language: language), line)
        }
        XCTAssertEqual(LibraryAppMetadata.versionLine("71", build: "71", language: .japanese), "バージョン 71")
        XCTAssertEqual(LibraryAppMetadata.versionLine("71", build: nil, language: .english), "Version 71")
    }

    func testAboutVersionCopiesOnlyTheProductVersionAndDistinctBuild() {
        XCTAssertEqual(LibraryAppMetadata.versionClipboardText(name: "Video Locator", version: "0.3.95", build: "98"),
                       "Video Locator 0.3.95 (98)")
        XCTAssertEqual(LibraryAppMetadata.versionClipboardText(name: "Video Locator", version: "0.3.95", build: "0.3.95"),
                       "Video Locator 0.3.95")
        XCTAssertEqual(LibraryAppMetadata.versionClipboardText(name: "Video Locator", version: "0.3.95", build: nil),
                       "Video Locator 0.3.95")
    }

    func testAboutUsesOfficialWebsiteLocalesAndSupportLinks() {
        let home = "https://ixiehao.github.io/VideoLocator/"
        XCTAssertEqual(LibraryAboutLinks.website(for: .english).absoluteString, home)
        XCTAssertEqual(LibraryAboutLinks.website(for: .simplified).absoluteString, home + "zh/")
        XCTAssertEqual(LibraryAboutLinks.website(for: .traditional).absoluteString, home)
        XCTAssertEqual(LibraryAboutLinks.website(for: .japanese).absoluteString, home + "ja/")
        XCTAssertEqual(LibraryAboutLinks.source.absoluteString, "https://github.com/ixiehao/VideoLocator")
        XCTAssertEqual(LibraryAboutLinks.feedback.absoluteString, "https://github.com/ixiehao/VideoLocator/issues/new/choose")
        XCTAssertEqual(LibraryAboutLinks.developer.absoluteString, "https://github.com/ixiehao")
    }

    func testAllShippedLanguagesHaveSameKeysAndPlaceholders() throws {
        let source = try XCTUnwrap(LibraryLanguage.translations[.simplified])
        XCTAssertGreaterThan(source.count, 500)
        let expression = try NSRegularExpression(pattern: #"\{[0-9]+\}"#)
        func tokens(_ text: String) -> [String] {
            let source = text as NSString
            return expression.matches(in: text, range: NSRange(location: 0, length: source.length))
                .map { source.substring(with: $0.range) }.sorted()
        }
        for language in LibraryLanguage.allCases {
            let strings = try XCTUnwrap(LibraryLanguage.translations[language])
            XCTAssertEqual(Set(source.keys), Set(strings.keys))
            for (key, value) in strings {
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key)
                XCTAssertEqual(tokens(key), tokens(value), key)
            }
        }
    }

    func testSystemMatchingAndPersistentOverride() throws {
        XCTAssertEqual(LibraryLanguage.resolve("system", preferred: ["de-DE", "zh_HK", "en-US"]), .traditional)
        XCTAssertEqual(LibraryLanguage.resolve("system", preferred: ["zh-Hans-HK"]), .simplified)
        XCTAssertEqual(LibraryLanguage.resolve("system", preferred: ["es", "ja-JP"]), .japanese)
        XCTAssertEqual(LibraryLanguage.resolve("system", preferred: ["de", "es"]), .english)
        XCTAssertEqual(LibraryLanguage.resolve("en", preferred: ["zh-Hant"]), .english)
        let suite = "VideoLocatorLanguageTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localizer = LibraryLocalization(defaults: defaults)
        XCTAssertEqual(localizer.selection, LibraryLanguage.system)
        localizer.select("zh-Hant")
        XCTAssertEqual(LibraryLocalization(defaults: defaults).language, .traditional)
        localizer.select(LibraryLanguage.system)
        XCTAssertEqual(LibraryLocalization(defaults: defaults).selection, LibraryLanguage.system)
    }

    func testTypedAndReceivedMessagesTranslateWithoutChangingFileNames() {
        let filename = "素材库 {2}.mp4"
        XCTAssertEqual(LibraryLanguage.english.text("正在扫描 \(filename)…"), "Scanning \(filename)…")
        XCTAssertEqual(LibraryLanguage.english.received("正在扫描 素材库…"), "Scanning 素材库…")
        XCTAssertEqual(LibraryLanguage.traditional.received("已索引 10 个视频 · 复用 8 个"),
                       "已索引 10 個影片 · 複用 8 個")
        XCTAssertEqual(LibraryLanguage.english.received("无法读取应用返回的数据（字段 device）。"),
                       "Couldn’t read the application response (field: device).")
        XCTAssertEqual(LibraryLanguage.english.received("各素材库文件夹 / VideoLocator.catalog.sqlite3"),
                       "Each library folder / VideoLocator.catalog.sqlite3")
        XCTAssertEqual(LibraryLanguage.japanese.text("语言"), "言語")
        XCTAssertEqual(LibraryLanguage.japanese.received("正在扫描 素材库…"), "素材库 をスキャン中…")
    }
}
