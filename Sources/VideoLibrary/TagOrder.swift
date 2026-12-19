import Foundation

enum TagOrder {
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let keys: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }()

    static func sorted(_ names: some Sequence<String>) -> [String] {
        names.sorted(by: precedes)
    }

    static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        let left = key(lhs), right = key(rhs)
        if left != right { return left < right }
        // Homophones and case variants have the same alphabetical key.
        return lhs < rhs
    }

    private static func key(_ name: String) -> String {
        if let value = keys.object(forKey: name as NSString) { return value as String }
        let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        let value = latin.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: locale)
            .filter { !$0.isWhitespace }
        keys.setObject(value as NSString, forKey: name as NSString)
        return value
    }
}
