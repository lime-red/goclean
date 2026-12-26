import AppKit
import Darwin
import Foundation
import Security

/// Answers "does this belong to something that is still installed?" for a file or folder name.
///
/// It leans towards yes: missing a leftover is harmless, calling live data a leftover isn't.
public struct InstalledSoftwareIndex: Sendable {
    /// Where the index looks. Tests pass their own folders; the app uses `live(home:)`.
    public struct Sources: Sendable {
        /// Folders holding `.app` bundles, searched one level deep as well.
        public var applicationDirectories: [URL]
        /// Folders holding launchd plists.
        public var launchAgentDirectories: [URL]
        /// Folders of command-line tools.
        public var toolDirectories: [URL]
        /// Folders of macOS's own programs and frameworks, whose names mark data as the system's.
        public var systemDirectories: [URL]
        /// Executable paths of running processes.
        public var runningExecutables: @Sendable () -> [String]
        /// Whether Launch Services knows an app with this bundle ID.
        public var isRegistered: @Sendable (String) -> Bool

        public init(
            applicationDirectories: [URL],
            launchAgentDirectories: [URL] = [],
            toolDirectories: [URL] = [],
            systemDirectories: [URL] = [],
            runningExecutables: @escaping @Sendable () -> [String] = { [] },
            isRegistered: @escaping @Sendable (String) -> Bool = { _ in false }
        ) {
            self.applicationDirectories = applicationDirectories
            self.launchAgentDirectories = launchAgentDirectories
            self.toolDirectories = toolDirectories
            self.systemDirectories = systemDirectories
            self.runningExecutables = runningExecutables
            self.isRegistered = isRegistered
        }

        /// This Mac's installed software, as seen by the user whose home folder is `home`.
        public static func live(home: URL) -> Sources {
            func urls(_ paths: String...) -> [URL] { paths.map { URL(fileURLWithPath: $0, isDirectory: true) } }
            return Sources(
                applicationDirectories: urls(
                    "/Applications", "\(home.path)/Applications",
                    "/System/Applications", "/System/Applications/Utilities"
                ),
                launchAgentDirectories: urls(
                    "/Library/LaunchAgents", "/Library/LaunchDaemons", "\(home.path)/Library/LaunchAgents"
                ),
                toolDirectories: urls("/opt/homebrew/bin", "/usr/local/bin", "\(home.path)/.local/bin"),
                systemDirectories: urls(
                    "/usr/bin", "/usr/sbin", "/usr/libexec",
                    "/System/Library/CoreServices", "/System/Library/Frameworks",
                    "/System/Library/PrivateFrameworks"
                ),
                runningExecutables: InstalledSoftwareIndex.runningExecutablePaths,
                isRegistered: InstalledSoftwareIndex.launchServicesKnows
            )
        }
    }

    /// Bundle IDs of apps and everything inside them, app groups, and live launchd labels.
    private var bundleIDs: Set<String> = []
    /// Reverse-DNS prefixes of installed apps, such as `com.adobe`.
    private var vendorPrefixes: Set<String> = []
    /// The vendor part on its own, such as `adobe`.
    private var vendorNames: Set<String> = []
    private var teamIDs: Set<String> = []
    /// Names, and words from the names, of installed apps and tools.
    private var nameTokens: Set<String> = []
    /// Names of the helpers, extensions and frameworks inside apps. Many are common words, such as
    /// "Core", so they only count when they match a whole name.
    private var partNames: Set<String> = []
    /// Names of running programs, which only count when they match exactly.
    private var runningNames: Set<String> = []
    /// Names of macOS's own programs and frameworks.
    private var systemNames: Set<String> = []
    private let isRegistered: @Sendable (String) -> Bool

    public init(sources: Sources) {
        isRegistered = sources.isRegistered
        for directory in sources.applicationDirectories {
            for app in Self.appBundles(in: directory) { addApp(at: app) }
        }
        for directory in sources.launchAgentDirectories {
            for plist in Self.contents(of: directory) where plist.pathExtension == "plist" {
                addLaunchAgent(at: plist)
            }
        }
        for directory in sources.toolDirectories {
            for tool in Self.contents(of: directory) {
                let token = Self.normalized(tool.lastPathComponent)
                if token.count >= 3 { nameTokens.insert(token) }
            }
        }
        for directory in sources.systemDirectories {
            for item in Self.contents(of: directory) {
                systemNames.insert(Self.normalized(item.deletingPathExtension().lastPathComponent))
            }
        }
        for path in sources.runningExecutables() {
            addRunningProgram(at: path)
        }
        partNames.remove("")
        runningNames.remove("")
        systemNames.remove("")
    }

