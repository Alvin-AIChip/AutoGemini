import ApplicationServices
import XCTest
@testable import GeminiAutoApprover

final class MarkedScriptWatcherTests: XCTestCase {
    private func makeScript(_ command: String) -> MarkedLocalScript {
        MarkedLocalScript(
            id: localScriptHash(command),
            command: command,
            isComplete: true
        )
    }

    // 单测 1：低熵撞车与新回合失效（isStreaming 翻转 / 回传事件 / 未读切入）+ 正常轮询命中缓存不重复 Copy
    func testLowEntropyCacheInvalidatesOnNewTurnEventsAndHitsDuringSteadyPolling() {
        var state = SessionScriptCacheState()
        let sessionID = "sidebar.conversation.abc123"
        let sessionKey = RowFingerprint.normalizedSessionKey(sessionID: sessionID, windowTitle: "Gemini")
        let oldScript = makeScript("echo turn1")

        // frags=0 退化低熵指纹
        let fpZero = RowFingerprint.build(
            windowTitle: "Gemini",
            sessionID: sessionID,
            textFragments: []
        )
        XCTAssertTrue(fpZero.isLowEntropy)

        state.observeStreaming(sessionKey: sessionKey, isStreaming: false)
        state.recordExtractionSuccess([oldScript], fingerprint: fpZero, sessionKey: sessionKey)

        // 无新回合事件的普通连续轮询 -> 必须命中缓存、不重复触发 Copy
        for _ in 0..<3 {
            state.observeStreaming(sessionKey: sessionKey, isStreaming: false)
            let steadyDecision = state.evaluateFallbackRow(
                fingerprint: fpZero,
                isStreaming: false,
                hasReplyCopyButton: true,
                dryRun: false,
                hasPendingCopyCandidate: false,
                now: 10
            )
            XCTAssertEqual(steadyDecision, .useCached([oldScript]))
        }

        // 事件 1：isStreaming 翻转 (false -> true -> false) -> 低熵缓存必须失效并允许进入 Copy
        state.observeStreaming(sessionKey: sessionKey, isStreaming: true)
        state.observeStreaming(sessionKey: sessionKey, isStreaming: false)
        let afterStreaming = state.evaluateFallbackRow(
            fingerprint: fpZero,
            isStreaming: false,
            hasReplyCopyButton: true,
            dryRun: false,
            hasPendingCopyCandidate: false,
            now: 20
        )
        XCTAssertEqual(afterStreaming, .scheduleCopy)

        // 重新缓存相同 frags=1 低熵场景
        let fpSingleGeneric = RowFingerprint.build(
            windowTitle: "Gemini",
            sessionID: sessionID,
            textFragments: ["# gemini-ax:run"]
        )
        XCTAssertTrue(fpSingleGeneric.isLowEntropy)
        state.recordExtractionSuccess([oldScript], fingerprint: fpSingleGeneric, sessionKey: sessionKey)
        XCTAssertEqual(
            state.evaluateFallbackRow(
                fingerprint: fpSingleGeneric,
                isStreaming: false,
                hasReplyCopyButton: true,
                dryRun: false,
                hasPendingCopyCandidate: false,
                now: 25
            ),
            .useCached([oldScript])
        )

        // 事件 2：回传事件 -> 低熵缓存失效
        state.invalidateForNewTurn(sessionKey: sessionKey)
        XCTAssertEqual(
            state.evaluateFallbackRow(
                fingerprint: fpSingleGeneric,
                isStreaming: false,
                hasReplyCopyButton: true,
                dryRun: false,
                hasPendingCopyCandidate: false,
                now: 30
            ),
            .scheduleCopy
        )

        // 事件 3：侧栏未读切入事件 -> 低熵缓存失效
        state.recordExtractionSuccess([oldScript], fingerprint: fpZero, sessionKey: sessionKey)
        state.invalidateForNewTurn(sessionKey: sessionKey)
        XCTAssertEqual(
            state.evaluateFallbackRow(
                fingerprint: fpZero,
                isStreaming: false,
                hasReplyCopyButton: true,
                dryRun: false,
                hasPendingCopyCandidate: false,
                now: 35
            ),
            .scheduleCopy
        )
    }

