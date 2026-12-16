import AppKit
import Foundation

/// Localized strings of Chrome's remote-debugging prompt for one Chrome UI locale.
public struct LocalizedPromptStrings: Equatable {
    public let locale: String
    public let title: String
    public let allow: String
    public let cancel: String
    public let turnOff: String

    public init(locale: String, title: String, allow: String, cancel: String, turnOff: String) {
        self.locale = locale
        self.title = title
        self.allow = allow
        self.cancel = cancel
        self.turnOff = turnOff
    }

    /// Built-in fallback used only when Chrome's installed locale.pak files cannot be read.
    public static let english = LocalizedPromptStrings(
        locale: "en",
        title: "Allow remote debugging?",
        allow: "Allow",
        cancel: "Cancel",
        turnOff: "Turn off in settings")
}

/// Localized strings chosen for an observed AXSheet title, plus how they were obtained.
public struct PromptLocalization: Equatable {
    public let strings: LocalizedPromptStrings
    /// True when the observed sheet title matched `strings.title` (raw or normalized).
    public let titleMatched: Bool
    /// `"pak"` when resolved from an installed Chrome `<locale>.lproj/locale.pak`;
    /// `"english_fallback"` when no locale data was available.
    public let source: String
}

public protocol PromptLocalizationProviding {
    /// Returns the localized prompt strings for the observed Chrome AXSheet title. Self-calibrating:
    /// installed locale packs are matched against the observed title so no brittle language-tag
    /// table is required to find the active Chrome locale.
    func localization(forObservedTitle title: String) -> PromptLocalization
    /// Variant allowing callers to avoid scanning every installed locale pack for non-alert sheets
    /// (such as Print or Save dialogs) whose title will never match the remote-debugging prompt.
    func localization(forObservedTitle title: String, allowFullScan: Bool) -> PromptLocalization
    /// Locale currently selected (e.g. `zh_CN`), for diagnostics.
    var activeLocaleName: String? { get }
}

public extension PromptLocalizationProviding {
    func localization(forObservedTitle title: String, allowFullScan: Bool) -> PromptLocalization {
        localization(forObservedTitle: title)
    }
}

/// Used when no Chrome locale packs are available (tests, missing installation).
public struct EnglishPromptLocalization: PromptLocalizationProviding {
    public init() {}

    public func localization(forObservedTitle title: String) -> PromptLocalization {
        let matched = PromptLocator.titlesEqual(title, LocalizedPromptStrings.english.title)
        return PromptLocalization(
            strings: .english, titleMatched: matched, source: "english_fallback")
    }

    public var activeLocaleName: String? { "en" }
}

/// Reads Chrome's installed `locale.pak` files (DataPack v5) and resolves the prompt's title,
/// Allow/Cancel and "Turn off in settings" strings for the active Chrome UI locale.
///
/// * English message IDs are discovered at runtime by matching the English source strings in
///   `en.lproj/locale.pak` — no hardcoded message IDs.
/// * The active locale is chosen from Chrome's per-app `AppleLanguages` defaults when it maps to
///   an installed lproj, and otherwise (or when the observed title disagrees) self-calibrated by
///   matching the observed AXSheet title against the localized titles of all installed packs.
/// * Aliases in the DataPack alias table (e.g. French/Russian/Italian/Vietnamese `Cancel`) are
///   resolved by `DataPack.string(for:)`.
public final class ChromeLocalizationCatalog: PromptLocalizationProviding {
    public static let shared = ChromeLocalizationCatalog()

    private let lock = NSLock()
    private let bundleIdentifier: String?
    private let preferredBundleURL: URL?
    private let explicitResourcesRoot: URL?
    private var resourcesRoots: [URL]
    private let languageTagsProvider: () -> [String]

    private var selectedRoot: URL?
    private var availableLocaleNames: [String] = []
    private var englishIDs: MessageIDs?
    private var englishLoaded = false
    private var localeStringsCache: [String: LocalizedPromptStrings?] = [:]
    private var activeLocale: String?
    private var titleLocaleCache: [String: String] = [:]
    private var unmatchedTitles: Set<String> = []
    private var hasTriedPreferred = false
    private var lastChromePID: pid_t = 0

    private struct MessageIDs {
        let title: [UInt16]
        let allow: [UInt16]
        let cancel: [UInt16]
        let turnOff: [UInt16]
    }

    private enum EnglishMessages {
        static let title = "Allow remote debugging?"
        static let allow = "Allow"
        static let cancel = "Cancel"
        static let turnOff = "Turn off in settings"
    }

