import Foundation

struct LibraryFileSort: Equatable {
    enum Field: String, CaseIterable {
        case name, modified, size, folder

        var title: LibraryMessage {
            switch self {
            case .name: "名称"
            case .modified: "修改时间"
            case .size: "文件大小"
            case .folder: "所在文件夹"
            }
        }

        var defaultsToDescending: Bool { self == .modified || self == .size }
    }

    let field: Field
    let descending: Bool

    init(field: Field = .name, descending: Bool? = nil) {
        self.field = field
        self.descending = descending ?? field.defaultsToDescending
    }

    var arguments: [String] {
        ["--sort", field.rawValue] + (descending ? ["--descending"] : [])
    }

    // Apply the same ordering to the temporary rows shown during discovery.
    func precedes(_ lhs: Video, _ rhs: Video) -> Bool {
        let primary: ComparisonResult
        switch field {
        case .name: primary = lhs.name.localizedStandardCompare(rhs.name)
        case .modified: primary = compare(lhs.modifiedNs, rhs.modifiedNs)
        case .size: primary = compare(lhs.sizeBytes, rhs.sizeBytes)
        case .folder:
            primary = (lhs.relativePath as NSString).deletingLastPathComponent.localizedStandardCompare(
                (rhs.relativePath as NSString).deletingLastPathComponent
            )
        }
        if primary != .orderedSame { return primary == (descending ? .orderedDescending : .orderedAscending) }
        if field != .name {
            let name = lhs.name.localizedStandardCompare(rhs.name)
            if name != .orderedSame { return name == .orderedAscending }
        }
        return lhs.relativePath.utf8.lexicographicallyPrecedes(rhs.relativePath.utf8)
    }

    private func compare(_ lhs: Int64, _ rhs: Int64) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }
}
