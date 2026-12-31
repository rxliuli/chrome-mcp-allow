import ApplicationServices
import XCTest
@testable import ChromeMCPAllowCore

private func isSameNode(_ lhs: (any AXTreeNode)?, _ rhs: any AXTreeNode) -> Bool {
    guard let lhs else { return false }
    return (lhs as AnyObject) === (rhs as AnyObject)
}

/// Fixed localization provider for locator tests (production uses ChromeLocalizationCatalog).
private struct FixedLocalization: PromptLocalizationProviding {
    let strings: LocalizedPromptStrings
    let source: String
    let titleMatchOverride: Bool?

    init(strings: LocalizedPromptStrings, source: String, titleMatchOverride: Bool? = nil) {
        self.strings = strings
        self.source = source
        self.titleMatchOverride = titleMatchOverride
    }

    func localization(forObservedTitle title: String) -> PromptLocalization {
        let matched = titleMatchOverride ?? PromptLocator.titlesEqual(title, strings.title)
        return PromptLocalization(strings: strings, titleMatched: matched, source: source)
    }

    var activeLocaleName: String? { strings.locale }
}

final class PromptLocatorTests: XCTestCase {
    private func promptSheet(
        title: String = "Allow remote debugging?",
        allowTitle: String = "Allow",
        cancelTitle: String = "Cancel",
        otherTitle: String = "Turn off in settings",
        includeHeading: Bool = true,
        allowError: AXError = .success,
        cancelError: AXError = .success
    ) -> (sheet: FakeAXNode, allow: FakeAXNode, cancel: FakeAXNode, turnOff: FakeAXNode) {
        let allow = FakeAXNode(role: "AXButton", title: allowTitle, pressError: allowError)
        let cancel = FakeAXNode(role: "AXButton", title: cancelTitle, pressError: cancelError)
        let turnOff = FakeAXNode(role: "AXButton", title: otherTitle)
        var dialogChildren: [any AXTreeNode] = [
            FakeAXNode(
                role: "AXGroup",
                children: [
                    FakeAXNode(
                        role: "AXGroup",
                        children: [
                            FakeAXNode(role: "AXStaticText", title: "An external app wants full control"),
                            FakeAXNode(role: "AXStaticText", title: "Only web developers should turn this on"),
                        ]),
                ]),
            FakeAXNode(
                role: "AXGroup",
                children: [
                    FakeAXNode(
                        role: "AXGroup",
                        children: [turnOff, cancel, allow]),
                ]),
        ]
        if includeHeading {
            dialogChildren.insert(FakeAXNode(role: "AXHeading", title: title), at: 0)
        }
        let sheet = FakeAXNode(
            role: "AXSheet",
            title: title,
            children: [
                FakeAXNode(
                    role: "AXGroup",
                    subrole: "AXApplicationAlertDialog",
                    title: title,
                    children: [
                        FakeAXNode(role: "AXGroup", children: dialogChildren)
                    ])
            ])
        return (sheet, allow, cancel, turnOff)
    }