    // 单测 2：高熵/稳定键不误伤旧尾行（新回合完成后 Row 1 高熵缓存保留，不重触发 Copy）
    func testHighEntropyOldRowCacheSurvivesNewTurnInvalidation() {
        var state = SessionScriptCacheState()
        let sessionID = "sidebar.conversation.high-entropy"
        let sessionKey = RowFingerprint.normalizedSessionKey(sessionID: sessionID, windowTitle: "Gemini")
        let oldRowScript = makeScript("echo old-row")

        let highEntropyByText = RowFingerprint.build(
            windowTitle: "Gemini",
            sessionID: sessionID,
            textFragments: ["已完成本机日志排查并生成修复补丁，下方是用于校验状态与执行测试的脚本块内容说明"]
        )
        let staticRowMetaLowEntropy = RowFingerprint.build(
            windowTitle: "Gemini",
            sessionID: sessionID,
            rowIdentifier: "transcript.row",
            rowIndex: 9,
            textFragments: []
        )
        let repeatedShortLowEntropy = RowFingerprint.build(
            windowTitle: "Gemini",
            sessionID: sessionID,
            textFragments: [],
            auxiliaryTexts: Array(repeating: "run gemini-ax:run", count: 8)
        )
        XCTAssertFalse(highEntropyByText.isLowEntropy)
        XCTAssertTrue(staticRowMetaLowEntropy.isLowEntropy)
        XCTAssertTrue(repeatedShortLowEntropy.isLowEntropy)

        state.recordExtractionSuccess([oldRowScript], fingerprint: highEntropyByText, sessionKey: sessionKey)
        state.recordExtractionSuccess([oldRowScript], fingerprint: staticRowMetaLowEntropy, sessionKey: sessionKey)

        // 模拟新回合完成（isStreaming 翻转 + 回传）
        state.observeStreaming(sessionKey: sessionKey, isStreaming: true)
        state.observeStreaming(sessionKey: sessionKey, isStreaming: false)
        state.invalidateForNewTurn(sessionKey: sessionKey)

        XCTAssertEqual(
            state.evaluateFallbackRow(
                fingerprint: highEntropyByText,
                isStreaming: false,
                hasReplyCopyButton: true,
                dryRun: false,
                hasPendingCopyCandidate: false,
                now: 50
            ),
            .useCached([oldRowScript])
        )
        XCTAssertEqual(
            state.evaluateFallbackRow(
                fingerprint: staticRowMetaLowEntropy,
                isStreaming: false,
                hasReplyCopyButton: true,
                dryRun: false,
                hasPendingCopyCandidate: false,
                now: 50
            ),
            .scheduleCopy
        )
    }

    // 单测 3：流式期且新行无 replyCopyButton 时，即便低熵撞车也不得误命中旧缓存
    func testStreamingRowWithoutCopyButtonNeverHitsStaleLowEntropyCache() {
        var state = SessionScriptCacheState()
        let sessionID = "sidebar.conversation.streaming"
        let sessionKey = RowFingerprint.normalizedSessionKey(sessionID: sessionID, windowTitle: "Gemini")
        let oldScript = makeScript("echo stale")

        let lowEntropy = RowFingerprint.build(
            windowTitle: "Gemini",
            sessionID: sessionID,
            textFragments: []
        )
        state.recordExtractionSuccess([oldScript], fingerprint: lowEntropy, sessionKey: sessionKey)

        let decision = state.evaluateFallbackRow(
            fingerprint: lowEntropy,
            isStreaming: true,
            hasReplyCopyButton: false,
            dryRun: false,
            hasPendingCopyCandidate: false,
            now: 100
        )
        XCTAssertEqual(decision, .streamingIncomplete)
    }

