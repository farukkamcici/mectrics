import Darwin
import Foundation

public enum DiskMap {
    static let dataRoot = "/System/Volumes/Data"
    public static let rootsKey = "diskMapCodeRoots"

    public static var defaultRoots: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/Developer", home + "/Documents"]
    }

    public static func walk(codeRoots: [String]) throws -> DiskInventory {
        try DiskWalker(home: FileManager.default.homeDirectoryForCurrentUser.path,
                       codeRoots: codeRoots).walk(root: dataRoot)
    }
}

/// Paths in the policy are relative to the Data mount, with a leading slash.
/// A boundary starts a new bucket. Below it, even deeply nested files only
/// increment the inherited bucket until another explicit boundary is reached.
struct DiskClassifier {
    struct Rule {
        let category: DiskCategory
        let groupChildren: Bool

        init(_ category: DiskCategory, groupChildren: Bool = false) {
            self.category = category
            self.groupChildren = groupChildren
        }
    }

    private var rules: [String: Rule] = [:]
    private let home: String

    /// Hidden folders in the home folder are tool and app state, not the
    /// person's media. Known toolchains and package caches are named; any
    /// other dot folder counts as app data.
    private static let developerDotFolders: Set<String> = [
        ".cargo", ".rustup", ".gradle", ".m2", ".pyenv", ".nvm", ".bun", ".deno",
        ".swiftpm", ".conda", ".rbenv", ".go", ".android", ".docker", ".orbstack", ".colima"
    ]

    init(home: String, codeRoots: [String]) {
        self.home = home
        rules["/Users"] = Rule(.media, groupChildren: true)
        rules[home] = Rule(.media, groupChildren: true)
        rules["/Applications"] = Rule(.apps, groupChildren: true)
        rules[home + "/Applications"] = Rule(.apps, groupChildren: true)
        for path in codeRoots {
            let logical = path.hasPrefix(DiskMap.dataRoot + "/")
                ? String(path.dropFirst(DiskMap.dataRoot.count)) : path
            rules[logical] = Rule(.code, groupChildren: true)
        }
        for path in ["/opt/homebrew", "/usr/local", "/Library/Developer", home + "/Library/Developer"] {
            rules[path] = Rule(.developer, groupChildren: true)
        }
        rules[home + "/Library"] = Rule(.containers, groupChildren: true)
        for name in ["Containers", "Group Containers", "Application Support"] {
            rules[home + "/Library/" + name] = Rule(.containers, groupChildren: true)
        }
        for name in ["Mail", "Messages"] {
            rules[home + "/Library/" + name] = Rule(.mail)
        }
        for name in ["Library/Caches", ".cache", ".npm", ".pnpm-store", "Library/pnpm/store",
                     ".yarn/cache", ".cocoapods", ".local/share/pnpm/store", ".local/share/uv/cache"] {
            rules[home + "/" + name] = Rule(.caches, groupChildren: name == "Library/Caches" || name == ".cache")
        }
    }

    func rule(for path: String, parent: Rule) -> Rule? {
        let assets = "/System/Library/AssetsV2/"
        if path.hasPrefix(assets), path.hasSuffix("SimulatorRuntime"),
           !path.dropFirst(assets.count).contains("/") {
            return Rule(.developer, groupChildren: true)
        }
        if let rule = rules[path] { return rule }
        guard parent.groupChildren else { return nil }
        let prefix = home + "/."
        if path.hasPrefix(prefix), !path.dropFirst(prefix.count).contains("/") {
            let name = String(path.dropFirst(home.count + 1))
            return Rule(Self.developerDotFolders.contains(name) ? .developer : .containers)
        }
        return Rule(parent.category)
    }
}

/// One instance per scan. Use directory-relative operations so even a directory
/// replaced by a symlink between stat and open cannot redirect the traversal.
final class DiskWalker {
    private final class Bucket {
        let rule: DiskClassifier.Rule
        var bytes: Int64 = 0

        init(_ rule: DiskClassifier.Rule) { self.rule = rule }
    }

