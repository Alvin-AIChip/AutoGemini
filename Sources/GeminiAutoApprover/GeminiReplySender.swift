import AppKit
import ApplicationServices
import GeminiAccessibility

enum GeminiReplySender {
    enum SendOutcome: Equatable {
        case sent
        case draftProtectedCopiedToClipboard
        case failed(String)
    }

    // Target Gemini Desktop composer placeholders across English and Chinese locales.
    private static let inputPlaceholders: Set<String> = [
        "问问 gemini",
        "ask gemini",
        "enter a prompt here",
        "输入提示词",
        "发消息给 gemini",
    ]

    // Target Gemini Desktop Send button accessibility labels.
    private static let sendLabels: Set<String> = [
        "发送",
        "传送",
        "傳送",
        "send",
        "send message",
    ]

    // Target Gemini Desktop Stop button accessibility labels.
    private static let stopLabels: Set<String> = [
        "停止",
        "停止生成",
        "停止回答",
        "stop",
        "stop generating",
    ]

    static func formatFeedbackMessage(command: String, result: LocalScriptResult, maxOutputChars: Int = 5000) -> String {
        let firstLine = command
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? "bash script"
        let cmdPreview = firstLine.count > 72 ? String(firstLine.prefix(72)) + "…" : firstLine
        let statusTag = result.timedOut
            ? "TIMEOUT (180s)"
            : "EXIT \(result.exitCode)"

        let rawOutput = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedOutput: String
        if rawOutput.isEmpty {
            clippedOutput = tr(
                "(no stdout / stderr output)",
                "(无标准输出 / 无错误输出)"
            )
        } else if rawOutput.count <= maxOutputChars {
            clippedOutput = rawOutput
        } else {
            let headCount = 1500
            let tailCount = max(1000, maxOutputChars - headCount)
            let omitted = rawOutput.count - headCount - tailCount
            let head = rawOutput.prefix(headCount)
            let tail = rawOutput.suffix(tailCount)
            let omissionMarker = tr(
                "... [omitted \(omitted) characters in the middle; full output in last-script-run.log] ...",
                "... [中间省略 \(omitted) 字符，完整输出见 last-script-run.log] ..."
            )
            clippedOutput = "\(head)\n\n\(omissionMarker)\n\n\(tail)"
        }

        let header = tr(
            "[Local Script Execution Result · \(statusTag)] Command: `\(cmdPreview)`",
            "[本机脚本执行回传 · \(statusTag)] 命令：`\(cmdPreview)`"
        )
        return """
        \(header)
        ```text
        \(clippedOutput)
        ```
        """
    }