    // MARK: - Questions

    /// Whether `bundleID` belongs to an installed app, one of its helpers, extensions or app
    /// groups, a live launch agent, a running program, or a vendor with another app installed.
    public func isInUse(bundleID raw: String) -> Bool {
        let (id, team) = Self.canonicalBundleID(raw)
        if let team, teamIDs.contains(team) { return true }
        if bundleIDs.contains(id) || isExactName(raw) { return true }
        if bundleIDs.contains(where: { id.hasPrefix($0 + ".") || $0.hasPrefix(id + ".") }) { return true }
        if let vendor = Self.vendorPrefix(of: id), vendorPrefixes.contains(vendor) { return true }

        let parts = id.split(separator: ".").map(String.init)
        for part in parts.dropFirst() {
            let token = Self.normalized(part)
            if token.count >= 4 && (nameTokens.contains(token) || runningNames.contains(token)) { return true }
        }
        // com.vendor.app.helper is in use when Launch Services knows com.vendor.app.
        if parts.count >= 2 {
            let original = Self.strippingContainerPrefixes(raw).id.split(separator: ".")
            for count in stride(from: original.count, through: 2, by: -1)
            where isRegistered(original.prefix(count).joined(separator: ".")) {
                return true
            }
        }
        return false
    }

    /// Whether this very app is installed: unlike `isInUse`, its developer's other apps don't count.
    public func isInstalled(bundleID: String) -> Bool {
        bundleIDs.contains(bundleID.lowercased()) || isRegistered(bundleID)
    }

    /// Whether a program with this name is running.
    public func isRunning(program: String) -> Bool {
        runningNames.contains(Self.normalized(program))
    }

    /// Whether a plain folder name such as "Adobe" matches installed software.
    public func isInUse(name: String) -> Bool {
        let token = Self.normalized(name)
        guard !token.isEmpty else { return true }
        if bundleIDs.contains(name.lowercased()) || isExactName(name) || vendorNames.contains(token) { return true }
        if nameTokens.contains(where: { $0.count >= 4 && (token.contains($0) || $0.contains(token)) }) { return true }
        return Self.words(in: name).contains { nameTokens.contains($0) }
    }

    private func isExactName(_ name: String) -> Bool {
        let token = Self.normalized(name)
        return nameTokens.contains(token) || partNames.contains(token) || runningNames.contains(token)
    }

    /// Whether `name` is Apple's: its bundle IDs and app groups, iCloud's folders, or the name of
    /// one of macOS's own programs or frameworks.
    public func isApples(name: String) -> Bool {
        let lower = name.lowercased()
        let id = Self.strippingContainerPrefixes(name).id.lowercased()
        if id == "com.apple" || id.hasPrefix("com.apple.") || lower.contains(".com.apple.") { return true }
        if id.hasPrefix("org.cups.") { return true } // printing
        if lower == "apple" || lower.hasPrefix("apple.") || lower.hasPrefix("icloud") { return true }
        if Self.appleFolderNames.contains(Self.normalized(name)) { return true }
        return systemNames.contains(Self.normalized(name))
    }

    /// Folders macOS keeps in `~/Library` that are named after neither Apple nor a system program.
    private static let appleFolderNames: Set<String> = [
        "clouddocs", "mobiledocuments", "cloudstorage", "diagnosticreports", "crashreporter", "discrecording",
        "addressbook", "callhistorydb", "callhistorytransactions", "familycircle", "gamekit", "geoservices",
        "mobilesync", "passkit", "photossearch", "syncservices", "amsdatamigratortool", "animoji", "baseband",
        "clipboardappicons", "diagnosticreportsfornewhardware", "energykit", "fsckhfs", "jetpackcache", "knowledge",
        "mbuseragent", "privacypreservingmeasurement", "sesstorage", "tokenbucketratelimiter"
    ]

    // MARK: - Names

    /// Lowercased letters and digits only.
    static func normalized(_ string: String) -> String {
        string.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func words(in string: String) -> [String] {
        string.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 }
            .map { $0.lowercased() }
    }

