import Darwin
import Foundation
import os

struct MountedDirectoryListing {
    // Directory links, file creation and rename change these stamps. A child
    // may change independently, so the walker still checks every child.
    let inode: UInt64
    let modified: timespec
    let changed: timespec
    let children: [String]
    let hasIndexes: Bool

    func matches(_ info: stat, device: dev_t) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_dev == device && inode == info.st_ino
            && modified.tv_sec == info.st_mtimespec.tv_sec && modified.tv_nsec == info.st_mtimespec.tv_nsec
            && changed.tv_sec == info.st_ctimespec.tv_sec && changed.tv_nsec == info.st_ctimespec.tv_nsec
    }
}

extension NativeCatalog {
    // The suffix is relative to the volume, including the case of a library
    // registered at its root. A different folder on the disk is a manual move.
    func volumeLocation(_ path: String) -> (mount: String, suffix: String)? {
        let prefix = volumeDirectory + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let components = path.dropFirst(prefix.count).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let mount = components.first, !mount.isEmpty, mount != ".", mount != ".." else { return nil }
        return (prefix + mount, components.count == 2 ? "/" + components[1] : "")
    }

    func reconnectMountedLibraries(check: () throws -> Void) throws -> [Int64] {
        let registrations = try entries()
        let external = registrations.filter { volumeLocation($0.root) != nil }
        guard !external.isEmpty else { return [] }
        let mounts = Set(mountedPaths().filter { volumeLocation($0)?.mount == $0 })
        guard !mounts.isEmpty else { return [] }
        let registeredPaths = Set(registrations.map(\.root))
        let repeatedIdentities = Dictionary(grouping: registrations, by: \.libraryID)
        var changes: [(previous: LibraryRegistration, current: LibraryRegistration)] = []

        func belongsToMount(_ library: String, _ mount: String) -> Bool {
            var disk = stat(), folder = stat()
            return lstat(mount, &disk) == 0 && lstat(library, &folder) == 0
                && disk.st_mode & S_IFMT == S_IFDIR && folder.st_mode & S_IFMT == S_IFDIR
                && disk.st_dev == folder.st_dev
        }

        for entry in external {
            try check()
            guard let old = volumeLocation(entry.root), repeatedIdentities[entry.libraryID]?.count == 1 else { continue }
            // Check only the previously registered relative path on each mounted
            // volume. A reconnect never enumerates media or discovers new libraries.
            let alternatives = mounts.subtracting([old.mount]).filter {
                belongsToMount($0 + old.suffix, $0)
            }
            guard !alternatives.isEmpty else { continue }
            if mounts.contains(old.mount), belongsToMount(entry.root, old.mount),
               (try? openLibrary(entry)) != nil { continue }

            let matching = try alternatives.compactMap { mount -> LibraryRegistration? in
                try check()
                var candidate = entry
                candidate.root = mount + old.suffix
                return (try? openLibrary(candidate)) == nil ? nil : candidate
            }
            if matching.count == 1, let candidate = matching.first, !registeredPaths.contains(candidate.root) {
                changes.append((entry, candidate))
            }
        }

        guard !changes.isEmpty else { return [] }
        return try writer {
            var latest = try entries()
            var paths = Set(latest.map(\.root))
            var rebound: [Int64] = []
            for (previous, current) in changes {
                try check()
                guard let index = latest.firstIndex(where: {
                    $0.id == previous.id && $0.libraryID == previous.libraryID && $0.root == previous.root
                }), !paths.contains(current.root),
                    let mount = volumeLocation(current.root)?.mount,
                    belongsToMount(current.root, mount),
                    (try? openLibrary(previous)) == nil, (try? openLibrary(current)) != nil else { continue }
                paths.remove(previous.root)
                paths.insert(current.root)
                latest[index] = current
                rebound.append(current.id)
            }
            guard !rebound.isEmpty else { return [] }
            try writeEntries(latest)
            for id in rebound { forgetSummary(id) }
            return rebound
        }
    }

