import XCTest
@testable import GeminiAutoApprover

final class LocalizationTests: XCTestCase {
    func testLanguagePreferenceDetectionAndExplicitResolution() {
        XCTAssertEqual(AppLanguagePreference.detectSystemLanguage(preferredLanguages: ["en-US", "zh-Hans"]), .en)
        XCTAssertEqual(AppLanguagePreference.detectSystemLanguage(preferredLanguages: ["fr-FR"]), .en)
        XCTAssertEqual(AppLanguagePreference.detectSystemLanguage(preferredLanguages: ["zh-Hans-US", "en-US"]), .zh)
        XCTAssertEqual(AppLanguagePreference.detectSystemLanguage(preferredLanguages: ["zh-Hant-HK"]), .zh)

        XCTAssertEqual(AppLanguagePreference(savedValue: "en"), .en)
        XCTAssertEqual(AppLanguagePreference(savedValue: "zh"), .zh)
        XCTAssertEqual(AppLanguagePreference(savedValue: "system"), .system)
        XCTAssertEqual(AppLanguagePreference(savedValue: nil), .system)
    }

    func testLocalizedLabelsSwitchDynamicallyBetweenEnglishAndChinese() {
        L10n.withLanguage(.en) {
            XCTAssertEqual(MonitoringDuration.always.label, "Always On")
            XCTAssertEqual(MonitoringDuration.fifteenMinutes.label, "15 Minutes")
            XCTAssertEqual(PermissionCategory.mcp.label, "MCP Tool")
            XCTAssertEqual(SidebarAttentionKind.redFlag.displayLabel, "Red-Flag (Needs Attention)")
            XCTAssertEqual(MonitorIssue.accessibilityRevoked.summary, "Accessibility permission revoked; please re-authorize")
        }

        L10n.withLanguage(.zh) {
            XCTAssertEqual(MonitoringDuration.always.label, "一直开启")
            XCTAssertEqual(MonitoringDuration.fifteenMinutes.label, "15 分钟")
            XCTAssertEqual(PermissionCategory.mcp.label, "MCP 工具")
            XCTAssertEqual(SidebarAttentionKind.redFlag.displayLabel, "小红旗待审批")
            XCTAssertEqual(MonitorIssue.accessibilityRevoked.summary, "辅助功能权限已撤销，请重新授权")
        }
    }

    func testFeedbackFormattingRespectsActiveLanguage() {
        let result = LocalScriptResult(exitCode: 0, output: "", timedOut: false)
        let enMsg = L10n.withLanguage(.en) {
            GeminiReplySender.formatFeedbackMessage(command: "echo ok", result: result)
        }
        let zhMsg = L10n.withLanguage(.zh) {
            GeminiReplySender.formatFeedbackMessage(command: "echo ok", result: result)
        }

        XCTAssertTrue(enMsg.contains("[Local Script Execution Result · EXIT 0]"))
        XCTAssertTrue(enMsg.contains("(no stdout / stderr output)"))
        XCTAssertTrue(zhMsg.contains("[本机脚本执行回传 · EXIT 0]"))
        XCTAssertTrue(zhMsg.contains("(无标准输出 / 无错误输出)"))
    }
}
