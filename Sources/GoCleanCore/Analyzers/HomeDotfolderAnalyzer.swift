import Darwin
import Foundation

/// A hidden folder directly inside the home folder, such as `~/.gradle`.
public struct HomeDotfolder: Identifiable, Hashable, Sendable {
    public enum Status: String, Sendable, Hashable {
        case appNotFound = "App not found"
        case inUse = "In use"
        /// GoClean doesn't know what makes this folder, or couldn't look everywhere for its app, so
        /// it's listed for information only.
        case unknown = "Unknown"
    }

    /// The folder with its size, date, and what is lost by deleting it.
    public let details: CleanupItem
    public let status: Status
    /// The app or tool the folder belongs to, if known.
    public let owner: String?
    /// Why it has this status.
    public let reason: String

    public var id: String { details.id }

    /// The item to put in the Collector: only for a folder whose app is gone.
    public var stageableItem: CleanupItem? { status == .appNotFound ? details : nil }

    /// `items` without the hidden folders directly in the home folder. Those are listed as
    /// dotfolders, where their status decides whether they can be collected.
    public static func removingDotfolders(
        from items: [CleanupItem],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [CleanupItem] {
        let homePath = home.standardizedFileURL.path
        return items.filter { item in
            !(item.isDirectory && item.url.lastPathComponent.hasPrefix(".")
                && item.url.deletingLastPathComponent().standardizedFileURL.path == homePath)
        }
    }

    /// The collected dotfolders that `current`, the latest results, no longer allows to be collected.
    public static func noLongerStageable(among staged: [CleanupItem], current: [HomeDotfolder]) -> [CleanupItem] {
        let allowed = Set(current.compactMap { $0.stageableItem?.id })
        return staged.filter { isDotfolder($0) && !allowed.contains($0.id) }
    }

    /// The size of `items` together, counting what is inside a collected dotfolder only once.
    public static func totalBytes(of items: [CleanupItem]) -> UInt64 {
        let folders = Set(items.filter(isDotfolder).map(\.id))
        return items.reduce(0) { folders.containsFolder(above: $1.id) ? $0 : $0 &+ $1.size }
    }

    private static func isDotfolder(_ item: CleanupItem) -> Bool {
        item.bucket == .devAndAppCaches && item.tag == DevCacheCategory.homeDotfolders.rawValue
    }
}

extension Set<String> {
    /// Whether this set of paths has a folder that `path` is somewhere inside of.
    public func containsFolder(above path: String) -> Bool {
        guard !isEmpty else { return false }
        var rest = path[...]
        while let slash = rest.lastIndex(of: "/"), slash > rest.startIndex {
            rest = rest[..<slash]
            if contains(String(rest)) { return true }
        }
        return false
    }

    /// Whether `path` is in this set of paths, itself or through a folder it is inside of.
    public func covers(_ path: String) -> Bool {
        contains(path) || containsFolder(above: path)
    }
}

/// Lists the hidden folders in the home folder, and says which belong to an app or tool that is
/// no longer installed.
public struct HomeDotfolderAnalyzer: Sendable {
    /// Where to look for command-line tools and Java.
    public struct ToolLocations: Sendable {
        public var commandDirectories: [URL]
        public var javaDirectories: [URL]
        /// Whether some places weren't looked at, so that a tool that wasn't found may still be there.
        public var isIncomplete: Bool

        public init(commandDirectories: [URL], javaDirectories: [URL] = [], isIncomplete: Bool = false) {
            self.commandDirectories = commandDirectories
            self.javaDirectories = javaDirectories
            self.isIncomplete = isIncomplete
        }