    /// Takes the team ID and `group.` off names like `ABCDE12345.group.com.vendor.app`.
    static func strippingContainerPrefixes(_ raw: String) -> (id: String, team: String?) {
        var id = raw
        var team: String?
        if let dot = id.firstIndex(of: "."), id.distance(from: id.startIndex, to: dot) == 10,
           id[..<dot].allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) {
            team = String(id[..<dot])
            id = String(id[id.index(after: dot)...])
        }
        for prefix in ["group.", "groups."] where id.lowercased().hasPrefix(prefix) {
            id = String(id.dropFirst(prefix.count))
        }
        return (id, team)
    }

    private static func canonicalBundleID(_ raw: String) -> (id: String, team: String?) {
        let stripped = strippingContainerPrefixes(raw)
        return (stripped.id.lowercased(), stripped.team)
    }

    /// Prefixes that many unrelated developers share, so the next part is needed to tell them apart.
    private static let sharedPrefixes: Set<String> = [
        "com.github", "io.github", "com.gitlab", "io.gitlab", "com.bitbucket", "org.bitbucket",
        "com.googlecode", "net.sourceforge", "org.sourceforge", "com.example", "com.yourcompany"
    ]

    /// `com.adobe` for `com.adobe.Photoshop`, or nil when the ID doesn't name its vendor.
    static func vendorPrefix(of bundleID: String) -> String? {
        let parts = bundleID.lowercased().split(separator: ".")
        guard parts.count >= 2 else { return nil }
        let two = parts.prefix(2).joined(separator: ".")
        guard sharedPrefixes.contains(two) else { return two }
        return parts.count >= 3 ? parts.prefix(3).joined(separator: ".") : nil
    }

    // MARK: - Building

    private mutating func addName(_ raw: String?) {
        guard let raw else { return }
        let token = Self.normalized(raw)
        if token.count >= 2 { nameTokens.insert(token) }
        nameTokens.formUnion(Self.words(in: raw))
    }

    private mutating func addApp(at app: URL) {
        addName(app.deletingPathExtension().lastPathComponent)
        // iPhone and iPad apps keep the real bundle in Wrapper/.
        let wrapped = Self.contents(of: app.appendingPathComponent("Wrapper")).filter { $0.pathExtension == "app" }
        for bundle in [app] + wrapped {
            guard let info = Self.infoPlist(of: bundle) else { continue }
            for key in Self.nameKeys { addName(info[key] as? String) }
            guard let id = (info["CFBundleIdentifier"] as? String)?.lowercased() else { continue }
            bundleIDs.insert(id)
            let parts = id.split(separator: ".").map(String.init)
            if parts.count >= 2 {
                addName(parts.last)
                if parts.count >= 3 { addName(parts.dropFirst(2).joined()) }
            }
            // Apple's data is recognised by name, and Xcode alone holds thousands of bundles.
            if id.hasPrefix("com.apple.") { continue }
            if let vendor = Self.vendorPrefix(of: id) {
                vendorPrefixes.insert(vendor)
                if let name = vendor.split(separator: ".").last.map({ Self.normalized(String($0)) }), name.count >= 3 {
                    vendorNames.insert(name)
                }
            }
            addSigningInfo(of: bundle)
            addNestedBundles(in: bundle)
        }
    }

    private static let nameKeys = ["CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"]
    private static let nestedBundleExtensions: Set<String> = [
        "app", "appex", "xpc", "framework", "systemextension", "plugin", "bundle", "prefpane"
    ]
    private static let maxNestedDepth = 8

    /// Adds the bundle IDs of helpers, extensions, services and frameworks inside an app.
    private mutating func addNestedBundles(in app: URL) {
        var pending: [(folder: URL, depth: Int)] = [(app, 0)]
        while let (folder, depth) = pending.popLast() {
            for item in Self.contents(of: folder, keys: [.isDirectoryKey, .isSymbolicLinkKey]) {
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isDirectory == true, values?.isSymbolicLink != true else {
                    if item.pathExtension == "plist", folder.lastPathComponent.hasPrefix("Launch") {
                        bundleIDs.insert(item.deletingPathExtension().lastPathComponent.lowercased())
                    }
                    continue
                }
                let isBundle = Self.nestedBundleExtensions.contains(item.pathExtension.lowercased())
                if isBundle {
                    let info = Self.infoPlist(of: item)
                    if let id = info?["CFBundleIdentifier"] as? String { bundleIDs.insert(id.lowercased()) }
                    let names = Self.nameKeys.compactMap { info?[$0] as? String }
                    for name in names + [item.deletingPathExtension().lastPathComponent] {
                        partNames.insert(Self.normalized(name))
                    }
                    if ["app", "appex"].contains(item.pathExtension.lowercased()) { addSigningInfo(of: item) }
                }
                // Resources can hold helper apps, but isn't searched any deeper than that.
                let inResources = folder.lastPathComponent == "Resources"
                let skipped = ["_CodeSignature", "Headers", "Modules"].contains(item.lastPathComponent)
                if depth < Self.maxNestedDepth, !skipped, !inResources || isBundle {
                    pending.append((item, depth + 1))
                }
            }
        }
    }

    /// Adds the app groups a bundle may use, and its developer's team ID.
    private mutating func addSigningInfo(of bundle: URL) {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return }
        var result: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &result) == errSecSuccess,
              let info = result as? [String: Any] else { return }
        if let team = info[kSecCodeInfoTeamIdentifier as String] as? String { teamIDs.insert(team) }
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        for group in entitlements?["com.apple.security.application-groups"] as? [String] ?? [] {
            addAppGroup(group)
        }
    }

    mutating func addAppGroup(_ group: String) {
        bundleIDs.insert(Self.canonicalBundleID(group).id)
    }

    /// Adds a launchd job whose program is still there. One left behind by a deleted app must not
    /// make that app's other leftovers look alive.
    private mutating func addLaunchAgent(at plist: URL) {
        guard let job = NSDictionary(contentsOf: plist) as? [String: Any] else {
            // It can't be read, so nothing says it's dead.
            bundleIDs.insert(plist.deletingPathExtension().lastPathComponent.lowercased())
            return
        }
        let arguments = job["ProgramArguments"] as? [String] ?? []
        guard Self.programExists(program: job["Program"] as? String, arguments: arguments) else { return }
        bundleIDs.insert(plist.deletingPathExtension().lastPathComponent.lowercased())
        if let label = job["Label"] as? String { bundleIDs.insert(label.lowercased()) }
    }

    /// Whether a launchd job can still run. A shell given one path and nothing else runs that
    /// script; what any other argument means isn't known, so it isn't held against the job.
    static func programExists(program: String?, arguments: [String]) -> Bool {
        let fm = FileManager.default
        guard let executable = program ?? arguments.first, executable.hasPrefix("/") else { return true }
        guard fm.fileExists(atPath: executable) else { return false }
        guard ["/bin/sh", "/bin/bash", "/bin/zsh"].contains(executable),
              arguments.count == 2, arguments[1].hasPrefix("/") else { return true }
        return fm.fileExists(atPath: arguments[1])
    }

    private mutating func addRunningProgram(at path: String) {
        runningNames.insert(Self.normalized((path as NSString).lastPathComponent))
        // An app running from an unusual place, such as an external drive or a build folder.
        guard !path.hasPrefix("/System/"), let end = path.range(of: ".app/") else { return }
        let app = URL(fileURLWithPath: String(path[..<end.lowerBound]) + ".app", isDirectory: true)
        guard let id = Self.infoPlist(of: app)?["CFBundleIdentifier"] as? String,
              !bundleIDs.contains(id.lowercased()) else { return }
        addApp(at: app)
    }

    // MARK: - Reading the system

    private static func contents(of folder: URL, keys: [URLResourceKey] = []) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
    }

    /// The apps in a folder, and in the folders directly inside it (Utilities, a suite's folder).
    private static func appBundles(in directory: URL) -> [URL] {
        contents(of: directory).flatMap { item in
            item.pathExtension.lowercased() == "app"
                ? [item]
                : contents(of: item).filter { $0.pathExtension.lowercased() == "app" }
        }
    }

    private static func infoPlist(of bundle: URL) -> [String: Any]? {
        for path in ["Contents/Info.plist", "Resources/Info.plist", "Info.plist"] {
            if let info = NSDictionary(contentsOf: bundle.appendingPathComponent(path)) as? [String: Any] {
                return info
            }
        }
        return nil
    }

    @Sendable private static func launchServicesKnows(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
            .contains { !$0.path.contains("/.Trash") }
    }

    @Sendable private static func runningExecutablePaths() -> [String] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64) // room for ones started meanwhile
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard filled > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(Int(filled)).compactMap { pid in
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
        }
    }
}
