import Foundation

/// Detects orphaned application leftovers in `~/Library` whose owning macOS app is no longer installed.
///
/// The aim is few wrong answers: a leftover that goes unlisted is harmless, live data that is
/// called orphaned isn't. Anything `InstalledSoftwareIndex` ties to installed software is left out,
/// as is anything of Apple's.
public struct OrphanAppAnalyzer: Sendable {
    private let homeDirectory: URL
    private let sources: InstalledSoftwareIndex.Sources

    /// Names of macOS data and of common runtimes and tools that must never be flagged as orphaned.
    private static let protectedIdentifiers: Set<String> = [
        "apple", "com.apple", "clouddocs", "mobilesync", "addressbook", "callhistorydb",
        "callhistorytransactions", "knowledge", "crashreporter", "icdd", "syncservices",
        "dock", "finder", "spotlight", "webkit", "safari", "mail", "messages", "notes",
        "photos", "music", "podcasts", "tv", "books", "calendar", "contacts", "reminders",
        "facetime", "keychain", "keychains", "accounts", "assistant", "biome", "corespotlight",
        "differentialprivacy", "fileprovider", "geoservices", "homekit", "identityservices",
        "intelligenceplatform", "metadata", "passkit", "proactiveeventtracker", "quicklook",
        "screensharing", "security", "siri", "suggestions", "systempreferences", "tcc",
        "trial", "ubiquity", "usernotifications", "voiceservices", "weather", "widgets",
        "homebrew", "pip", "yarn", "npm", "pnpm", "bun", "cargo", "go", "node", "python",
        "ruby", "java", "docker", "colima", "git", "ssh", "gnupg", "zsh", "bash", "vim",
        "nvim", "neovim", "tmux", "aws", "gcloud", "kubectl", "terraform", "xcode",
        "coresimulator", "developer", "swift", "clang", "lldb", "cocoapods", "jetbrains",
        "mozilla", "cef", "electron", "gpu", "shader", "metal", "opengl", "nvidia",
        "globalpreferences", "pbs", "loginwindow", "windowserver", "universalaccess",
        "sharedfilelist", "recentitems", "fontcollections", "fonts", "services", "audio",
        "colorsync", "printers", "spelling", "keyboard", "inputmethods", "automator",
        "workflows", "scripts", "contextualmenu", "preferencepanes", "screensavers",
        "animoji", "avfoundation", "bird", "caches", "cloudkit", "com.goclean.app", "goclean"
    ]