    private static func normalizedSpecificTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = title.lowercased()
        if lowered.hasPrefix("gemini - ") {
            title = String(title.dropFirst("gemini - ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if lowered.hasPrefix("gemini — ") {
            title = String(title.dropFirst("gemini — ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !title.isEmpty, title.lowercased() != "gemini" else { return nil }
        return title
    }

    /// Fail-closed session guard for silent feedback sending.
    /// Returns `nil` when safe to send, or a localized blocking reason when the target session cannot be confirmed.
    static func shouldBlockQuietSend(
        targetSessionID: String?,
        currentSessionID: String?,
        targetWindowTitle: String? = nil,
        currentWindowTitle: String? = nil,
        ignoreSessionCheck: Bool = false
    ) -> String? {
        guard !ignoreSessionCheck else { return nil }
        if let targetSessionID, !targetSessionID.isEmpty,
           let currentSessionID, !currentSessionID.isEmpty {
            if currentSessionID != targetSessionID {
                return tr(
                    "Switched to another conversation; silent send blocked to prevent cross-posting. Return to the origin session to resend or copy the output.",
                    "当前已切换到其他会话，静默模式已拦截防发错，请切回原对话后补发或复制回执"
                )
            }
            return nil
        }
        if let originTitle = normalizedSpecificTitle(targetWindowTitle),
           let nowTitle = normalizedSpecificTitle(currentWindowTitle) {
            if originTitle == nowTitle {
                return nil
            }
            return tr(
                "Switched to another conversation (\(nowTitle)); silent send blocked to prevent cross-posting. Return to the origin session to resend or copy the output.",
                "当前已切换到其他会话（\(nowTitle)），静默模式已拦截防发错，请切回原对话后补发或复制回执"
            )
        }
        guard let targetSessionID, !targetSessionID.isEmpty else {
            return tr(
                "Origin session was not locked when the script started; silent send blocked. Return to the origin session to resend or copy the output.",
                "发起时未锁定原会话，静默模式已拦截防发错，请切回原对话后补发或复制回执"
            )
        }
        return tr(
            "Unable to verify current sidebar session; silent send blocked. Confirm the conversation before resending or copying the output.",
            "当前未读到侧边栏会话，静默模式已拦截防发错，请确认对话后补发或复制回执"
        )
    }

    static func sendToConversation(
        _ message: String,
        targetSessionID: String? = nil,
        targetWindowTitle: String? = nil,
        quietScript: Bool = false,
        ignoreSessionCheck: Bool = false,
        allowQuietSidebarSwitch: Bool = false
    ) async -> SendOutcome {
        guard AXIsProcessTrusted() else {
            return .failed(tr("Missing Accessibility permission", "缺少辅助功能权限"))
        }

        var acquired = await MainActor.run { SharedInteractionLock.shared.tryAcquire("composer-send") }
        if !acquired {
            for _ in 0..<24 {
                try? await Task.sleep(nanoseconds: 160_000_000)
                if await MainActor.run(body: { SharedInteractionLock.shared.tryAcquire("composer-send") }) {
                    acquired = true
                    break
                }
            }
            guard acquired else {
                return .failed(tr("Clipboard or composer is busy; please retry", "剪贴板或输入框正忙，请稍后重试"))
            }
        }
        defer {
            Task { @MainActor in
                SharedInteractionLock.shared.release("composer-send")
            }
        }

        let targetApp: NSRunningApplication? = await MainActor.run {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID)
                .filter { !$0.isTerminated }
            return apps.count == 1 ? apps.first : nil
        }
        guard let app = targetApp else {
            return .failed(tr("Unique running Gemini instance not found", "未找到唯一的 Gemini 运行实例"))
        }

        // Run heavy cross-process AX tree traversal and writes off @MainActor
        // so the menu bar UI and recovery panel never stall with a beachball.
        let pid = app.processIdentifier
        let effectiveSessionID = ignoreSessionCheck ? nil : targetSessionID
        let effectiveWindowTitle = ignoreSessionCheck ? nil : targetWindowTitle

        return await Task.detached(priority: .userInitiated) { () -> SendOutcome in
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

            guard let window = resolveTargetWindow(
                of: appElement,
                targetSessionID: effectiveSessionID,
                targetWindowTitle: effectiveWindowTitle
            ) else {
                return .failed(tr("Target Gemini window not found", "未找到目标 Gemini 窗口"))
            }

            let sidebarMatcher = SidebarMatcher(
                maxPinned: SidebarMatcher.monitorMaxPinned,
                maxUnpinned: SidebarMatcher.monitorMaxUnpinned,
                maxScannedRows: SidebarMatcher.monitorMaxScannedRows
            )

            if quietScript {
                let initialSnapshot = sidebarMatcher.snapshot(in: window)
                if let firstBlock = shouldBlockQuietSend(
                    targetSessionID: targetSessionID,
                    currentSessionID: initialSnapshot?.selected?.sessionID,
                    targetWindowTitle: targetWindowTitle,
                    currentWindowTitle: AX.text(window, kAXTitleAttribute),
                    ignoreSessionCheck: ignoreSessionCheck
                ) {
                    if allowQuietSidebarSwitch, !ignoreSessionCheck, let targetSessionID, !targetSessionID.isEmpty,
                       let targetBtn = initialSnapshot?.button(for: targetSessionID), AX.canPress(targetBtn) {
                        let pressRes = AX.press(targetBtn)
                        log(tr(
                            "Manual resend: attempted switching back to origin session (AX status \(pressRes.rawValue)); verifying...",
                            "手动补发：已尝试切回原会话（AX 状态 \(pressRes.rawValue)），正在二次核验"
                        ))
                        var recheckBlock: String? = firstBlock
                        for _ in 0..<8 {
                            try? await Task.sleep(nanoseconds: 80_000_000)
                            recheckBlock = shouldBlockQuietSend(
                                targetSessionID: targetSessionID,
                                currentSessionID: sidebarMatcher.snapshot(in: window)?.selected?.sessionID,
                                targetWindowTitle: targetWindowTitle,
                                currentWindowTitle: AX.text(window, kAXTitleAttribute),
                                ignoreSessionCheck: false
                            )
                            if recheckBlock == nil { break }
                        }
                        if let recheckBlock {
                            return .failed(tr(
                                "Session verification failed; not sent: \(recheckBlock)",
                                "核验未通过，未发送：\(recheckBlock)"
                            ))
                        }
                    } else {
                        return .failed(firstBlock)
                    }
                }
            }

            // Ensure we are back on the exact origin sidebar session if anything switched tabs (non-quiet path).
            if !quietScript, !ignoreSessionCheck, let targetSessionID {
                let sidebar = sidebarMatcher.snapshot(in: window)
                if let currentSelected = sidebar?.selected?.sessionID, currentSelected != targetSessionID {
                    if let targetBtn = sidebar?.button(for: targetSessionID), AX.canPress(targetBtn) {
                        _ = AX.press(targetBtn)
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    } else {
                        await MainActor.run {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(message, forType: .string)
                        }
                        return .failed(tr(
                            "Switched away from origin session; copied output to clipboard to prevent posting to the wrong chat",
                            "当前已切离原会话，结果已复制到剪贴板以防发错窗口"
                        ))
                    }
                }
            }

            // Single-pass composer + stop-button inspection (waits up to 2.4s if Gemini is still streaming).
            var composerState = inspectComposer(in: window)
            if composerState.hasActiveStop || composerState.input == nil {
                for _ in 0..<12 {
                    if !composerState.hasActiveStop, composerState.input != nil {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    composerState = inspectComposer(in: window)
                }
            }

            guard let input = composerState.input else {
                return .failed(tr("Unable to locate Gemini chat composer input", "未定位到 Gemini 底部聊天输入框"))
            }

            let existingText = (AX.text(input, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let placeholderAttr = (AX.text(input, kAXPlaceholderValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !existingText.isEmpty, !isPlaceholderText(existingText, dynamicPlaceholder: placeholderAttr) {
                if !quietScript {
                    await MainActor.run {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(message, forType: .string)
                    }
                }
                return .draftProtectedCopiedToClipboard
            }

            // Strategy 1: Silent native AXValue injection + AXPress on Send button (zero focus steal).
            if !quietScript {
                _ = AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            let setStatus = AXUIElementSetAttributeValue(input, kAXValueAttribute as CFString, message as CFTypeRef)

            if quietScript {
                guard setStatus == .success else {
                    return .failed(tr(
                        "Failed to write composer value (AX=\(setStatus.rawValue)); not sent",
                        "写入输入框失败（AX=\(setStatus.rawValue)），未发送，请检查或复制回执"
                    ))
                }
                let expectedCount = message.count
                let expectedPrefix = message.prefix(128)
                var reason = tr(
                    "Unable to locate a unique Send/Submit button near the composer",
                    "未找到输入框附近的发送按钮"
                )
                for attempt in 0..<8 {
                    let delayNs: UInt64 = attempt == 0 ? 60_000_000 : 150_000_000
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled else {
                        return .failed(tr("Feedback send cancelled", "回送已取消"))
                    }
                    guard let currentVal = AX.text(input, kAXValueAttribute),
                          currentVal.count == expectedCount,
                          currentVal.prefix(128) == expectedPrefix else {
                        return .failed(tr(
                            "Composer content changed before send; aborted to avoid duplicate or wrong submission",
                            "输入框或内容已变化，停止回送（写入状态 \(setStatus.rawValue)）"
                        ))
                    }
                    guard let button = composerSendButton(input) else { continue }
                    guard AX.canPress(button) else {
                        reason = tr("Send button is not pressable yet", "发送按钮仍不可用")
                        continue
                    }
                    if !ignoreSessionCheck,
                       let blockReason = shouldBlockQuietSend(
                           targetSessionID: targetSessionID,
                           currentSessionID: sidebarMatcher.snapshot(in: window)?.selected?.sessionID,
                           targetWindowTitle: targetWindowTitle,
                           currentWindowTitle: AX.text(window, kAXTitleAttribute),
                           ignoreSessionCheck: false
                       ) {
                        return .failed(blockReason)
                    }
                    let status = AX.press(button)
                    log(tr(
                        "Silent feedback: performed single Send click (AX status \(status.rawValue))",
                        "静默回送：已尝试点击一次，AX 状态 \(status.rawValue)"
                    ))
                    for clearAttempt in 0..<30 {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        if let textVal = AX.text(input, kAXValueAttribute) {
                            let trimmed = textVal.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                return .sent
                            }
                            let ph = (AX.text(input, kAXPlaceholderValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            if isPlaceholderText(trimmed, dynamicPlaceholder: ph) {
                                return .sent
                            }
                        } else if clearAttempt >= 3, let freshInput = findComposerInput(in: window), isComposerCleared(freshInput) {
                            return .sent
                        }
                    }
                    return .failed(tr(
                        "Composer did not clear after click; skipped retry to prevent duplicate messages",
                        "点击后未确认清空，不重复发送，请检查原会话"
                    ))
                }
                return .failed(reason)
            }

            if setStatus == .success {
                try? await Task.sleep(nanoseconds: 180_000_000)
                if let sendBtn = composerSendButton(input) ?? findSendButton(in: window), AX.canPress(sendBtn) {
                    let pressRes = AX.press(sendBtn)
                    if pressRes == .success || pressRes == .cannotComplete {
                        try? await Task.sleep(nanoseconds: 280_000_000)
                        if isComposerCleared(input) {
                            return .sent
                        }
                    }
                }
            }

            // Strategy 2: Clipboard-preserved Cmd+V + AXPress(Send) or Return key.
            let savedClipboard: String? = await MainActor.run {
                let pb = NSPasteboard.general
                let saved = pb.string(forType: .string)
                pb.clearContents()
                pb.setString(message, forType: .string)
                if !app.isActive {
                    app.activate(options: [.activateIgnoringOtherApps])
                }
                return saved
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            _ = AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try? await Task.sleep(nanoseconds: 100_000_000)

            postKeyCombo(keyCode: 0, flags: .maskCommand)  // Cmd + A
            try? await Task.sleep(nanoseconds: 60_000_000)
            postKeyCombo(keyCode: 9, flags: .maskCommand)  // Cmd + V
            try? await Task.sleep(nanoseconds: 220_000_000)

            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                if let savedClipboard {
                    pb.setString(savedClipboard, forType: .string)
                }
            }

            if let sendBtn = composerSendButton(input) ?? findSendButton(in: window), AX.canPress(sendBtn) {
                _ = AX.press(sendBtn)
                try? await Task.sleep(nanoseconds: 260_000_000)
                if isComposerCleared(input) {
                    return .sent
                }
            }

            postKeyCombo(keyCode: 36, flags: [])
            try? await Task.sleep(nanoseconds: 260_000_000)
            return .sent
        }.value
    }

    static func hasUnsentComposerDraft(in window: AXUIElement) -> Bool {
        guard let input = findComposerInput(in: window) else { return false }
        let existing = (AX.text(input, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholderAttr = (AX.text(input, kAXPlaceholderValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !existing.isEmpty && !isPlaceholderText(existing, dynamicPlaceholder: placeholderAttr)
    }

    private static func isPlaceholderText(_ text: String, dynamicPlaceholder: String = "") -> Bool {
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if inputPlaceholders.contains(lowered) { return true }
        if !dynamicPlaceholder.isEmpty, lowered == dynamicPlaceholder.lowercased() { return true }
        if lowered.hasPrefix("问问 gemini") || lowered.hasPrefix("向 gemini") || lowered.hasPrefix("ask gemini") {
            return lowered.count <= 32
        }
        return false
    }

    private static func isComposerCleared(_ input: AXUIElement) -> Bool {
        let current = (AX.text(input, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholderAttr = (AX.text(input, kAXPlaceholderValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return current.isEmpty || isPlaceholderText(current, dynamicPlaceholder: placeholderAttr)
    }

    private static func resolveTargetWindow(
        of app: AXUIElement,
        targetSessionID: String?,
        targetWindowTitle: String?
    ) -> AXUIElement? {
        let (result, value) = readAttribute(app, kAXWindowsAttribute)
        guard result == .success, let windows = value as? [AXUIElement], !windows.isEmpty else { return nil }
        if windows.count == 1 {
            return windows[0]
        }

        if let targetSessionID {
            let sm = SidebarMatcher(
                maxPinned: SidebarMatcher.monitorMaxPinned,
                maxUnpinned: SidebarMatcher.monitorMaxUnpinned,
                maxScannedRows: SidebarMatcher.monitorMaxScannedRows
            )
            for w in windows {
                if sm.snapshot(in: w)?.selected?.sessionID == targetSessionID {
                    return w
                }
            }
        }
        if let targetWindowTitle, !targetWindowTitle.isEmpty {
            for w in windows where AX.text(w, kAXTitleAttribute) == targetWindowTitle {
                return w
            }
        }
        if let focused = AX.element(app, kAXFocusedWindowAttribute), windows.contains(focused) {
            return focused
        }
        if let mainWin = AX.element(app, kAXMainWindowAttribute), windows.contains(mainWin) {
            return mainWin
        }
        return windows.first
    }

    private static func isEditable(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue {
            return true
        }
        let (st, val) = readAttribute(element, "AXEditable")
        if st == .success, let val, CFGetTypeID(val) == CFBooleanGetTypeID(), CFEqual(val, kCFBooleanTrue) {
            return true
        }
        return false
    }

    private static func inspectComposer(in window: AXUIElement) -> (input: AXUIElement?, hasActiveStop: Bool) {
        let matcher = CardMatcher()
        let scrollArea = matcher.transcript(in: window)?.scrollArea
        var stack: [AXUIElement] = [window]
        var visited = 0
        var candidates: [(element: AXUIElement, score: Int)] = []
        var hasActiveStop = false

        while let node = stack.popLast(), visited < 450 {
            visited += 1
            if let scrollArea, node == scrollArea { continue }
            let role = AX.role(node) ?? ""
            if role == kAXTextAreaRole || role == kAXTextFieldRole {
                let id = (AX.text(node, kAXIdentifierAttribute) ?? "").lowercased()
                if id.contains("search") { continue }

                let placeholder = (AX.text(node, kAXPlaceholderValueAttribute) ?? "").lowercased()
                let desc = (AX.text(node, kAXDescriptionAttribute) ?? "").lowercased()
                let title = (AX.text(node, kAXTitleAttribute) ?? "").lowercased()
                let editable = isEditable(node)

                if editable || !placeholder.isEmpty || desc.contains("gemini") {
                    var score = editable ? 10 : 0
                    if role == kAXTextAreaRole { score += 5 }
                    if inputPlaceholders.contains(where: { placeholder.contains($0) || desc.contains($0) || title.contains($0) }) {
                        score += 30
                    }
                    if id.contains("input") || id.contains("composer") || id.contains("prompt") {
                        score += 20
                    }
                    candidates.append((node, score))
                }
            } else if !hasActiveStop, role == kAXButtonRole, AX.canPress(node) {
                let labels = buttonLabels(node)
                if labels.contains(where: { stopLabels.contains($0) || $0.contains("stop-button") }) {
                    hasActiveStop = true
                }
            }

            if let kids = AX.children(node), !kids.isEmpty {
                stack.append(contentsOf: kids)
            }
        }

        return (candidates.max(by: { $0.score < $1.score })?.element, hasActiveStop)
    }

    private static func findComposerInput(in window: AXUIElement) -> AXUIElement? {
        inspectComposer(in: window).input
    }

    private static func buttonLabels(_ button: AXUIElement) -> [String] {
        var out: [String] = []
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute] {
            if let s = AX.text(button, attr), !s.isEmpty {
                let primary = s.split(whereSeparator: { $0 == "，" || $0 == "," }).first.map(String.init) ?? s
                out.append(primary.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                out.append(s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
        }
        return out
    }

    static func isComposerSendLabel(_ value: String) -> Bool {
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sendLabels.contains(label) || [
            "提交",
            "submit",
            "发送消息",
            "傳送訊息",
            "send-button",
            "submit-button",
            "promptsend",
            "send prompt to gemini",
            "将提示词发送给 gemini",
            "向 gemini 傳送提示",
            "將提示詞傳送給 gemini",
        ].contains(label) || label.hasSuffix("-send-button")
    }

    /// Only accept a unique match close to the composer so we never press an unrelated form's Submit button.
    private static func composerSendButton(_ input: AXUIElement) -> AXUIElement? {
        func bounds(_ node: AXUIElement) -> CGRect? {
            var point = CGPoint.zero
            var size = CGSize.zero
            guard let pos = readAttribute(node, kAXPositionAttribute).1,
                  let dim = readAttribute(node, kAXSizeAttribute).1,
                  CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(dim) == AXValueGetTypeID(),
                  AXValueGetValue(pos as! AXValue, .cgPoint, &point),
                  AXValueGetValue(dim as! AXValue, .cgSize, &size),
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: point, size: size)
        }
        guard let frame = bounds(input) else { return nil }
        var child = input
        for _ in 0..<12 {
            guard let parent = AX.element(child, kAXParentAttribute) else { break }
            var stack = (AX.children(parent) ?? []).filter { $0 != child }
            var matches: [AXUIElement] = []
            var visited = 0
            while let node = stack.popLast() {
                visited += 1
                guard visited <= 350 else { return nil }
                let role = AX.role(node)
                if role == kAXButtonRole {
                    if buttonLabels(node).contains(where: isComposerSendLabel),
                       let box = bounds(node), nearComposer(frame, box) {
                        matches.append(node)
                    }
                } else if role != kAXListRole && role != kAXTableRole && role != kAXScrollAreaRole {
                    stack.append(contentsOf: AX.children(node) ?? [])
                }
            }
            if !matches.isEmpty { return matches.count == 1 ? matches[0] : nil }
            if AX.role(parent) == kAXWindowRole { break }
            child = parent
        }
        return nil
    }

    static func nearComposer(_ input: CGRect, _ button: CGRect) -> Bool {
        button.midX >= input.midX && button.midX <= input.maxX + 160 &&
        button.midY >= input.minY - 24 && button.midY <= input.maxY + 105
    }

    private static func findSendButton(in window: AXUIElement) -> AXUIElement? {
        let matcher = CardMatcher()
        let scrollArea = matcher.transcript(in: window)?.scrollArea
        var stack: [AXUIElement] = [window]
        var visited = 0

        while let node = stack.popLast(), visited < 450 {
            visited += 1
            if let scrollArea, node == scrollArea { continue }
            if AX.role(node) == kAXButtonRole {
                let labels = buttonLabels(node)
                if labels.contains(where: isComposerSendLabel) {
                    return node
                }
            }
            if let kids = AX.children(node), !kids.isEmpty {
                stack.append(contentsOf: kids)
            }
        }
        return nil
    }

    static func hasActiveStopButton(in window: AXUIElement, excludingScrollArea: AXUIElement? = nil) -> Bool {
        let scrollArea = excludingScrollArea ?? CardMatcher().transcript(in: window)?.scrollArea
        var stack: [AXUIElement] = [window]
        var visited = 0

        while let node = stack.popLast(), visited < 400 {
            visited += 1
            if let scrollArea, node == scrollArea { continue }
            if AX.role(node) == kAXButtonRole, AX.canPress(node) {
                let labels = buttonLabels(node)
                if labels.contains(where: { stopLabels.contains($0) || $0.contains("stop-button") }) {
                    return true
                }
            }
            if let kids = AX.children(node), !kids.isEmpty {
                stack.append(contentsOf: kids)
            }
        }
        return false
    }

    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