    public init(
        bundleIdentifier: String? = nil,
        bundleURL: URL? = nil,
        resourcesRoot: URL? = nil,
        languageTagsProvider: (() -> [String])? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.preferredBundleURL = bundleURL
        self.explicitResourcesRoot = resourcesRoot
        if let resourcesRoot {
            self.resourcesRoots = [resourcesRoot]
        } else {
            self.resourcesRoots = ChromeLocalizationCatalog.discoverResourcesRoots(
                forBundleIdentifier: bundleIdentifier,
                bundleURL: bundleURL)
        }
        if let languageTagsProvider {
            self.languageTagsProvider = languageTagsProvider
        } else {
            let targetBundleID = bundleIdentifier ?? ChromeChannel.stable.bundleIdentifier
            self.languageTagsProvider = {
                ChromeLocalizationCatalog.chromeLanguageTags(forBundleIdentifier: targetBundleID)
            }
        }
    }

    /// Re-reads Chrome's preferred language and framework resource roots when Chrome restarts
    /// (e.g. after a Chrome background update or per-app language change).
    public func refreshIfNeeded(forChromePID pid: pid_t, bundleURL: URL? = nil) {
        guard pid > 0 else { return }
        withLock {
            guard lastChromePID != pid else { return }
            let hadPrevious = lastChromePID != 0
            lastChromePID = pid
            guard hadPrevious else { return }
            hasTriedPreferred = false
            activeLocale = nil
            unmatchedTitles.removeAll()
            if explicitResourcesRoot == nil {
                let updatedRoots = Self.discoverResourcesRoots(
                    forBundleIdentifier: bundleIdentifier,
                    bundleURL: bundleURL ?? preferredBundleURL)
                if updatedRoots != resourcesRoots {
                    resourcesRoots = updatedRoots
                    selectedRoot = nil
                    availableLocaleNames = []
                    englishIDs = nil
                    englishLoaded = false
                    localeStringsCache.removeAll()
                    titleLocaleCache.removeAll()
                }
            }
        }
    }

    public var activeLocaleName: String? {
        withLock { activeLocale }
    }

    /// Localized prompt strings for an installed locale name (e.g. `en`, `zh_CN`, `fr`).
    public func strings(forLocale locale: String) -> LocalizedPromptStrings? {
        withLock {
            guard loadEnglishIDsLocked() != nil else { return nil }
            return loadedLocaleStringsLocked(locale)
        }
    }

    public var installedLocaleNames: [String] {
        withLock {
            guard loadEnglishIDsLocked() != nil else { return [] }
            return availableLocaleNames
        }
    }

    public func localization(forObservedTitle title: String) -> PromptLocalization {
        localization(forObservedTitle: title, allowFullScan: true)
    }