    /// - Parameter sources: where to look for installed software; this Mac's own places by default.
    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        sources: InstalledSoftwareIndex.Sources? = nil
    ) {
        let home = homeDirectory.standardizedFileURL
        self.homeDirectory = home
        self.sources = sources ?? .live(home: home)
    }

    private static let scanLocations: [(subdir: String, label: String, isPlistOnly: Bool)] = [
        ("Application Support", "Application Support", false),
        ("Caches", "App Cache", false),
        ("Containers", "Sandbox Container", false),
        ("Saved Application State", "Saved State", false),
        ("HTTPStorages", "HTTP Storage", false),
        ("WebKit", "WebKit Data", false),
        ("Logs", "App Logs", false),
        ("Preferences", "Preferences", true),
        ("LaunchAgents", "Launch Agent", true)
    ]

    public func analyze() async -> [OrphanAppGroup] {
        await Task.detached(priority: .userInitiated) {
            let index = InstalledSoftwareIndex(sources: sources)
            let libraryURL = homeDirectory.appendingPathComponent("Library")
            var groups: [String: (match: Candidate, items: [CleanupItem])] = [:]

            for loc in Self.scanLocations {
                if Task.isCancelled { break }
                guard let entries = try? FileManager.default.contentsOfDirectory(
                    at: libraryURL.appendingPathComponent(loc.subdir),
                    includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }

                for entryURL in entries {
                    let rawName = entryURL.lastPathComponent
                    if loc.isPlistOnly && !rawName.hasSuffix(".plist") { continue }
                    guard let name = Self.ownerName(of: entryURL),
                          let candidate = Self.evaluateCandidate(name: name, index: index) else { continue }

                    let sizeInfo = ConcurrentScanEngine.calculatePhysicalSize(at: entryURL)
                    // Skip tiny/empty 0-byte placeholders unless it's a plist/LaunchAgent
                    if sizeInfo.physical == 0 && sizeInfo.logical < 1024 { continue }

                    let item = CleanupItem(
                        url: entryURL,
                        displayName: rawName,
                        subtitle: "~/Library/\(loc.subdir)",
                        size: max(sizeInfo.physical, sizeInfo.logical),
                        bucket: .orphanedAppData,
                        confidence: candidate.status.confidence,
                        rationale: candidate.reason,
                        lastModified: sizeInfo.latestModDate,
                        tag: loc.label,
                        isDirectory: (try? entryURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    )
                    groups[candidate.groupKey, default: (candidate, [])].items.append(item)
                }
            }

            // The data of an orphan's helpers (com.vendor.app.ShipIt) goes with the orphan itself.
            for key in groups.keys.sorted(by: { $0.count > $1.count }) {
                guard let parent = Self.appID(ofHelper: key), groups[parent] != nil,
                      let helper = groups.removeValue(forKey: key) else { continue }
                groups[parent]?.items += helper.items
            }

            return groups.map { key, value in
                OrphanAppGroup(
                    id: key,
                    appName: value.match.displayName,
                    bundleHint: value.match.bundleID,
                    status: value.match.status,
                    rationale: value.match.reason,
                    items: value.items
                )
            }
            .filter { $0.totalSize >= 4_096 }
            .sorted { $0.totalSize > $1.totalSize }
        }.value
    }

    // MARK: - Matching

    private struct Candidate {
        let groupKey: String
        let displayName: String
        let bundleID: String?
        let status: OrphanStatus
        let reason: String
    }

    /// The name to look up for an entry. macOS names the containers of iPhone and iPad apps with a
    /// UUID and keeps the bundle ID in a file inside; without that there's nothing to go on, so nil.
    private static func ownerName(of entry: URL) -> String? {
        let name = entry.lastPathComponent
        guard UUID(uuidString: name) != nil else { return name }
        let metadata = NSDictionary(
            contentsOf: entry.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
        )
        return metadata?["MCMMetadataIdentifier"] as? String
    }

    /// `com.vendor.app` for `com.vendor.app.ShipIt`, or nil for an ID that isn't clearly a helper's.
    /// Any other longer ID may be another app: `io.github.bob.editor` isn't a part of `io.github.bob`.
    private static func appID(ofHelper id: String) -> String? {
        for suffix in [".shipit", ".helper", ".launcher", ".updater", ".loginitem"] where id.hasSuffix(suffix) {
            return String(id.dropLast(suffix.count))
        }
        return nil
    }

    private static let fileSuffixes = [".savedstate", ".plist", ".lssharedfilelist", ".binarycookies", ".log"]

    /// Makers of code that many apps carry inside them (image caches, crash reporters, analytics).
    /// It names its folders after itself, so nothing tells which app one belongs to.
    private static let sharedLibraryVendors: Set<String> = [
        "com.alamofire", "com.amplitude", "com.bugsnag", "com.crashlytics", "com.datadoghq", "com.firebase",
        "com.hackemist", "com.launchdarkly", "com.mixpanel", "com.onevcat", "com.plausiblelabs", "com.posthog",
        "com.revenuecat", "com.segment", "io.sentry", "org.sparkle-project"
    ]

    /// Nil when the entry is Apple's, or belongs to something installed.
    private static func evaluateCandidate(name: String, index: InstalledSoftwareIndex) -> Candidate? {
        var cleaned = name
        while let suffix = fileSuffixes.first(where: { cleaned.lowercased().hasSuffix($0) }) {
            // An app's own ID can end like this too.
            if index.isInUse(bundleID: cleaned) { return nil }
            cleaned = String(cleaned.dropLast(suffix.count))
        }
        let lower = cleaned.lowercased()
        let norm = InstalledSoftwareIndex.normalized(cleaned)
        guard !norm.isEmpty, !index.isApples(name: cleaned) else { return nil }
        if lower.hasPrefix("org.macos") || lower.hasPrefix("system.") || lower.hasPrefix("com.openssh") { return nil }
        if protectedIdentifiers.contains(norm) { return nil }
        let parts = cleaned.components(separatedBy: CharacterSet.alphanumerics.inverted)
        if parts.contains(where: { $0.count >= 3 && protectedIdentifiers.contains($0.lowercased()) }) { return nil }

        if index.isInUse(bundleID: cleaned) { return nil }

        let (bundleID, _) = InstalledSoftwareIndex.strippingContainerPrefixes(cleaned)
        if isClearBundleID(bundleID) {
            let components = bundleID.split(separator: ".").map(String.init)
            let vendor = InstalledSoftwareIndex.vendorPrefix(of: bundleID) ?? bundleID
            if sharedLibraryVendors.contains(vendor) {
                return Candidate(
                    groupKey: bundleID.lowercased(),
                    displayName: bundleID,
                    bundleID: bundleID,
                    status: .unknown,
                    reason: "Made by code from '\(vendor)' that many apps carry inside them, so it may be in use."
                )
            }
            let product = components.dropFirst(vendor.split(separator: ".").count).first ?? components.last ?? bundleID
            return Candidate(
                groupKey: bundleID.lowercased(),
                displayName: product
                    .replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "_", with: " ")
                    .capitalized,
                bundleID: bundleID,
                status: .likelyOrphaned,
                reason: "No installed app has the bundle ID '\(bundleID)', and none is from '\(vendor)'."
            )
        }

        guard !index.isInUse(name: cleaned) else { return nil }
        return Candidate(
            groupKey: "name:\(norm)",
            displayName: cleaned,
            bundleID: nil,
            status: .unknown,
            reason: "No installed app matches '\(cleaned)', but the name doesn't say what made it."
        )
    }

    private static let topLevelDomains: Set<String> = [
        "com", "org", "net", "io", "app", "dev", "co", "me", "ai", "edu", "gov", "info", "tv", "xyz", "tech", "sh",
        "gg", "au", "at", "be", "br", "ca", "ch", "cn", "cz", "de", "dk", "es", "eu", "fi", "fr", "im", "in", "it",
        "jp", "kr", "nl", "no", "nz", "pl", "ru", "se", "tw", "uk", "us"
    ]

    /// A full reverse-DNS name such as `com.vendor.app`. Shorter ones, such as `io.sentry`, are
    /// often a library's folder shared by many apps.
    static func isClearBundleID(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, topLevelDomains.contains(parts[0].lowercased()) else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }
}