    func testLocatesSheetAndButtonsInsideSheet() {
        let parts = promptSheet()
        let window = FakeAXNode(role: "AXWindow", title: "Google Chrome", children: [parts.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertEqual(located?.sheetTitle, "Allow remote debugging?")
        // English fallback (no locale.pak available) matches the title → .title
        XCTAssertEqual(located?.matchKind, .title)
        XCTAssertEqual(located?.locale, "en")
        XCTAssertEqual(located?.allowButtonTitle, "Allow")
        XCTAssertEqual(located?.cancelButtonTitle, "Cancel")
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
        XCTAssertTrue(isSameNode(located?.cancelButton, parts.cancel))
        XCTAssertFalse(isSameNode(located?.allowButton, parts.turnOff))
    }

    func testLocatesSheetExposedThroughAXSheetsAttribute() {
        let parts = promptSheet()
        let window = FakeAXNode(role: "AXWindow", children: [], sheets: [parts.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
        XCTAssertTrue(isSameNode(located?.cancelButton, parts.cancel))
    }

    /// Chrome's tree contains ghost copies of the alert (with the same button titles) outside
    /// the AXSheet. The locator must ignore them and only press buttons from inside the sheet.
    func testIgnoresGhostAlertOutsideSheetAndPrefersSheetButtons() {
        let ghostAllow = FakeAXNode(role: "AXButton", title: "Allow")
        let ghostCancel = FakeAXNode(role: "AXButton", title: "Cancel")
        let ghostGroup = FakeAXNode(
            role: "AXGroup",
            children: [
                FakeAXNode(
                    role: "AXGroup",
                    children: [
                        FakeAXNode(role: "AXHeading", title: "Allow remote debugging?"),
                        ghostAllow,
                        ghostCancel,
                    ])
            ])
        let parts = promptSheet()
        let window = FakeAXNode(role: "AXWindow", children: [ghostGroup, parts.sheet])

        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
        XCTAssertTrue(isSameNode(located?.cancelButton, parts.cancel))
        XCTAssertFalse(isSameNode(located?.allowButton, ghostAllow))
        XCTAssertEqual(ghostAllow.pressCount, 0)
        XCTAssertEqual(ghostCancel.pressCount, 0)
    }

    func testReturnsNilWithoutPromptAndReportsObservedSheetTitles() {
        let window = FakeAXNode(
            role: "AXWindow",
            children: [
                FakeAXNode(role: "AXButton", title: "Allow"),
                FakeAXNode(role: "AXSheet", title: "Some other sheet", children: [
                    FakeAXNode(role: "AXButton", title: "Allow")
                ]),
            ])
        let scan = PromptLocator.scan(in: [window])
        XCTAssertNil(scan.prompt)
        XCTAssertEqual(scan.observedSheetTitles, ["Some other sheet"])
        XCTAssertFalse(scan.truncated)
    }

    func testSkipsMatchingSheetWithoutButtonsAndUsesLaterCopy() {
        let emptySheet = FakeAXNode(role: "AXSheet", title: "Allow remote debugging?", children: [])
        let parts = promptSheet()
        let window = FakeAXNode(role: "AXWindow", children: [emptySheet, parts.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
    }

    func testPressPropagatesAccessibilityErrorAndRecordsAction() {
        let failing = promptSheet(allowError: .cannotComplete)
        let window = FakeAXNode(role: "AXWindow", children: [failing.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertEqual(located?.allowButton?.performPress(), .cannotComplete)
        XCTAssertEqual(failing.allow.pressCount, 1)
        XCTAssertEqual(failing.cancel.pressCount, 0)
    }

    func testMatchesRealChromeSheetStructure() {
        // Shape dumped from live Chrome 159: AXSheet > AXGroup/subrole AXApplicationAlertDialog
        // > heading + 2 static texts + 3 AXPress buttons [Turn off in settings, Cancel, Allow]
        // (17 nodes total).
        let parts = promptSheet(title: "Allow remote debugging?")
        let window = FakeAXNode(role: "AXWindow", children: [parts.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
        XCTAssertTrue(isSameNode(located?.cancelButton, parts.cancel))
        XCTAssertEqual(located?.matchKind, .title)
    }

    /// Structure-first + installed locale.pak strings: localized title, Allow, Cancel and
    /// Turn off in settings resolve to the localized buttons (match=pak).
    func testLocalizedPakStringsResolvePromptAndButtons() {
        let cases: [(strings: LocalizedPromptStrings, allow: String, cancel: String, other: String)] = [
            (
                LocalizedPromptStrings(
                    locale: "zh_CN", title: "要允许远程调试吗？", allow: "允许", cancel: "取消", turnOff: "在“设置”中关闭"),
                "允许", "取消", "在“设置”中关闭"
            ),
            (
                LocalizedPromptStrings(
                    locale: "zh_TW", title: "允許遠端偵錯嗎？", allow: "允許", cancel: "取消", turnOff: "前往設定關閉"),
                "允許", "取消", "前往設定關閉"
            ),
            (
                LocalizedPromptStrings(
                    locale: "ja", title: "リモート デバッグを許可しますか？", allow: "許可する",
                    cancel: "キャンセル", turnOff: "[設定] でオフにする"),
                "許可する", "キャンセル", "[設定] でオフにする"
            ),
            (
                LocalizedPromptStrings(
                    locale: "ko", title: "원격 디버깅을 허용하시겠습니까?", allow: "허용", cancel: "취소",
                    turnOff: "설정에서 사용 중지"),
                "허용", "취소", "설정에서 사용 중지"
            ),
            (
                LocalizedPromptStrings(
                    locale: "de", title: "Remote-Fehlerbehebung zulassen?", allow: "Zulassen",
                    cancel: "Abbrechen", turnOff: "In den Einstellungen deaktivieren"),
                "Zulassen", "Abbrechen", "In den Einstellungen deaktivieren"
            ),
            (
                LocalizedPromptStrings(
                    locale: "fr", title: "Autoriser le débogage à distance\u{00A0}?", allow: "Autoriser",
                    cancel: "Annuler", turnOff: "Désactiver dans les paramètres"),
                "Autoriser", "Annuler", "Désactiver dans les paramètres"
            ),
            (
                LocalizedPromptStrings(
                    locale: "ar", title: "السماح بتصحيح الأخطاء عن بُعد؟", allow: "سماح", cancel: "إلغاء",
                    turnOff: "الإيقاف من خلال \"الإعدادات\""),
                "سماح", "إلغاء", "الإيقاف من خلال \"الإعدادات\""
            ),
        ]
        for testCase in cases {
            let parts = promptSheet(
                title: testCase.strings.title, allowTitle: testCase.allow, cancelTitle: testCase.cancel,
                otherTitle: testCase.other)
            let localization = FixedLocalization(strings: testCase.strings, source: "pak")
            let window = FakeAXNode(role: "AXWindow", children: [parts.sheet])
            let located = PromptLocator.locatePrompt(in: [window], localization: localization)
            XCTAssertEqual(located?.matchKind, .pak, "locale \(testCase.strings.locale)")
            XCTAssertEqual(located?.locale, testCase.strings.locale)
            XCTAssertTrue(isSameNode(located?.allowButton, parts.allow), "allow for \(testCase.strings.locale)")
            XCTAssertTrue(isSameNode(located?.cancelButton, parts.cancel), "cancel for \(testCase.strings.locale)")
            XCTAssertEqual(located?.allowButtonTitle, testCase.allow)
            XCTAssertEqual(located?.cancelButtonTitle, testCase.cancel)
        }
    }

    /// Structure-first: localized title with unfamiliar button labels still resolves buttons
    /// by the fixed AX order [other, Cancel, Allow].
    func testLocalizedTitleWithUnknownButtonLabelsUsesFixedButtonOrder() {
        let strings = LocalizedPromptStrings(
            locale: "zh_TW", title: "允許遠端偵錯嗎？", allow: "允許", cancel: "取消", turnOff: "前往設定關閉")
        let parts = promptSheet(
            title: strings.title, allowTitle: "繼續執行", cancelTitle: "關閉", otherTitle: "在設定中關閉")
        let window = FakeAXNode(role: "AXWindow", children: [parts.sheet])
        let located = PromptLocator.locatePrompt(
            in: [window], localization: FixedLocalization(strings: strings, source: "pak"))
        XCTAssertEqual(located?.matchKind, .pak)
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
        XCTAssertTrue(isSameNode(located?.cancelButton, parts.cancel))
        XCTAssertEqual(located?.allowButtonTitle, "繼續執行")
        XCTAssertEqual(located?.cancelButtonTitle, "關閉")
    }

    /// Unknown locale title (no pak title match): structural detection + fixed order fallback.
    func testUnknownLocaleTitleWithAlertDialogStructureFallsBackToLayout() {
        let english = promptSheet(title: "Разрешить удалённую отладку?")
        let window = FakeAXNode(role: "AXWindow", children: [english.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertEqual(located?.matchKind, .structure)
        XCTAssertTrue(isSameNode(located?.allowButton, english.allow))
        XCTAssertTrue(isSameNode(located?.cancelButton, english.cancel))

        // Title and all button labels unknown: still detected by the three-button layout.
        let unknown = promptSheet(
            title: "Rozpocznij debugowanie zdalne?", allowTitle: "Zgoda", cancelTitle: "Anuluj",
            otherTitle: "Wyłącz w ustawieniach")
        let window2 = FakeAXNode(role: "AXWindow", children: [unknown.sheet])
        let located2 = PromptLocator.locatePrompt(in: [window2])
        XCTAssertEqual(located2?.matchKind, .structure)
        XCTAssertTrue(isSameNode(located2?.allowButton, unknown.allow))
        XCTAssertTrue(isSameNode(located2?.cancelButton, unknown.cancel))
    }

    /// Localized button labels from the active pak are used even when the sheet title is
    /// unexpected (e.g. Chrome changes the wording).
    func testPakButtonStringsWorkWhenTitleDoesNotMatch() {
        let strings = LocalizedPromptStrings(
            locale: "ja", title: "リモート デバッグを許可しますか？", allow: "許可する", cancel: "キャンセル",
            turnOff: "[設定] でオフにする")
        let parts = promptSheet(
            title: "Unexpected title", allowTitle: "許可する", cancelTitle: "キャンセル",
            otherTitle: "[設定] でオフにする")
        let window = FakeAXNode(role: "AXWindow", children: [parts.sheet])
        let located = PromptLocator.locatePrompt(
            in: [window],
            localization: FixedLocalization(strings: strings, source: "pak", titleMatchOverride: false))
        XCTAssertEqual(located?.matchKind, .pak)
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
        XCTAssertTrue(isSameNode(located?.cancelButton, parts.cancel))
    }

    func testSheetWithoutAlertDialogMarkerIsNotStructurallyMatched() {
        let allow = FakeAXNode(role: "AXButton", title: "Allow")
        let cancel = FakeAXNode(role: "AXButton", title: "Cancel")
        let other = FakeAXNode(role: "AXButton", title: "Something")
        let sheet = FakeAXNode(
            role: "AXSheet", title: "Unrelated dialog",
            children: [FakeAXNode(role: "AXGroup", children: [other, cancel, allow])])
        let window = FakeAXNode(role: "AXWindow", children: [sheet])
        let scan = PromptLocator.scan(in: [window])
        XCTAssertNil(scan.prompt)
        XCTAssertEqual(scan.observedSheetTitles, ["Unrelated dialog"])
    }

    /// Regression for F3: a huge non-sheet sibling (web content) must never be enumerated.
    func testHugeSiblingSubtreeIsNeverEnumerated() {
        let huge = HugeSiblingNode()
        let parts = promptSheet()
        let window = FakeAXNode(role: "AXWindow", children: [huge, parts.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertTrue(isSameNode(located?.allowButton, parts.allow))
        XCTAssertEqual(huge.childrenAccessCount, 0)
    }

    func testSheetNodeBudgetReportsTruncation() {
        let parts = promptSheet()
        let scan = PromptLocator.scan(in: [FakeAXNode(role: "AXWindow", children: [parts.sheet])], maxSheetNodes: 3)
        XCTAssertTrue(scan.truncated)
        XCTAssertNil(scan.prompt)
    }

    func testSheetFoundInAXSheetsSkipsWindowChildrenEnumeration() {
        final class SpyWindowNode: AXTreeNode {
            let role = "AXWindow"
            let subrole = ""
            let title = "Google Chrome"
            let sheets: [any AXTreeNode]
            private(set) var childrenAccessCount = 0
            init(sheets: [any AXTreeNode]) { self.sheets = sheets }
            var children: [any AXTreeNode] {
                childrenAccessCount += 1
                return []
            }
            func performPress() -> AXError { .success }
        }
        let parts = promptSheet()
        let window = SpyWindowNode(sheets: [parts.sheet])
        let located = PromptLocator.locatePrompt(in: [window])
        XCTAssertNotNil(located)
        XCTAssertEqual(window.childrenAccessCount, 0, "matching via AXSheets must skip enumerating window children")
    }

    func testWindowAXErrorMarksPromptScanAsUnreliable() {
        let failingWindow = FakeAXNode(
            role: "AXWindow",
            title: "Google Chrome",
            sheetsError: .cannotComplete)
        let scan = PromptLocator.scan(in: [failingWindow])
        XCTAssertNil(scan.prompt)
        XCTAssertFalse(scan.isReliable)
        XCTAssertEqual(scan.scanError, .cannotComplete)

        let cleanWindow = FakeAXNode(role: "AXWindow", title: "Google Chrome")
        let cleanScan = PromptLocator.scan(in: [cleanWindow])
        XCTAssertNil(cleanScan.prompt)
        XCTAssertTrue(cleanScan.isReliable)
        XCTAssertNil(cleanScan.scanError)
    }
}
