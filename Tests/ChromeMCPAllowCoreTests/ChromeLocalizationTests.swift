import XCTest
@testable import ChromeMCPAllowCore

final class ChromeLocalizationTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDirectory("localization")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - Locale tag mapping

    func testLocaleCandidatesMapMacOSLanguageTags() {
        let available: Set<String> = [
            "en", "en_GB", "zh_CN", "zh_TW", "ja", "ko", "de", "fr", "es", "es_419",
            "pt_BR", "pt_PT", "ar", "ru", "nb",
        ]
        func first(_ tag: String) -> String? {
            ChromeLocalizationCatalog.localeCandidates(forLanguageTag: tag, available: available).first
        }
        XCTAssertEqual(first("zh-Hans-SG"), "zh_CN")
        XCTAssertEqual(first("zh-Hans"), "zh_CN")
        XCTAssertEqual(first("zh-CN"), "zh_CN")
        XCTAssertEqual(first("zh-Hant-TW"), "zh_TW")
        XCTAssertEqual(first("zh-TW"), "zh_TW")
        XCTAssertEqual(first("zh-Hant-HK"), "zh_TW")
        XCTAssertEqual(first("ja-JP"), "ja")
        XCTAssertEqual(first("ko-KR"), "ko")
        XCTAssertEqual(first("de-DE"), "de")
        XCTAssertEqual(first("fr-FR"), "fr")
        XCTAssertEqual(first("ar-SA"), "ar")
        XCTAssertEqual(first("es-419"), "es_419")
        XCTAssertEqual(first("pt-BR"), "pt_BR")
        XCTAssertEqual(first("pt-PT"), "pt_PT")
        XCTAssertEqual(first("en-GB"), "en_GB")
        XCTAssertEqual(first("en-US"), "en")
        XCTAssertEqual(first("nb-NO"), "nb")
        XCTAssertNil(first("xx-YY"))
    }

    // MARK: - Synthetic locale.pak fixtures

    /// Uses synthetic message IDs (101-104) that differ from real Chrome IDs to prove IDs are
    /// resolved at runtime from English source strings, not hardcoded.
    private func makeSyntheticResources() throws -> URL {
        let root = tempDir.appendingPathComponent("Resources", isDirectory: true)
        let en = SyntheticDataPackSpec(resources: [
            101: "Allow remote debugging?",
            102: "Allow",
            103: "Cancel",
            104: "Turn off in settings",
        ])
        let zhCN = SyntheticDataPackSpec(resources: [
            101: "要允许远程调试吗？",
            102: "允许",
            103: "取消",
            104: "在“设置”中关闭",
        ])
        let fr = SyntheticDataPackSpec(
            resources: [
                101: "Autoriser le débogage à distance\u{00A0}?",
                102: "Autoriser",
                104: "Désactiver dans les paramètres",
                20: "Annuler",
            ],
            aliases: [103: 20])  // Cancel is an alias to another entry, like real fr locale.pak
        let ja = SyntheticDataPackSpec(resources: [
            101: "リモート デバッグを許可しますか？",
            102: "許可する",
            103: "キャンセル",
            104: "[設定] でオフにする",
        ])
        try writeFixtureLocalePaks(root: root, paks: ["en": en, "zh_CN": zhCN, "fr": fr, "ja": ja])
        return root
    }

    func testCatalogCalibratesFromObservedTitleAndResolvesAliases() throws {
        let root = try makeSyntheticResources()
        // Unknown/unsupported language tags: calibration must rely on the observed sheet title.
        let catalog = ChromeLocalizationCatalog(resourcesRoot: root, languageTagsProvider: { ["xx-YY"] })
        XCTAssertEqual(catalog.installedLocaleNames, ["en", "fr", "ja", "zh_CN"])

        let chinese = catalog.localization(forObservedTitle: "要允许远程调试吗？")
        XCTAssertEqual(chinese.source, "pak")
        XCTAssertTrue(chinese.titleMatched)
        XCTAssertEqual(chinese.strings.locale, "zh_CN")
        XCTAssertEqual(chinese.strings.allow, "允许")
        XCTAssertEqual(chinese.strings.cancel, "取消")
        XCTAssertEqual(chinese.strings.turnOff, "在“设置”中关闭")

        // French title self-calibrates to fr; Cancel resolves through the alias table.
        let french = catalog.localization(forObservedTitle: "Autoriser le débogage à distance\u{00A0}?")
        XCTAssertEqual(french.source, "pak")
        XCTAssertTrue(french.titleMatched)
        XCTAssertEqual(french.strings.locale, "fr")
        XCTAssertEqual(french.strings.allow, "Autoriser")
        XCTAssertEqual(french.strings.cancel, "Annuler")
        XCTAssertEqual(catalog.strings(forLocale: "fr")?.cancel, "Annuler")

        // Unknown title keeps active locale strings (source pak) with titleMatched false.
        let unknown = catalog.localization(forObservedTitle: "Some new dialog")
        XCTAssertEqual(unknown.source, "pak")
        XCTAssertFalse(unknown.titleMatched)
        XCTAssertEqual(unknown.strings.locale, "fr")
    }

    func testCatalogUsesPreferredLanguageMappingWhenTitleMatches() throws {
        let root = try makeSyntheticResources()
        let zhCatalog = ChromeLocalizationCatalog(
            resourcesRoot: root, languageTagsProvider: { ["zh-Hans-SG", "en", "en-US"] })
        let zh = zhCatalog.localization(forObservedTitle: "要允许远程调试吗？")
        XCTAssertEqual(zh.strings.locale, "zh_CN")
        XCTAssertEqual(zh.source, "pak")
        XCTAssertTrue(zh.titleMatched)
        XCTAssertEqual(zhCatalog.activeLocaleName, "zh_CN")

        let jaCatalog = ChromeLocalizationCatalog(
            resourcesRoot: root, languageTagsProvider: { ["ja-JP", "en", "en-US"] })
        let ja = jaCatalog.localization(forObservedTitle: "リモート デバッグを許可しますか？")
        XCTAssertEqual(ja.strings.locale, "ja")
        XCTAssertEqual(ja.strings.allow, "許可する")
        XCTAssertEqual(ja.strings.cancel, "キャンセル")
        XCTAssertTrue(ja.titleMatched)
        XCTAssertEqual(ja.source, "pak")
    }

    func testCatalogFallsBackToEnglishWithoutResources() {
        let missingRoot = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)
        let catalog = ChromeLocalizationCatalog(resourcesRoot: missingRoot, languageTagsProvider: { ["ja-JP"] })
        XCTAssertNil(catalog.strings(forLocale: "ja"))
        let english = catalog.localization(forObservedTitle: "Allow remote debugging?")
        XCTAssertEqual(english.strings, .english)
        XCTAssertTrue(english.titleMatched)
        XCTAssertEqual(english.source, "english_fallback")
        let localized = catalog.localization(forObservedTitle: "リモート デバッグを許可しますか？")
        XCTAssertFalse(localized.titleMatched)
        XCTAssertEqual(localized.source, "english_fallback")
    }

    // MARK: - Installed Chrome locale.pak files (optional; runs when Chrome is installed)

    private func installedChromeCatalog(tags: [String] = []) -> ChromeLocalizationCatalog? {
        guard let root = ChromeLocalizationCatalog.discoverResourcesRoots().first else { return nil }
        return ChromeLocalizationCatalog(resourcesRoot: root, languageTagsProvider: { tags })
    }

    private let realExpectations: [(locale: String, title: String, allow: String, cancel: String)] = [
        ("en", "Allow remote debugging?", "Allow", "Cancel"),
        ("zh_CN", "要允许远程调试吗？", "允许", "取消"),
        ("zh_TW", "允許遠端偵錯嗎？", "允許", "取消"),
        ("ja", "リモート デバッグを許可しますか？", "許可する", "キャンセル"),
        ("ko", "원격 디버깅을 허용하시겠습니까?", "허용", "취소"),
        ("de", "Remote-Fehlerbehebung zulassen?", "Zulassen", "Abbrechen"),
        ("fr", "Autoriser le débogage à distance\u{00A0}?", "Autoriser", "Annuler"),
        ("es", "¿Permitir depuración remota?", "Permitir", "Cancelar"),
        ("ar", "السماح بتصحيح الأخطاء عن بُعد؟", "سماح", "إلغاء"),
        ("ru", "Разрешить удаленную отладку?", "Разрешить", "Отмена"),
        ("it", "Vuoi consentire il debug remoto?", "Consenti", "Annulla"),
        ("vi", "Cho phép gỡ lỗi từ xa?", "Cho phép", "Huỷ"),
    ]

    func testInstalledChromePaksResolvePromptStringsAcrossLocales() throws {
        guard let catalog = installedChromeCatalog() else {
            throw XCTSkip("Google Chrome is not installed; skipping installed locale.pak checks")
        }
        for expected in realExpectations {
            let strings = try XCTUnwrap(
                catalog.strings(forLocale: expected.locale), "missing locale \(expected.locale)")
            XCTAssertEqual(strings.title, expected.title, "title \(expected.locale)")
            XCTAssertEqual(strings.allow, expected.allow, "allow \(expected.locale)")
            XCTAssertEqual(strings.cancel, expected.cancel, "cancel \(expected.locale)")
            XCTAssertFalse(strings.turnOff.isEmpty, "turnOff \(expected.locale)")
        }
        // Aliased Cancel entries: fr/ru/it/vi resolve via the alias table (ID 1436 is an alias).
        XCTAssertEqual(catalog.strings(forLocale: "fr")?.cancel, "Annuler")
        XCTAssertEqual(catalog.strings(forLocale: "ru")?.cancel, "Отмена")
        XCTAssertEqual(catalog.strings(forLocale: "it")?.cancel, "Annulla")
        XCTAssertEqual(catalog.strings(forLocale: "vi")?.cancel, "Huỷ")
    }

    func testInstalledChromeCatalogSelfCalibratesForEveryTestedLocale() throws {
        guard let catalog = installedChromeCatalog(tags: []) else {
            throw XCTSkip("Google Chrome is not installed; skipping installed locale.pak checks")
        }
        for expected in realExpectations {
            let result = catalog.localization(forObservedTitle: expected.title)
            XCTAssertEqual(result.source, "pak", "source \(expected.locale)")
            XCTAssertTrue(result.titleMatched, "title matched \(expected.locale)")
            XCTAssertEqual(result.strings.locale, expected.locale)
            XCTAssertEqual(result.strings.allow, expected.allow)
            XCTAssertEqual(result.strings.cancel, expected.cancel)
        }
        // Observed title with NBSP vs narrow/regular space differences matches via normalization.
        let trimmed = catalog.localization(forObservedTitle: "Autoriser le débogage à distance ?")
        XCTAssertTrue(trimmed.titleMatched)
        XCTAssertEqual(trimmed.strings.locale, "fr")
    }

    func testInstalledChromeCatalogUsesPerAppLanguageTags() throws {
        guard let zhCatalog = installedChromeCatalog(tags: ["zh-Hans-SG", "en", "en-US"]) else {
            throw XCTSkip("Google Chrome is not installed; skipping installed locale.pak checks")
        }
        let zh = zhCatalog.localization(forObservedTitle: "要允许远程调试吗？")
        XCTAssertEqual(zh.strings.locale, "zh_CN")
        XCTAssertEqual(zh.source, "pak")
        XCTAssertTrue(zh.titleMatched)
        XCTAssertEqual(zh.strings.allow, "允许")
        XCTAssertEqual(zh.strings.cancel, "取消")
        XCTAssertEqual(zhCatalog.activeLocaleName, "zh_CN")

        guard let jaCatalog = installedChromeCatalog(tags: ["ja-JP", "en", "en-US"]) else { return }
        let ja = jaCatalog.localization(forObservedTitle: "リモート デバッグを許可しますか？")
        XCTAssertEqual(ja.strings.locale, "ja")
        XCTAssertEqual(ja.source, "pak")
        // Unknown title still yields localized button strings for the preferred locale.
        let unknownTitle = jaCatalog.localization(forObservedTitle: "Something unexpected")
        XCTAssertFalse(unknownTitle.titleMatched)
        XCTAssertEqual(unknownTitle.source, "pak")
        XCTAssertEqual(unknownTitle.strings.locale, "ja")
        XCTAssertEqual(unknownTitle.strings.allow, "許可する")
    }

    func testNonAlertSheetSkipsFullLocaleScanAndRefreshResetsOnChromeRestart() throws {
        let root = try makeSyntheticResources()
        var preferred = ["zh-Hans-SG"]
        let catalog = ChromeLocalizationCatalog(resourcesRoot: root, languageTagsProvider: { preferred })

        // With allowFullScan == false, a Japanese title does not trigger scanning all packs when
        // preferred locale is zh_CN.
        let skipped = catalog.localization(forObservedTitle: "リモート デバッグを許可しますか？", allowFullScan: false)
        XCTAssertFalse(skipped.titleMatched)
        XCTAssertEqual(skipped.strings.locale, "zh_CN")

        // When Chrome restarts with a new PID after the user changed Chrome's language to ja-JP,
        // refreshIfNeeded resets preferred locale resolution.
        catalog.refreshIfNeeded(forChromePID: 1001)
        preferred = ["ja-JP"]
        catalog.refreshIfNeeded(forChromePID: 2002)

        let refreshed = catalog.localization(forObservedTitle: "リモート デバッグを許可しますか？", allowFullScan: false)
        XCTAssertTrue(refreshed.titleMatched)
        XCTAssertEqual(refreshed.strings.locale, "ja")
    }

    func testInstalledChromeDevPaksResolveWhenInstalled() throws {
        guard FileManager.default.fileExists(atPath: ChromeChannel.dev.defaultAppPath) else {
            throw XCTSkip("Google Chrome Dev is not installed; skipping Chrome Dev locale.pak check")
        }
        let roots = ChromeLocalizationCatalog.discoverResourcesRoots(
            forBundleIdentifier: ChromeChannel.dev.bundleIdentifier)
        let firstRoot = try XCTUnwrap(roots.first)
        XCTAssertTrue(
            firstRoot.path.contains("Google Chrome Dev.app"),
            "expected Chrome Dev resources root first, got \(firstRoot.path)")
        let catalog = ChromeLocalizationCatalog(
            bundleIdentifier: ChromeChannel.dev.bundleIdentifier,
            resourcesRoot: firstRoot,
            languageTagsProvider: { [] })
        let en = try XCTUnwrap(catalog.strings(forLocale: "en"))
        XCTAssertEqual(en.title, "Allow remote debugging?")
        XCTAssertEqual(en.allow, "Allow")
        XCTAssertEqual(en.cancel, "Cancel")
        XCTAssertFalse(en.turnOff.isEmpty)
    }
}