    func discoverMountedLibraries(check: () throws -> Void) throws -> [Int64] {
        let started = ProcessInfo.processInfo.systemUptime
        let registered = try entries()
        let registeredPaths = Set(registered.map(\.root))
        let hiddenIdentities = try hiddenLibraries()
        let registrationsByIdentity = Dictionary(grouping: registered) { UUID(uuidString: $0.libraryID) }
        let knownIdentities = hiddenIdentities.union(registered.compactMap { UUID(uuidString: $0.libraryID) })
        let mounts = Set(mountedPaths()).filter { volumeLocation($0)?.mount == $0 }
        var inspectedMounts: [String: stat] = [:]
        var candidates: [UUID: [LibraryRegistration]] = [:]
        for mount in mounts.sorted() {
            try check()
            var disk = statfs(), info = stat()
            guard statfs(mount, &disk) == 0, disk.f_flags & UInt32(MNT_LOCAL) != 0,
                  lstat(mount, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            inspectedMounts[mount] = info
            try diskReads.discovering(on: info.st_dev) {
                let key = observationVolume(mount)?.key
                let directories = try findPortableDirectories(on: mount, device: info.st_dev, key: key, check: check)
                    .filter { !registeredPaths.contains($0) }
                guard !directories.isEmpty else { return }
                let moved = Set(registrationsByIdentity.compactMap { uuid, entries -> UUID? in
                    guard let uuid, !hiddenIdentities.contains(uuid), entries.count == 1, let entry = entries.first,
                          volumeLocation(entry.root)?.mount == mount,
                          Self.catalogFilesAreAbsent(at: entry.root) else { return nil }
                    return uuid
                })
                // List directories in a single pass, then open the index pairs.
                for root in directories {
                    try diskReads.wait(on: info.st_dev, checking: check)
                    guard let candidate = try? inspectPortableLibrary(at: root, excluding: knownIdentities, reattaching: moved),
                          let uuid = UUID(uuidString: candidate.libraryID) else { continue }
                    candidates[uuid, default: []].append(candidate)
                }
            }
        }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        Logger(subsystem: "local.videolibrary.prototype", category: "mounted-libraries")
            .info("Discovery metadata ms=\(elapsed, privacy: .public) candidates=\(candidates.count, privacy: .public)")
        let unique = candidates.values.compactMap { group -> LibraryRegistration? in
            group.count == 1 ? group.first : nil
        }
            .sorted { $0.root < $1.root }
        guard !unique.isEmpty else { return [] }
        return try withLock("storage.lock", shared: true) {
            try writer {
                // A physical volume can disappear or be replaced at the same
                // mount path while discovery waits to write the registry.
                let confirmedMounts = Set(mountedPaths()).filter { mount in
                    var current = stat()
                    guard let inspected = inspectedMounts[mount], lstat(mount, &current) == 0 else { return false }
                    return current.st_mode & S_IFMT == S_IFDIR
                        && current.st_dev == inspected.st_dev && current.st_ino == inspected.st_ino
                }
                var entries = try entries()
                let hidden = try hiddenLibraries()
                var ids = Set(entries.map(\.id)), paths = Set(entries.map(\.root))
                var identities = Set(entries.compactMap { UUID(uuidString: $0.libraryID) })
                var added: [Int64] = []
                for candidate in unique {
                    try check()
                    guard let uuid = UUID(uuidString: candidate.libraryID), !hidden.contains(uuid),
                          !paths.contains(candidate.root),
                          let mount = volumeLocation(candidate.root)?.mount, confirmedMounts.contains(mount) else { continue }
                    if identities.contains(uuid) {
                        let matches = entries.indices.filter { UUID(uuidString: entries[$0].libraryID) == uuid }
                        guard matches.count == 1, let index = matches.first,
                              registrationsByIdentity[uuid]?.first?.root == entries[index].root,
                              volumeLocation(entries[index].root)?.mount == mount,
                              Self.catalogFilesAreAbsent(at: entries[index].root) else { continue }
                        var relocated = entries[index]
                        relocated.root = candidate.root
                        guard (try? openLibrary(relocated, relocate: true)) != nil else { continue }
                        paths.remove(entries[index].root)
                        paths.insert(relocated.root)
                        entries[index] = relocated
                        forgetSummary(relocated.id)
                        added.append(relocated.id)
                        continue
                    }
                    let entry = newRegistration(root: candidate.root, identity: candidate.libraryID, excluding: ids)
                    paths.insert(entry.root)
                    identities.insert(uuid)
                    ids.insert(entry.id)
                    entries.append(entry)
                    added.append(entry.id)
                }
                if !added.isEmpty { try writeEntries(entries) }
                return added
            }
        }
    }

    // Only folders with both index names reach SQLite.
    private func findPortableDirectories(on mount: String, device: dev_t, key: String?,
                                         check: () throws -> Void) throws -> [String] {
        let previous = key.map { directoryListings(for: $0) } ?? [:]
        var current: [String: MountedDirectoryListing] = [:]
        var folders = [""], candidates: [String] = []
        var visited = 0, reused = 0
        while !folders.isEmpty {
            try diskReads.wait(on: device, checking: check)
            let batch = Array(folders.suffix(previous.isEmpty ? 1 : 24).reversed())
            folders.removeLast(batch.count)
            let cached = reusableDirectoryListings(batch, on: mount, device: device, previous: previous)
            for relative in batch {
                try diskReads.wait(on: device, checking: check)
                let folder = mount + (relative.isEmpty ? "" : "/" + relative)
                guard let listing = try cached[relative] ?? portableDirectoryListing(folder, device: device, check: check)
                else { continue }
                visited += 1
                if cached[relative] != nil { reused += 1 }
                if key != nil && current.count < 20_000 { current[relative] = listing }
                if listing.hasIndexes { candidates.append(folder) }
                let prefix = relative.isEmpty ? "" : relative + "/"
                folders.append(contentsOf: listing.children.reversed().map { prefix + $0 })
            }
        }
        if let key { rememberDirectoryListings(current, for: key) }
        Logger(subsystem: "local.videolibrary.prototype", category: "mounted-libraries")
            .info("Directory walk visited=\(visited, privacy: .public) cached=\(reused, privacy: .public)")
        return candidates
    }

    private func reusableDirectoryListings(_ paths: [String], on mount: String, device: dev_t,
                                           previous: [String: MountedDirectoryListing]) -> [String: MountedDirectoryListing] {
        let candidates = paths.compactMap { relative in previous[relative].map { (relative, $0) } }
        let workers = min(4, candidates.count)
        guard workers > 0 else { return [:] }
        // Overlap small metadata requests to the driver. Enumeration of new
        // or changed directories stays sequential and remains cancellable.
        let confirmed = OSAllocatedUnfairLock(initialState: [(String, MountedDirectoryListing)]())
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            var matched: [(String, MountedDirectoryListing)] = []
            for index in stride(from: worker, to: candidates.count, by: workers) {
                let (relative, listing) = candidates[index]
                let folder = mount + (relative.isEmpty ? "" : "/" + relative)
                var info = stat()
                if lstat(folder, &info) == 0, listing.matches(info, device: device) {
                    matched.append((relative, listing))
                }
            }
            confirmed.withLock { [matched] in $0.append(contentsOf: matched) }
        }
        return confirmed.withLock { Dictionary($0, uniquingKeysWith: { first, _ in first }) }
    }