    // 单测 4：ExtractionRetries 有限上限、成功清零与按会话隔离
    func testExtractionRetriesFiniteCapResetOnSuccessAndSessionIsolation() {
        var retries = ExtractionRetries(delays: [2, 8, 30, 60])
        let keyA = "hash-A"
        let keyB = "hash-B"

        // 永久无效回复：连续失败达上限后永久暂停，不会每 60s 无限抢剪贴板
        var t: TimeInterval = 100
        for expectedAttempt in 1...4 {
            let r = retries.failed(keyA, sessionKey: "sessionA", at: t)
            XCTAssertEqual(r.attempt, expectedAttempt)
            XCTAssertFalse(r.paused)
            XCTAssertFalse(retries.ready(keyA, at: t + 0.5))
            t += 100
        }
        let fifth = retries.failed(keyA, sessionKey: "sessionA", at: t)
        XCTAssertEqual(fifth.attempt, 5)
        XCTAssertTrue(fifth.paused)
        XCTAssertTrue(retries.isPaused(keyA))
        XCTAssertFalse(retries.ready(keyA, at: t + 3600))

        // 解析失败（复制成功但无完整脚本）受更严格封顶约束
        let keyParse = "hash-parse"
        XCTAssertFalse(retries.failed(keyParse, sessionKey: "sessionA", at: 10, terminalCap: ExtractionRetries.parseFailureCap).paused)
        XCTAssertFalse(retries.failed(keyParse, sessionKey: "sessionA", at: 20, terminalCap: ExtractionRetries.parseFailureCap).paused)
        XCTAssertTrue(retries.failed(keyParse, sessionKey: "sessionA", at: 30, terminalCap: ExtractionRetries.parseFailureCap).paused)

        // 会话 B 同样进入退避
        _ = retries.failed(keyB, sessionKey: "sessionB", at: 500)
        XCTAssertFalse(retries.ready(keyB, at: 501))

        // reset(sessionKey: A) 只清空 A，不影响 B
        retries.reset(sessionKey: "sessionA")
        XCTAssertTrue(retries.ready(keyA, at: 501))
        XCTAssertTrue(retries.ready(keyParse, at: 501))
        XCTAssertFalse(retries.ready(keyB, at: 501))

        // 提取成功后清除该 key 的历史失败计数
        retries.reset(keyB)
        XCTAssertTrue(retries.ready(keyB, at: 501))
        let freshFail = retries.failed(keyB, sessionKey: "sessionB", at: 600)
        XCTAssertEqual(freshFail.attempt, 1)
    }

    // 单测 5：侧栏 -25200 单次刷新快照重试状态机
    func testSidebarPressMinus25200RetriesOnceWithFreshSnapshot() {
        // Case A: 首次 -25200 -> 刷新 1 次 -> 重试返回 .success
        var refetchCountA = 0
        var pressCallsA: [String] = []
        let outcomeA = GeminiMonitor.performSidebarPressWithSingleRetry(
            initialButton: "stale-btn",
            press: { btn in
                pressCallsA.append(btn)
                return btn == "stale-btn" ? .failure : .success
            },
            refetchFreshButton: {
                refetchCountA += 1
                return "fresh-btn"
            },
            canPress: { _ in true }
        )
        XCTAssertEqual(refetchCountA, 1)
        XCTAssertEqual(pressCallsA, ["stale-btn", "fresh-btn"])
        XCTAssertEqual(outcomeA, .succeeded(retried: true, firstResult: .failure, retryResult: .success, freshFound: true))

        // Case B: 首次 -25200 -> 刷新 1 次 -> 重试返回 .attributeUnsupported (-25205) 仍算成功
        var refetchCountB = 0
        let outcomeB = GeminiMonitor.performSidebarPressWithSingleRetry(
            initialButton: "stale-btn",
            press: { btn in btn == "stale-btn" ? .failure : .attributeUnsupported },
            refetchFreshButton: {
                refetchCountB += 1
                return "fresh-btn"
            },
            canPress: { _ in true }
        )
        XCTAssertEqual(refetchCountB, 1)
        XCTAssertEqual(outcomeB, .succeeded(retried: true, firstResult: .failure, retryResult: .attributeUnsupported, freshFound: true))

        // Case C: 首次 -25200 -> 刷新 1 次 -> 重试仍返回 -25200 -> 恰好重试 1 次后失败，绝不死循环
        var refetchCountC = 0
        var pressCountC = 0
        let outcomeC = GeminiMonitor.performSidebarPressWithSingleRetry(
            initialButton: "stale-btn",
            press: { _ in
                pressCountC += 1
                return .failure
            },
            refetchFreshButton: {
                refetchCountC += 1
                return "fresh-btn"
            },
            canPress: { _ in true }
        )
        XCTAssertEqual(refetchCountC, 1)
        XCTAssertEqual(pressCountC, 2)
        XCTAssertEqual(outcomeC, .failed(firstResult: .failure, retryResult: .failure, freshFound: true))

        // Case D: 首次 -25200 -> 刷新 1 次找不到目标按钮 -> 立即中止失败
        var refetchCountD = 0
        var pressCountD = 0
        let outcomeD = GeminiMonitor.performSidebarPressWithSingleRetry(
            initialButton: "stale-btn",
            press: { _ in
                pressCountD += 1
                return .failure
            },
            refetchFreshButton: {
                refetchCountD += 1
                return nil
            },
            canPress: { _ in true }
        )
        XCTAssertEqual(refetchCountD, 1)
        XCTAssertEqual(pressCountD, 1)
        XCTAssertEqual(outcomeD, .failed(firstResult: .failure, retryResult: nil, freshFound: false))
    }
}