        /// The usual places. An app isn't given the shell's PATH, so they are spelled out.
        /// Places on a network share or FUSE mount are left out: reading them could wait for a server.
        public static func live(home: URL, mounts: MountTable = .current()) -> ToolLocations {
            // Says that it's a folder, because URL would look at the disk to find out.
            func inHomeFolder(_ path: String) -> URL { home.appendingPathComponent(path, isDirectory: true) }
            let system = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            let inHome = [
                ".local/bin", "bin", "go/bin", ".cargo/bin", ".docker/bin", ".bun/bin", ".volta/bin", ".asdf/shims",
                ".local/share/mise/shims", ".rbenv/shims", ".pyenv/shims", "Library/pnpm", "n/bin"
            ].map(inHomeFolder)
            // Homebrew's versioned packages (node@22, openjdk@21) and version managers' folders.
            let versioned: [(parent: URL, bin: String)] = [
                (URL(fileURLWithPath: "/opt/homebrew/opt", isDirectory: true), "bin"),
                (URL(fileURLWithPath: "/usr/local/opt", isDirectory: true), "bin"),
                (inHomeFolder(".nvm/versions/node"), "bin"),
                (inHomeFolder(".sdkman/candidates"), "current/bin"),
                (inHomeFolder("Library/Application Support/fnm/node-versions"), "installation/bin"),
                (inHomeFolder(".local/share/fnm/node-versions"), "installation/bin"),
                // Where Ruby puts the programs of installed gems.
                (inHomeFolder(".gem/ruby"), "bin"),
                (inHomeFolder(".local/share/gem/ruby"), "bin"),
                (inHomeFolder(".rvm/gems"), "bin"),
                (URL(fileURLWithPath: "/opt/homebrew/lib/ruby/gems", isDirectory: true), "bin"),
                (URL(fileURLWithPath: "/usr/local/lib/ruby/gems", isDirectory: true), "bin")
            ]
            let java = [
                URL(fileURLWithPath: "/Library/Java/JavaVirtualMachines", isDirectory: true),
                inHomeFolder("Library/Java/JavaVirtualMachines")
            ]

            var isIncomplete = false
            func canRead(_ url: URL) -> Bool {
                guard mounts.isOnRemoteMount(url, home: home) else { return true }
                isIncomplete = true
                return false
            }
            var commands = (system + inHome).filter(canRead)
            for entry in versioned where canRead(entry.parent) {
                commands += HomeDotfolderAnalyzer.children(of: entry.parent)
                    .map { entry.parent.appendingPathComponent($0.lastPathComponent, isDirectory: true)
                        .appendingPathComponent(entry.bin, isDirectory: true) }
                    .filter(canRead)
            }
            return ToolLocations(
                commandDirectories: commands,
                javaDirectories: java.filter(canRead),
                isIncomplete: isIncomplete
            )
        }
    }

    private let homeDirectory: URL
    private let softwareSources: InstalledSoftwareIndex.Sources
    /// Nil for the usual places, which are looked up during the analysis.
    private let toolLocations: ToolLocations?
    private let mounts: @Sendable () -> MountTable

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        softwareSources: InstalledSoftwareIndex.Sources? = nil,
        toolLocations: ToolLocations? = nil,
        mounts: @escaping @Sendable () -> MountTable = { .current() }
    ) {
        let home = homeDirectory.standardizedFileURL
        self.homeDirectory = home
        self.softwareSources = softwareSources ?? .live(home: home)
        self.toolLocations = toolLocations
        self.mounts = mounts
    }

    // MARK: - What is known about each folder

    /// One row of the table. The owner counts as installed when any of the checks finds something.
    struct Entry: Sendable {
        let folder: String
        let owner: String
        /// What is lost by deleting the folder.
        let loss: String
        /// Apps, by exact bundle ID.
        var bundleIDs: [String] = []
        /// Command-line tools, by name.
        var commands: [String] = []
        /// Paths inside the folder that are the tool itself, or programs it installed.
        var ownPrograms: [String] = []
        /// Projects can carry their own copy of the tool, which only needs Java.
        var usedByAnyJava = false
    }

    private static let jetBrainsJavaIDEs = ["com.jetbrains.intellij", "com.jetbrains.intellij.ce"]
    private static let androidStudio = ["com.google.android.studio", "com.google.android.studio-EAP"]