    private func portableDirectoryListing(_ folder: String, device: dev_t,
                                          check: () throws -> Void) throws -> MountedDirectoryListing? {
        let systemDirectories: Set<String> = [".DocumentRevisions-V100", ".Spotlight-V100", ".TemporaryItems",
                                               ".Trashes", ".fseventsd", "$RECYCLE.BIN", "System Volume Information"]
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        guard let handle = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(handle) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device else { return nil }
        var children: [String] = []
        var hasCatalog = false, hasBackup = false
        var count = 0
        while true {
            errno = 0
            guard let entry = readdir(handle) else {
                if errno != 0 { return nil }
                break
            }
            count += 1
            if count.isMultiple(of: 128) { try check() }
            let type = Int32(entry.pointee.d_type)
            let length = Int(entry.pointee.d_namlen)
            if type != DT_DIR && type != DT_UNKNOWN && length != Self.catalogName.utf8.count
                && length != Self.backupName.utf8.count { continue }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            guard let name, name != ".", name != ".." else { continue }
            if name == Self.catalogName && type != DT_DIR { hasCatalog = true; continue }
            if name == Self.backupName && type != DT_DIR { hasBackup = true; continue }
            guard !systemDirectories.contains(name), !name.hasSuffix(".app") else { continue }
            var child = stat()
            if type == DT_DIR || (type == DT_UNKNOWN && fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0
                                    && child.st_mode & S_IFMT == S_IFDIR) {
                children.append(name)
            }
        }
        return MountedDirectoryListing(inode: info.st_ino, modified: info.st_mtimespec,
                                       changed: info.st_ctimespec, children: children,
                                       hasIndexes: hasCatalog && hasBackup)
    }
}
