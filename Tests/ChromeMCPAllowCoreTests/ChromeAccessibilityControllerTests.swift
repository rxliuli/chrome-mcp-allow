import XCTest
@testable import ChromeMCPAllowCore

final class ChromeAccessibilityControllerTests: XCTestCase {
    /// F13: a synthesized Escape must only be posted when a supported Google Chrome channel
    /// is the frontmost app (and matches the prompt's channel when specified).
    func testEscapeOnlyPostedWhenChromeIsFrontmost() {
        XCTAssertTrue(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.google.Chrome"))
        XCTAssertTrue(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.google.Chrome.beta"))
        XCTAssertTrue(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.google.Chrome.dev"))
        XCTAssertTrue(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.google.Chrome.canary"))
        XCTAssertTrue(
            ChromeAccessibilityController.shouldPostEscape(
                frontmostBundleIdentifier: "com.google.Chrome.dev",
                expectedBundleIdentifier: "com.google.Chrome.dev"))
        XCTAssertFalse(
            ChromeAccessibilityController.shouldPostEscape(
                frontmostBundleIdentifier: "com.google.Chrome",
                expectedBundleIdentifier: "com.google.Chrome.dev"))
        XCTAssertFalse(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.apple.Terminal"))
        XCTAssertFalse(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: "com.apple.finder"))
        XCTAssertFalse(ChromeAccessibilityController.shouldPostEscape(frontmostBundleIdentifier: nil))
    }

    func testChromeChannelMetadataAndDevToolsActivePortParsing() {
        XCTAssertEqual(ChromeChannel(bundleIdentifier: "com.google.Chrome"), .stable)
        XCTAssertEqual(ChromeChannel(bundleIdentifier: "com.google.Chrome.beta"), .beta)
        XCTAssertEqual(ChromeChannel(bundleIdentifier: "com.google.Chrome.dev"), .dev)
        XCTAssertEqual(ChromeChannel(bundleIdentifier: "com.google.Chrome.canary"), .canary)
        XCTAssertNil(ChromeChannel(bundleIdentifier: "com.apple.Safari"))
        XCTAssertEqual(ChromeChannel.dev.displayName, "Google Chrome Dev")
        XCTAssertEqual(ChromeChannel.dev.defaultAppPath, "/Applications/Google Chrome Dev.app")
        XCTAssertEqual(ChromeChannel.dev.userDataDirectoryRelativePath, "Library/Application Support/Google/Chrome Dev")

        XCTAssertEqual(
            DevToolsActivePortReader.parsePort(from: "60157\n/devtools/browser/82c6a8a7-7190-4a07-abc6-3dc6ac5abb98\n"),
            60157)
        XCTAssertEqual(
            DevToolsActivePortReader.parsePort(from: "\n  9222 \n/devtools/browser/abc\n"),
            9222)
        XCTAssertNil(DevToolsActivePortReader.parsePort(from: ""))
        XCTAssertNil(DevToolsActivePortReader.parsePort(from: "0\n/devtools/browser/abc"))
        XCTAssertNil(DevToolsActivePortReader.parsePort(from: "not-a-port\n/devtools/browser/abc"))
    }

    func testPromptTitleNormalizationStripsPunctuationWhitespaceAndCase() {
        XCTAssertEqual(PromptLocator.normalize("Allow remote debugging?"), "allowremotedebugging")
        XCTAssertEqual(PromptLocator.normalize("Remote-Debugging zulassen?"), "remotedebuggingzulassen")
        XCTAssertEqual(PromptLocator.normalize("¿Permitir la depuración remota?"), "permitirladepuraciónremota")
        XCTAssertEqual(PromptLocator.normalize("リモート デバッグを許可しますか？"), "リモートデバッグを許可しますか")
    }
}
