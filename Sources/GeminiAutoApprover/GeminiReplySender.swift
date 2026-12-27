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

    @MainActor
    static func sendToConversation(
        _ message: String,
        targetSessionID: String? = nil,
        targetWindowTitle: String? = nil
    ) async -> SendOutcome {
        guard AXIsProcessTrusted() else {
            return .failed(tr("Missing Accessibility permission", "缺少辅助功能权限"))
        }
        for _ in 0..<25 {
            if SharedInteractionLock.shared.tryAcquire("composer-send") {
                break
            }
            try? await Task.sleep(nanoseconds: 160_000_000)
        }
        guard SharedInteractionLock.shared.owner == "composer-send" else {
            return .failed(tr("Clipboard or composer is busy; please retry", "剪贴板或输入框正忙，请稍后重试"))
        }
        defer { SharedInteractionLock.shared.release("composer-send") }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID)
            .filter { !$0.isTerminated }
        guard apps.count == 1, let app = apps.first else {
            return .failed(tr("Unique running Gemini instance not found", "未找到唯一的 Gemini 运行实例"))
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        guard let window = resolveTargetWindow(
            of: appElement,
            targetSessionID: targetSessionID,
            targetWindowTitle: targetWindowTitle
        ) else {
            return .failed(tr("Target Gemini window not found", "未找到目标 Gemini 窗口"))
        }

        // Ensure we are back on the exact origin sidebar session if anything switched tabs.
        if let targetSessionID {
            let sidebar = SidebarMatcher().snapshot(in: window)
            if let currentSelected = sidebar?.selected?.sessionID, currentSelected != targetSessionID {
                if let targetBtn = sidebar?.button(for: targetSessionID), AX.canPress(targetBtn) {
                    _ = AX.press(targetBtn)
                    try? await Task.sleep(nanoseconds: 450_000_000)
                } else {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(message, forType: .string)
                    return .failed(tr(
                        "Switched away from origin session; copied output to clipboard to prevent posting to the wrong chat",
                        "当前已切离原会话，结果已复制到剪贴板以防发错窗口"
                    ))
                }
            }
        }

        // Wait up to 3.0s if Gemini is still finishing a stream (Stop button active).
        for _ in 0..<10 {
            if !hasActiveStopButton(in: window) {
                break
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        guard let input = findComposerInput(in: window) else {
            return .failed(tr("Unable to locate Gemini chat composer input", "未定位到 Gemini 底部聊天输入框"))
        }

        let existingText = (AX.text(input, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholderAttr = (AX.text(input, kAXPlaceholderValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !existingText.isEmpty, !isPlaceholderText(existingText, dynamicPlaceholder: placeholderAttr) {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(message, forType: .string)
            return .draftProtectedCopiedToClipboard
        }

        // Strategy 1: Silent native AXValue injection + AXPress on Send button (zero focus steal).
        _ = AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let setStatus = AXUIElementSetAttributeValue(input, kAXValueAttribute as CFString, message as CFTypeRef)
        if setStatus == .success {
            try? await Task.sleep(nanoseconds: 180_000_000)
            if let sendBtn = findSendButton(in: window), AX.canPress(sendBtn) {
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
        let pb = NSPasteboard.general
        let savedClipboard = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(message, forType: .string)

        if !app.isActive {
            app.activate(options: [.activateIgnoringOtherApps])
            try? await Task.sleep(nanoseconds: 180_000_000)
        }
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(nanoseconds: 100_000_000)

        postKeyCombo(keyCode: 0, flags: .maskCommand)  // Cmd + A
        try? await Task.sleep(nanoseconds: 60_000_000)
        postKeyCombo(keyCode: 9, flags: .maskCommand)  // Cmd + V
        try? await Task.sleep(nanoseconds: 220_000_000)

        pb.clearContents()
        if let savedClipboard {
            pb.setString(savedClipboard, forType: .string)
        }

        if let sendBtn = findSendButton(in: window), AX.canPress(sendBtn) {
            _ = AX.press(sendBtn)
            try? await Task.sleep(nanoseconds: 260_000_000)
            if isComposerCleared(input) {
                return .sent
            }
        }

        postKeyCombo(keyCode: 36, flags: [])
        try? await Task.sleep(nanoseconds: 260_000_000)
        return .sent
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

        if let targetSessionID {
            let sm = SidebarMatcher()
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

    private static func findComposerInput(in window: AXUIElement) -> AXUIElement? {
        let matcher = CardMatcher()
        let scrollArea = matcher.transcript(in: window)?.scrollArea
        var stack: [AXUIElement] = [window]
        var visited = 0
        var candidates: [(element: AXUIElement, score: Int)] = []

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
            }

            if let kids = AX.children(node), !kids.isEmpty {
                stack.append(contentsOf: kids)
            }
        }

        return candidates.max(by: { $0.score < $1.score })?.element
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
                if labels.contains(where: { sendLabels.contains($0) || $0.contains("send-button") || $0 == "submit" }) {
                    return node
                }
            }
            if let kids = AX.children(node), !kids.isEmpty {
                stack.append(contentsOf: kids)
            }
        }
        return nil
    }

    static func hasActiveStopButton(in window: AXUIElement) -> Bool {
        let matcher = CardMatcher()
        let scrollArea = matcher.transcript(in: window)?.scrollArea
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
