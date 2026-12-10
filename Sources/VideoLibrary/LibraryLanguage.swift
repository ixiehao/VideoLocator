import Foundation
import Observation

enum LibraryLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case simplified = "zh-Hans"
    case traditional = "zh-Hant"
    case japanese = "ja"

    static let system = "system"
    static let preferenceKey = "interfaceLanguage"

    var id: String { rawValue }
    var locale: Locale { Locale(identifier: rawValue) }

    var nativeName: String {
        switch self {
        case .english: "English"
        case .simplified: "简体中文"
        case .traditional: "繁體中文"
        case .japanese: "日本語"
        }
    }

    static func resolve(_ selection: String, preferred: [String]) -> Self {
        if let explicit = Self(rawValue: selection) { return explicit }
        for identifier in preferred {
            let pieces = identifier.lowercased().split { $0 == "-" || $0 == "_" }
            switch pieces.first {
            case "en": return .english
            case "ja": return .japanese
            case "zh":
                if pieces.contains("hant") { return .traditional }
                if pieces.contains("hans") { return .simplified }
                return pieces.dropFirst().contains { ["tw", "hk", "mo"].contains($0) } ? .traditional : .simplified
            default: continue
            }
        }
        return .english
    }

    private static let root: URL = {
        let installed = Bundle.main.resourceURL?.appendingPathComponent("Localization", isDirectory: true)
        if let installed, FileManager.default.fileExists(atPath: installed.path) { return installed }
        return Bundle.module.resourceURL!.appendingPathComponent("Localization", isDirectory: true)
    }()

    static let translations: [Self: [String: String]] = Dictionary(uniqueKeysWithValues: allCases.map { language in
        let path = root.appendingPathComponent(language.rawValue + ".lproj").appendingPathComponent("Localizable.strings")
        let dictionary = (try? Data(contentsOf: path)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) as? [String: String]
        }
        return (language, dictionary ?? [:])
    })

    private static let tokens = try! NSRegularExpression(pattern: #"\{([1-9][0-9]*)\}"#)

    func text(_ message: LibraryMessage) -> String {
        let format = Self.translations[self]?[message.key] ?? message.key
        return Self.substitute(format, arguments: message.arguments)
    }

    private static func substitute(_ format: String, arguments: [String]) -> String {
        if arguments.isEmpty { return format }
        let buffer = NSMutableString(string: format)
        let original = format as NSString
        for token in tokens.matches(in: format, range: NSRange(location: 0, length: original.length)).reversed() {
            if let number = Int(original.substring(with: token.range(at: 1))), arguments.indices.contains(number - 1) {
                buffer.replaceCharacters(in: token.range, with: arguments[number - 1])
            }
        }
        return buffer as String
    }

    private struct StatusPattern {
        let key: String
        let rule: NSRegularExpression
    }

    // Native and optional Python tools report plain text. Match known messages
    // at the display boundary so pending statuses and errors refresh in place.
    private static let statusPatterns: [StatusPattern] = (translations[.simplified] ?? [:]).keys
        .filter { $0.contains("{1}") && (!$0.hasPrefix("{") || $0.count > 16) }
        .sorted { $0.count > $1.count }
        .compactMap { key in
            let template = key as NSString
            let fragments = tokens.matches(in: key, range: NSRange(location: 0, length: template.length))
            var offset = 0
            var pattern = "\\A"
            for fragment in fragments {
                let literal = template.substring(with: NSRange(location: offset, length: fragment.range.location - offset))
                pattern += NSRegularExpression.escapedPattern(for: literal) + "(.*?)"
                offset = NSMaxRange(fragment.range)
            }
            pattern += NSRegularExpression.escapedPattern(for: template.substring(from: offset)) + "\\z"
            guard let rule = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) else { return nil }
            return StatusPattern(key: key, rule: rule)
        }

    func received(_ value: String, nesting: Int = 0) -> String {
        if self == .simplified || value.isEmpty { return value }
        if let exact = Self.translations[self]?[value] { return exact }
        if nesting < 2 {
            let source = value as NSString
            for pattern in Self.statusPatterns {
                guard let match = pattern.rule.firstMatch(in: value, range: NSRange(location: 0, length: source.length)) else { continue }
                var args = (1..<match.numberOfRanges).map { source.substring(with: match.range(at: $0)) }
                // Only these placeholders contain another status or diagnostic.
                if pattern.key.hasPrefix("扫描完成 ·") || pattern.key.hasPrefix("无法读取应用返回的数据") ||
                    pattern.key.hasPrefix("标记保存失败 ·") || pattern.key.hasPrefix("影片已移到废纸篓。") {
                    if let last = args.indices.last { args[last] = received(args[last], nesting: nesting + 1) }
                }
                return text(LibraryMessage(key: pattern.key, arguments: args))
            }
        }
        if value.contains("\n") {
            return value.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                Self.translations[self]?[String(line)] ?? String(line)
            }.joined(separator: "\n")
        }
        return value
    }
}

struct LibraryMessage: ExpressibleByStringInterpolation {
    let key: String
    let arguments: [String]

    init(key: String, arguments: [String] = []) {
        self.key = key
        self.arguments = arguments
    }

    init(stringLiteral value: String) { self.init(key: value) }
    init(stringInterpolation: StringInterpolation) {
        self.init(key: stringInterpolation.key, arguments: stringInterpolation.arguments)
    }

    struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var arguments: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            arguments.reserveCapacity(interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) { key += literal }
        mutating func appendInterpolation<T>(_ value: T) {
            arguments.append(String(describing: value))
            key += "{\(arguments.count)}"
        }
    }
}

@Observable
final class LibraryLocalization {
    static let shared = LibraryLocalization()
    private let defaults: UserDefaults
    private(set) var selection: String
    private(set) var language: LibraryLanguage

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: LibraryLanguage.preferenceKey)
        let choice = stored.flatMap(LibraryLanguage.init(rawValue:))?.rawValue ?? LibraryLanguage.system
        selection = choice
        language = LibraryLanguage.resolve(choice, preferred: Locale.preferredLanguages)
    }

    func select(_ choice: String) {
        guard choice == LibraryLanguage.system || LibraryLanguage(rawValue: choice) != nil else { return }
        selection = choice
        defaults.set(choice, forKey: LibraryLanguage.preferenceKey)
        refreshSystemLanguage()
    }

    func refreshSystemLanguage() {
        let resolved = LibraryLanguage.resolve(selection, preferred: Locale.preferredLanguages)
        if resolved != language { language = resolved }
    }
}

func VL(_ message: LibraryMessage) -> String { LibraryLocalization.shared.language.text(message) }
func VLStatus(_ value: String) -> String { LibraryLocalization.shared.language.received(value) }