    public func localization(forObservedTitle title: String, allowFullScan: Bool) -> PromptLocalization {
        withLock {
            guard loadEnglishIDsLocked() != nil else {
                return EnglishPromptLocalization().localization(forObservedTitle: title)
            }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)

            // 1. Currently active locale already matches the observed sheet title.
            if let active = activeLocale, let strings = loadedLocaleStringsLocked(active),
                PromptLocator.titlesEqual(strings.title, trimmed)
            {
                return PromptLocalization(strings: strings, titleMatched: true, source: "pak")
            }

            // 2. Initial guess from Chrome's per-app AppleLanguages (e.g. zh-Hans-SG → zh_CN).
            if !hasTriedPreferred {
                hasTriedPreferred = true
                let available = Set(availableLocaleNames)
                for tag in languageTagsProvider() {
                    for candidate in Self.localeCandidates(forLanguageTag: tag, available: available) {
                        guard let strings = loadedLocaleStringsLocked(candidate) else { continue }
                        activeLocale = candidate
                        if PromptLocator.titlesEqual(strings.title, trimmed) {
                            return PromptLocalization(strings: strings, titleMatched: true, source: "pak")
                        }
                        break
                    }
                    if activeLocale != nil { break }
                }
            }

            // 3. Self-calibrate: find the installed locale whose title matches the observed sheet.
            if let cachedLocale = titleLocaleCache[trimmed], let strings = loadedLocaleStringsLocked(cachedLocale) {
                activeLocale = cachedLocale
                return PromptLocalization(strings: strings, titleMatched: true, source: "pak")
            }
            if allowFullScan, !trimmed.isEmpty, !unmatchedTitles.contains(trimmed) {
                for name in availableLocaleNames {
                    guard let strings = loadedLocaleStringsLocked(name) else { continue }
                    if PromptLocator.titlesEqual(strings.title, trimmed) {
                        titleLocaleCache[trimmed] = name
                        activeLocale = name
                        return PromptLocalization(strings: strings, titleMatched: true, source: "pak")
                    }
                }
                unmatchedTitles.insert(trimmed)
            }

            // 4. No title match: still provide the active locale's strings (button labels may
            //    match), else the English pack, else the built-in English fallback.
            if let active = activeLocale, let strings = loadedLocaleStringsLocked(active) {
                return PromptLocalization(strings: strings, titleMatched: false, source: "pak")
            }
            if let strings = loadedLocaleStringsLocked("en") {
                let matched = PromptLocator.titlesEqual(strings.title, trimmed)
                return PromptLocalization(strings: strings, titleMatched: matched, source: "pak")
            }
            return EnglishPromptLocalization().localization(forObservedTitle: trimmed)
        }
    }

    // MARK: - Locale tag mapping

    /// Reads Chrome's per-app language list (set via System Settings → Language & Region →
    /// Applications → Google Chrome / Beta / Dev / Canary), which macOS stores in the app's
    /// defaults domain.
    public static func chromeLanguageTags(
        forBundleIdentifier bundleIdentifier: String = ChromeChannel.stable.bundleIdentifier
    ) -> [String] {
        let key = "AppleLanguages" as CFString
        let domain = bundleIdentifier as CFString
        if let values = CFPreferencesCopyAppValue(key, domain) as? [String], !values.isEmpty {
            return values
        }
        return []
    }

    static let chromeBundleIdentifier = ChromeChannel.stable.bundleIdentifier

    /// Maps a macOS language tag such as `zh-Hans-SG`, `ja-JP`, `en-GB`, `es-419` to candidate
    /// Chrome lproj names present in `available`. This is only an initial guess: the observed
    /// AXSheet title is matched against all installed packs and wins over this mapping.
    public static func localeCandidates(forLanguageTag tag: String, available: Set<String>) -> [String] {
        let cleaned = tag.replacingOccurrences(of: "_", with: "-")
        let parts = cleaned.split(separator: "-").map(String.init)
        guard let language = parts.first?.lowercased(), !language.isEmpty else { return [] }
        let rest = parts.dropFirst()
        let region = rest.first {
            ($0.count == 2 && $0.allSatisfy(\.isLetter)) || ($0.count == 3 && $0.allSatisfy(\.isNumber))
        }?.uppercased()
        let hasHant = rest.contains { $0.lowercased() == "hant" }
        let hasHans = rest.contains { $0.lowercased() == "hans" }

        var candidates: [String] = []
        func add(_ name: String) {
            if available.contains(name), !candidates.contains(name) { candidates.append(name) }
        }

        if language == "zh" {
            let traditionalRegions: Set<String> = ["TW", "HK", "MO"]
            if hasHant || (region.map { traditionalRegions.contains($0) } ?? false) {
                add("zh_TW")
            } else if hasHans || region != nil {
                add("zh_CN")
            }
            add("zh_TW")
            add("zh_CN")
            return candidates
        }
        if let region {
            if language == "es", region == "419" { add("es_419") }
            if language == "pt", region == "BR" { add("pt_BR") }
            if language == "pt", region == "PT" { add("pt_PT") }
            add("\(language)_\(region)")
        }
        if language == "nb" || language == "no" { add("nb") }
        add(language)
        return candidates
    }

    // MARK: - Discovery

    /// Finds `Google Chrome Framework.framework/Versions/<ver>/Resources` directories from the
    /// installed/running Google Chrome apps (`Versions/Current` first, then versioned dirs).
    /// When `bundleIdentifier` or `bundleURL` is specified, that channel's bundle is searched
    /// first, followed by other installed Chrome channels as fallback.
    public static func discoverResourcesRoots(
        forBundleIdentifier bundleIdentifier: String? = nil,
        bundleURL: URL? = nil
    ) -> [URL] {
        var appURLs: [URL] = []
        var seenAppPaths = Set<String>()
        func addApp(_ url: URL?) {
            guard let url else { return }
            let path = url.standardizedFileURL.path
            if seenAppPaths.insert(path).inserted {
                appURLs.append(url)
            }
        }

        addApp(bundleURL)

        var orderedBundleIDs: [String] = []
        if let bundleIdentifier {
            orderedBundleIDs.append(bundleIdentifier)
        }
        for channel in ChromeChannel.allCases where !orderedBundleIDs.contains(channel.bundleIdentifier) {
            orderedBundleIDs.append(channel.bundleIdentifier)
        }

        for id in orderedBundleIDs {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                addApp(app.bundleURL)
            }
            addApp(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id))
            if let channel = ChromeChannel(bundleIdentifier: id) {
                addApp(URL(fileURLWithPath: channel.defaultAppPath))
            }
        }

        var roots: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            guard FileManager.default.fileExists(
                atPath: url.appendingPathComponent("en.lproj/locale.pak").path)
            else { return }
            let path = url.standardizedFileURL.path
            if seen.insert(path).inserted { roots.append(url) }
        }
        for app in appURLs {
            let frameworksDir = app.appendingPathComponent("Contents/Frameworks", isDirectory: true)
            var frameworkURLs = [
                frameworksDir.appendingPathComponent("Google Chrome Framework.framework", isDirectory: true)
            ]
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: frameworksDir.path) {
                for entry in entries.sorted()
                where entry.hasSuffix(".framework") && entry != "Google Chrome Framework.framework"
                {
                    frameworkURLs.append(frameworksDir.appendingPathComponent(entry, isDirectory: true))
                }
            }
            for framework in frameworkURLs {
                let versions = framework.appendingPathComponent("Versions", isDirectory: true)
                add(versions.appendingPathComponent("Current").appendingPathComponent("Resources"))
                if let names = try? FileManager.default.contentsOfDirectory(atPath: versions.path) {
                    for name in names.sorted(by: >) where name != "Current" {
                        add(versions.appendingPathComponent(name).appendingPathComponent("Resources"))
                    }
                }
            }
        }
        return roots
    }

    // MARK: - Loading (lock held)

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func loadEnglishIDsLocked() -> MessageIDs? {
        if englishLoaded { return englishIDs }
        englishLoaded = true
        let wanted: Set<String> = [
            EnglishMessages.title, EnglishMessages.allow, EnglishMessages.cancel, EnglishMessages.turnOff,
        ]
        for root in resourcesRoots {
            let enURL = root.appendingPathComponent("en.lproj/locale.pak")
            guard let data = try? Data(contentsOf: enURL, options: .mappedIfSafe),
                let pack = try? DataPack(data: data)
            else {
                continue
            }
            var matches: [String: [UInt16]] = [:]
            for id in pack.resourceIDs + pack.aliasIDs {
                guard let value = pack.string(for: id), wanted.contains(value) else { continue }
                matches[value, default: []].append(id)
            }
            guard let title = matches[EnglishMessages.title]?.sorted(),
                let allow = matches[EnglishMessages.allow]?.sorted(),
                let cancel = matches[EnglishMessages.cancel]?.sorted(),
                let turnOff = matches[EnglishMessages.turnOff]?.sorted(),
                !title.isEmpty, !allow.isEmpty, !cancel.isEmpty, !turnOff.isEmpty
            else { continue }
            englishIDs = MessageIDs(title: title, allow: allow, cancel: cancel, turnOff: turnOff)
            selectedRoot = root
            availableLocaleNames = Self.baseLocaleNames(in: root)
            return englishIDs
        }
        return nil
    }

    private static func baseLocaleNames(in resourcesRoot: URL) -> [String] {
        let fm = FileManager.default
        let skippedSuffixes = ["_FEMININE", "_MASCULINE", "_NEUTER"]
        guard let entries = try? fm.contentsOfDirectory(atPath: resourcesRoot.path) else { return [] }
        var names: [String] = []
        for entry in entries where entry.hasSuffix(".lproj") {
            let name = String(entry.dropLast(".lproj".count))
            if skippedSuffixes.contains(where: { name.hasSuffix($0) }) { continue }
            let pak = resourcesRoot.appendingPathComponent(entry).appendingPathComponent("locale.pak")
            if fm.fileExists(atPath: pak.path) { names.append(name) }
        }
        return names.sorted()
    }

    private func loadedLocaleStringsLocked(_ name: String) -> LocalizedPromptStrings? {
        if let cached = localeStringsCache[name] { return cached }
        guard let root = selectedRoot, let ids = englishIDs else {
            localeStringsCache[name] = LocalizedPromptStrings?.none
            return nil
        }
        let pakURL = root.appendingPathComponent("\(name).lproj").appendingPathComponent("locale.pak")
        guard let data = try? Data(contentsOf: pakURL, options: .mappedIfSafe),
            let pack = try? DataPack(data: data)
        else {
            localeStringsCache[name] = LocalizedPromptStrings?.none
            return nil
        }
        func resolve(_ candidates: [UInt16]) -> String? {
            for id in candidates {
                if let value = pack.string(for: id)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !value.isEmpty
                {
                    return value
                }
            }
            return nil
        }
        guard let title = resolve(ids.title), let allow = resolve(ids.allow),
            let cancel = resolve(ids.cancel)
        else {
            localeStringsCache[name] = LocalizedPromptStrings?.none
            return nil
        }
        let turnOff = resolve(ids.turnOff) ?? ""
        let strings = LocalizedPromptStrings(
            locale: name, title: title, allow: allow, cancel: cancel, turnOff: turnOff)
        localeStringsCache[name] = .some(strings)
        return strings
    }
}