    static let table: [Entry] = [
        Entry(folder: ".android", owner: "Android Studio",
              loss: "Virtual devices, the debug signing key and the keys your phones trust for debugging.",
              bundleIDs: androidStudio, commands: ["adb", "sdkmanager", "avdmanager"]),
        Entry(folder: ".vscode", owner: "Visual Studio Code",
              loss: "Installed extensions, which can be downloaded again.",
              bundleIDs: ["com.microsoft.VSCode"], commands: ["code"]),
        Entry(folder: ".cursor", owner: "Cursor",
              loss: "Installed extensions, your rules and MCP server settings.",
              bundleIDs: ["com.todesktop.230313mzl4w4u92"], commands: ["cursor", "cursor-agent"]),
        Entry(folder: ".gradle", owner: "Gradle",
              loss: "Downloaded dependencies and build caches, plus gradle.properties, which can hold passwords and signing settings.",
              bundleIDs: androidStudio + jetBrainsJavaIDEs, commands: ["gradle"], usedByAnyJava: true),
        Entry(folder: ".m2", owner: "Maven",
              loss: "Downloaded dependencies, anything you installed locally, plus settings.xml, which can hold passwords.",
              bundleIDs: jetBrainsJavaIDEs, commands: ["mvn", "mvnd"], usedByAnyJava: true),
        Entry(folder: ".cargo", owner: "Cargo (Rust)",
              loss: "Downloaded crates, programs installed with cargo install, and your crates.io login.",
              commands: ["cargo", "rustup"], ownPrograms: ["bin"]),
        Entry(folder: ".rustup", owner: "rustup (Rust)",
              loss: "Installed Rust toolchains, which can be downloaded again.",
              commands: ["rustup", "cargo", "rustc"]),
        Entry(folder: ".npm", owner: "npm",
              loss: "Downloaded packages and logs, which are recreated when needed.",
              commands: ["npm", "npx"]),
        Entry(folder: ".pnpm-store", owner: "pnpm",
              loss: "Downloaded packages, which are downloaded again when needed.",
              commands: ["pnpm", "corepack"]),
        Entry(folder: ".nvm", owner: "nvm",
              loss: "Every Node.js version installed with nvm, and the global packages in them.",
              commands: ["nvm"], ownPrograms: ["nvm.sh", "versions/node"]),
        Entry(folder: ".pyenv", owner: "pyenv",
              loss: "Every Python version installed with pyenv, and the packages in them.",
              commands: ["pyenv"], ownPrograms: ["bin/pyenv", "libexec/pyenv"]),
        Entry(folder: ".cocoapods", owner: "CocoaPods",
              loss: "Downloaded pod specs, your CocoaPods configuration and any private spec repositories, including local changes.",
              commands: ["pod"]),
        Entry(folder: ".docker", owner: "Docker",
              loss: "Registry logins, contexts and command-line plugins. Images and volumes are kept elsewhere.",
              bundleIDs: ["com.docker.docker", "dev.kdrag0n.MacVirt", "io.rancherdesktop.app"],
              commands: ["docker", "colima"])
    ]

