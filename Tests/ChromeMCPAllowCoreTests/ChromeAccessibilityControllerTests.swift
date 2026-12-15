import XCTest
@testable import ChromeMCPAllowCore

final class ChromeAccessibilityControllerTests: XCTestCase {
    /// F13: a synthesized Escape must only be posted when Google Chrome is the frontmost app.
    func testEscapeOnlyPostedWhenChromeIsFrontmost() {
        XCTAssertTrue(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.google.Chrome"))
        XCTAssertFalse(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.apple.Terminal"))
        XCTAssertFalse(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.apple.finder"))
        XCTAssertFalse(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: nil))
    }

    func testPromptTitleNormalizationStripsPunctuationWhitespaceAndCase() {
        XCTAssertEqual(PromptLocator.normalize("Allow remote debugging?"), "allowremotedebugging")
        XCTAssertEqual(PromptLocator.normalize("Remote-Debugging zulassen?"), "remotedebuggingzulassen")
        XCTAssertEqual(PromptLocator.normalize("¿Permitir la depuración remota?"), "permitirladepuraciónremota")
        XCTAssertEqual(PromptLocator.normalize("リモート デバッグを許可しますか？"), "リモートデバッグを許可しますか")
    }
}