    private let classifier: DiskClassifier
    private var root = DiskMap.dataRoot
    private var device: dev_t = 0
    private var remainingLinks: [ino_t: nlink_t] = [:]
    private var totals: [DiskCategory: Int64] = [:]
    private var folders: [DiskCategory: [DiskFolder]] = [:]
    private var gaps = DiskAccessGaps()

    init(home: String, codeRoots: [String]) {
        classifier = DiskClassifier(home: home, codeRoots: codeRoots)
    }

    func walk(root: String) throws -> DiskInventory {
        self.root = root
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DiskMapError.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw DiskMapError.unavailable
        }
        device = info.st_dev
        let base = Bucket(.init(.systemData, groupChildren: true))
        base.bytes = info.st_blocks * 512
        try visit(fd: fd, path: "", bucket: base)
        totals[.systemData, default: 0] += base.bytes
        let rows = DiskCategory.allCases.prefix(while: { $0 != .macOS }).map {
            DiskCategoryTotal($0, bytes: totals[$0, default: 0], folders: folders[$0] ?? [])
        }
        return DiskInventory(scannedAt: Date(), totals: rows, unreadable: gaps)
    }

    private func visit(fd: Int32, path: String, bucket: Bucket) throws {
        guard let directory = fdopendir(fd) else {
            close(fd)
            if path.isEmpty { throw DiskMapError.unavailable }
            gaps.record(path)
            return
        }
        defer { closedir(directory) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { gaps.record(path.isEmpty ? "/" : path) }
                break
            }
            try withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                let name = bytes.bindMemory(to: CChar.self).baseAddress!
                if name[0] == 46 && (name[1] == 0 || (name[1] == 46 && name[2] == 0)) { return }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno != ENOENT { gaps.record(path + "/" + String(cString: name)) }
                    return
                }
                guard info.st_dev == device else { return }
                let size = info.st_blocks * 512
                if info.st_mode & S_IFMT == S_IFDIR {
                    let child = path + "/" + String(cString: name)
                    guard child != "/Volumes" else { return }
                    let next = classifier.rule(for: child, parent: bucket.rule).map(Bucket.init) ?? bucket
                    next.bytes += size
                    let sub = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if sub < 0 {
                        if errno != ENOENT { gaps.record(child) }
                    } else {
                        var opened = stat()
                        if fstat(sub, &opened) == 0, opened.st_dev == device, opened.st_ino == info.st_ino {
                            try visit(fd: sub, path: child, bucket: next)
                        } else {
                            close(sub)
                        }
                    }
                    if next !== bucket { finish(next, path: child) }
                } else if info.st_nlink <= 1 || firstLink(info) {
                    // A symlink's own blocks belong here. Its target is never opened.
                    bucket.bytes += size
                }
            }
        }
    }

    private func firstLink(_ info: stat) -> Bool {
        // st_dev is constant after the mount check. Retire an inode as soon
        // as all links have been seen, including large package-manager trees.
        if let left = remainingLinks[info.st_ino] {
            remainingLinks[info.st_ino] = left == 1 ? nil : left - 1
            return false
        }
        remainingLinks[info.st_ino] = info.st_nlink - 1
        return true
    }

    /// The Data volume is firmlinked into `/` (`/Users`, `/Applications`, `/opt`, ...).
    /// Report the path a person and Finder know when it names the same folder,
    /// and the Data mount path otherwise. Only top folders reach this, so the
    /// extra `lstat` stays off the hot path.
    private func displayPath(_ path: String) -> String {
        let full = root + path
        guard root == DiskMap.dataRoot else { return full }
        var logical = stat(), real = stat()
        guard lstat(path, &logical) == 0, lstat(full, &real) == 0,
              logical.st_dev == real.st_dev, logical.st_ino == real.st_ino else { return full }
        return path
    }

    private func finish(_ bucket: Bucket, path: String) {
        let category = bucket.rule.category
        totals[category, default: 0] += bucket.bytes
        guard bucket.bytes > 0 else { return }
        var top = folders[category] ?? []
        if top.count == 10, let last = top.last, bucket.bytes <= last.bytes { return }
        top.append(DiskFolder(path: displayPath(path), bytes: bucket.bytes))
        top.sort { $0.bytes > $1.bytes }
        folders[category] = Array(top.prefix(10))
    }
}