    /// Keys, logins, settings and agent data. These are never listed, whatever the table says.
    static let protectedNames: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".kube", ".config", ".claude", ".codex", ".local",
        ".gitconfig", ".gitignore", ".gitignore_global", ".gitattributes", ".git-credentials", ".git",
        ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".zsh_history", ".zsh_sessions",
        ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".bash_history", ".bash_sessions",
        ".profile", ".inputrc", ".cshrc", ".tcshrc", ".login"
    ]

    /// Folders of macOS's own.
    private static let systemNames: Set<String> = [".trash", ".cups"]

    // MARK: - Analysis

    public func analyze() async -> [HomeDotfolder] {
        await analyze(table: Self.table)
    }

    func analyze(table: [Entry]) async -> [HomeDotfolder] {
        await Task.detached(priority: .userInitiated) {
            let mounts = mounts()
            let folders = Self.candidates(in: homeDirectory, mounts: mounts)
            guard !folders.isEmpty else { return [] }
            var tools = toolLocations ?? .live(home: homeDirectory, mounts: mounts)
            let (sources, skippedAny) = Self.localSources(softwareSources, home: homeDirectory, mounts: mounts)
            if skippedAny { tools.isIncomplete = true }
            let index = InstalledSoftwareIndex(sources: sources)
            let entries = Dictionary(uniqueKeysWithValues: table.map { ($0.folder, $0) })

            var results: [HomeDotfolder] = []
            for folder in folders {
                if Task.isCancelled { break }
                let size = ConcurrentScanEngine.calculatePhysicalSize(at: folder)
                // An empty folder is listed too, but not one whose contents can't be seen.
                guard size.latestModDate != nil, FileManager.default.isReadableFile(atPath: folder.path) else { continue }
                results.append(describe(folder, size: size, entry: entries[folder.lastPathComponent], index: index, tools: tools))
            }
            return results.sorted { $0.details.size > $1.details.size }
        }.value
    }

    /// The part of `sources` that is needed here and isn't on a network share or FUSE mount, and
    /// whether something needed was left out.
    static func localSources(
        _ sources: InstalledSoftwareIndex.Sources,
        home: URL,
        mounts: MountTable
    ) -> (sources: InstalledSoftwareIndex.Sources, skippedAny: Bool) {
        var local = sources
        // Only used to match names, which this analyzer doesn't do: it looks for exact commands.
        local.toolDirectories = []
        local.systemDirectories = []
        local.applicationDirectories.removeAll { mounts.isOnRemoteMount($0, home: home) }
        local.launchAgentDirectories.removeAll { mounts.isOnRemoteMount($0, home: home) }
        let skippedAny = local.applicationDirectories.count < sources.applicationDirectories.count
            || local.launchAgentDirectories.count < sources.launchAgentDirectories.count
        return (local, skippedAny)
    }

    /// The hidden folders that may be listed at all.
    private static func candidates(in home: URL, mounts: MountTable) -> [URL] {
        let protected = protectedNames.map { home.appendingPathComponent($0, isDirectory: true) }
            .filter { mounts.mount(atPath: $0.path) == nil }
            .compactMap(realPath)
        // Only the names: reading more of a mounted folder would wait for its server.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        return names.map { home.appendingPathComponent($0, isDirectory: true) }.filter { url in
            let name = url.lastPathComponent.lowercased()
            guard name.hasPrefix("."), !protectedNames.contains(name), !systemNames.contains(name) else { return false }
            // Another disk or a network share isn't part of the folder, and can be huge or slow to read.
            guard !mounts.hasMount(atOrBelow: url.path) else { return false }
            // A link was put there by hand, and what it points to isn't this folder's to offer.
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink == false else { return false }
            // The other way round: ~/.config may be a link to, or into, this folder.
            guard let path = realPath(url) else { return false }
            return !protected.contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
        }
    }

    private func describe(
        _ folder: URL,
        size: (physical: UInt64, logical: UInt64, fileCount: Int, latestModDate: Date?),
        entry: Entry?,
        index: InstalledSoftwareIndex,
        tools: ToolLocations
    ) -> HomeDotfolder {
        let evidence = entry.flatMap { sign(of: $0, in: folder, index: index, tools: tools) }
        let status: HomeDotfolder.Status
        let reason: String
        if let evidence {
            status = .inUse
            reason = evidence
        } else if let entry, tools.isIncomplete {
            status = .unknown
            reason = "\(entry.owner) wasn't found, but it may be on a network share that GoClean didn't look at."
        } else if let entry {
            status = .appNotFound
            reason = "\(entry.owner) wasn't found on this Mac."
        } else {
            status = .unknown
            reason = "GoClean doesn't know what uses this folder."
        }
        return HomeDotfolder(
            details: CleanupItem(
                url: folder,
                subtitle: "~",
                size: size.physical,
                bucket: .devAndAppCaches,
                confidence: .review,
                rationale: entry.map { "You would lose: \($0.loss)" } ?? reason,
                lastModified: size.latestModDate,
                tag: DevCacheCategory.homeDotfolders.rawValue,
                isDirectory: true
            ),
            status: status,
            owner: entry?.owner,
            reason: reason
        )
    }

    /// What shows that the folder's owner is still installed, or nil.
    private func sign(of entry: Entry, in folder: URL, index: InstalledSoftwareIndex, tools: ToolLocations) -> String? {
        if entry.bundleIDs.contains(where: index.isInstalled(bundleID:)) {
            return "An app that uses it is installed."
        }
        for command in entry.commands {
            if index.isRunning(program: command) { return "'\(command)' is running." }
            for directory in tools.commandDirectories {
                let path = directory.appendingPathComponent(command).path
                // Follows links, so one left behind by a deleted app doesn't count.
                if FileManager.default.fileExists(atPath: path) { return "'\(command)' is installed at \(path)." }
            }
        }
        if let program = entry.ownPrograms.first(where: { Self.hasContent(folder.appendingPathComponent($0)) }) {
            return "It holds programs you can run, in \(entry.folder)/\(program)."
        }
        if entry.usedByAnyJava {
            let hasJava = tools.javaDirectories.contains(where: Self.hasContent)
                || tools.commandDirectories.contains {
                    FileManager.default.fileExists(atPath: $0.appendingPathComponent("java").path)
                }
            if hasJava { return "Java is installed, and a project can bring its own \(entry.owner)." }
        }
        return nil
    }

    // MARK: - Files

    fileprivate static func children(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
    }

    /// Whether there is a file at `url`, or a folder with something in it.
    private static func hasContent(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return !isDirectory.boolValue || !children(of: url).isEmpty
    }

    private static func realPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
