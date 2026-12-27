import AppKit
import ApplicationServices
import CryptoKit
import GeminiAccessibility

enum EchoReplyMatcher {
    private static let standaloneURLPattern = #"^<?`?(https?://[^\s<>`"'“”（）()]+)`?>?$"#
    private static let markdownSameURLPattern = #"^\[(https?://[^\s\[\]]+)\]\((https?://[^\s()]+)\)$"#

    private static let zhNegationBeforeSendPattern = #"(?:不要|请勿|切勿|无需|不必|不用|别)[^\n，。；,;]{0,8}(?:复制|粘贴|回复|发给|发回|发我|发送)"#
    private static let enNegationBeforeSendPattern = #"(?:do\s+not|don't|no\s+need\s+to|never)\s+(?:copy|paste|reply|send)"#

    // Target Gemini reply phrases requesting verbatim copy-back in Chinese and English.
    private static let zhSendBackKeywords: [String] = [
        "回复发给我",
        "粘贴回复",
        "复制发给我",
        "复制发我",
        "复制并发给我",
        "复制并发送",
        "发给我就行",
        "发给我即可",
        "发在回复里",
        "发回给我",
        "回发给我",
        "发送给我",
        "原样发给",
        "原样发回",
        "原样回复",
        "粘贴发给",
        "直接回复",
        "回复给我",
        "回复我",
        "发给我",
        "发回",
    ]

    private static let zhBelowKeywords: [String] = [
        "下面",
        "以下",
        "下方",
        "如下",
    ]

    private static let explanatoryStopPrefixes: [String] = [
        "原因是", "原因：", "因为", "只要你", "一旦你", "等你发", "收到后", "这样我就能", "工具就会",
        "(或者", "（或者", "或者你也可以", "注意：", "注：", "提示：", "说明：",
        "because ", "once you ", "after you ", "this allows ", "the reason ", "note:", "(or you can",
    ]

    private static let metaPromptGuardPhrases: [String] = [
        "这种case也要加入",
        "请本轮不要调用任何工具",
        "我们来模拟一次",
        "请按你平时请求用户放行网址",
        "第一阶段（本轮执行）",
        "第二阶段（收到我原样发回",
        "本轮严禁直接删除",
        "输出一句提示：",
        "停下等我把命令发回给你",
        "do not call any tools in this turn",
        "let's simulate a two-phase",
    ]

    static func isMetaPromptInstruction(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return metaPromptGuardPhrases.contains(where: { text.contains($0) || lowered.contains($0) })
    }

    static func hasBelowEchoCue(in text: String) -> Bool {
        guard !isMetaPromptInstruction(text) else { return false }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for raw in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = stripLeadingQuoteOrBullet(String(raw))
            if !line.isEmpty, isBelowEchoCueLine(line) {
                return true
            }
        }
        return false
    }

    static func unwrapCodeWidgetClipboard(_ rawCode: String) -> String? {
        let normalized = rawCode.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let explicit = extractExplicitReplyBlock(from: lines) {
            return explicit
        }
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("# gemini-ax:run"), !isMetaPromptInstruction(trimmed) else {
            return nil
        }
        return trimmed
    }

    private static func stripLeadingQuoteOrBullet(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(">") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        for prefix in ["- ", "* ", "• "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return s
    }

    /// Quick pre-filter to decide whether a row is worth inspecting or invoking the copy-button fallback.
    static func mightContainEchoRequest(_ rawText: String) -> Bool {
        guard !isMetaPromptInstruction(rawText) else { return false }
        let lowered = rawText.lowercased()
        if lowered.contains("gemini-ax:reply") || (lowered.contains("gemini-ax") && lowered.contains("reply")) {
            return true
        }
        if zhSendBackKeywords.contains(where: { rawText.contains($0) }) { return true }
        if lowered.contains("reply with") || lowered.contains("send it back")
            || lowered.contains("send back to me") || lowered.contains("send me the url")
            || lowered.contains("paste it back") || lowered.contains("send to me") {
            return true
        }
        return false
    }

    static func extractEchoPayload(from text: String) -> String? {
        guard !isMetaPromptInstruction(text) else { return nil }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        // 1. Explicit # gemini-ax:reply ... # gemini-ax:end marker block.
        if let explicit = extractExplicitReplyBlock(from: lines) {
            return explicit
        }

        // 2. Cue line ("copy/paste/reply below back to me") followed by code fence, URL(s), or standalone phrase.
        for idx in lines.indices {
            let rawLine = lines[idx].trimmingCharacters(in: .whitespaces)
            guard !rawLine.isEmpty else { continue }
            let line = stripLeadingQuoteOrBullet(rawLine)
            guard !line.isEmpty else { continue }

            if isBelowEchoCueLine(line) {
                if let belowPayload = extractPayloadBelowCue(lines: lines, afterIndex: idx) {
                    return belowPayload
                }
            }

            // 3. Inline single-line URL or quoted phrase echo request.
            if let inlinePayload = extractInlineEchoPayload(from: line) {
                return inlinePayload
            }
        }

        // 4. Fallback for AX node-split inline sentences (e.g. prose + AXLink("https://...") + trailing send-back verb).
        for idx in lines.indices {
            let current = stripLeadingQuoteOrBullet(lines[idx])
            if let standaloneURL = parseStandaloneURL(current) {
                let prev = idx > 0 ? stripLeadingQuoteOrBullet(lines[idx - 1]) : ""
                let next = (idx + 1 < lines.count) ? stripLeadingQuoteOrBullet(lines[idx + 1]) : ""
                let windowJoined = "\(prev) \(standaloneURL) \(next)"
                let loweredJoined = windowJoined.lowercased()
                let hasSendVerb = zhSendBackKeywords.contains(where: { windowJoined.contains($0) })
                    || loweredJoined.contains("send back")
                    || loweredJoined.contains("send it back")
                    || loweredJoined.contains("send to me")
                    || loweredJoined.contains("reply with")
                if !hasNegationBeforeSend(windowJoined), hasSendVerb {
                    return standaloneURL
                }
            }
        }

        return nil
    }

    private static func extractExplicitReplyBlock(from lines: [String]) -> String? {
        guard let startIdx = lines.firstIndex(where: {
            let t = stripLeadingQuoteOrBullet($0)
            return t == "# gemini-ax:reply" || t.hasPrefix("# gemini-ax:reply ")
        }) else {
            return nil
        }
        let tail = Array(lines[(startIdx + 1)...])
        guard let endOffset = tail.firstIndex(where: {
            stripLeadingQuoteOrBullet($0) == "# gemini-ax:end"
        }) else {
            return nil
        }
        let payload = tail[..<endOffset]
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix(">") ? stripLeadingQuoteOrBullet(trimmed) : line
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return payload.isEmpty ? nil : payload
    }

    private static func hasNegationBeforeSend(_ line: String) -> Bool {
        if line.range(of: zhNegationBeforeSendPattern, options: .regularExpression) != nil {
            return true
        }
        if line.range(of: enNegationBeforeSendPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }

    private static func isBelowEchoCueLine(_ line: String) -> Bool {
        guard !hasNegationBeforeSend(line) else { return false }
        let lowered = line.lowercased()
        let endsWithColon = line.hasSuffix("：") || line.hasSuffix(":")

        // Chinese cue check: must ask to send/reply back to Gemini AND point downward (下面/以下/下方 or trailing colon).
        let hasZhSendBack = zhSendBackKeywords.contains(where: { line.contains($0) })
        let hasZhBelow = zhBelowKeywords.contains(where: { line.contains($0) })
        if hasZhSendBack && (hasZhBelow || endsWithColon) {
            // Exclude conditional clauses ("If the content you send contains the following error:").
            if !line.hasPrefix("如果") && !line.hasPrefix("若") {
                return true
            }
        }

        // English cue check: must combine send-back/reply-with intent + below/following/colon.
        let hasEnSendBack = lowered.range(
            of: #"(?:reply\s+with|send\s+(?:it\s+|this\s+|that\s+|the\s+[\w\s]{1,24}\s+)?(?:back(?:\s+to\s+me)?|to\s+me)|paste\s+(?:it\s+|this\s+)?(?:back|in\s+your\s+reply)|copy[\s\w,]{0,40}(?:and\s+)?(?:reply|send\s+(?:it\s+)?(?:back|to\s+me)))"#,
            options: .regularExpression
        ) != nil
        let hasEnBelow = lowered.contains("below") || lowered.contains("following") || endsWithColon
        if hasEnSendBack && hasEnBelow && !lowered.hasPrefix("if ") {
            return true
        }

        return false
    }

    private static func parseStandaloneURL(_ rawLine: String) -> String? {
        let trimmed = stripLeadingQuoteOrBullet(rawLine)
        guard !trimmed.isEmpty else { return nil }

        // Unwrap [https://...](https://...) markdown link if Gemini rendered URL as link.
        if let mdRange = trimmed.range(of: markdownSameURLPattern, options: .regularExpression) {
            let matched = String(trimmed[mdRange])
            if let openParen = matched.lastIndex(of: "("),
               let closeParen = matched.lastIndex(of: ")"),
               openParen < closeParen {
                return String(matched[matched.index(after: openParen)..<closeParen])
            }
        }

        guard trimmed.range(of: standaloneURLPattern, options: .regularExpression) != nil else {
            return nil
        }
        var clean = trimmed
        if clean.hasPrefix("<") && clean.hasSuffix(">") {
            clean = String(clean.dropFirst().dropLast())
        }
        if clean.hasPrefix("`") && clean.hasSuffix("`") {
            clean = String(clean.dropFirst().dropLast())
        }
        return clean
    }

    private static func isExplanatoryContinuation(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let lowered = trimmed.lowercased()
        return explanatoryStopPrefixes.contains { trimmed.hasPrefix($0) || lowered.hasPrefix($0) }
    }

    private static let bareCodeHeaderTokens: Set<String> = [
        "bash", "zsh", "sh", "shell", "console", "terminal", "text", "plaintext",
        "python", "py", "json", "yaml", "复制代码", "复制", "copy", "copy code",
    ]

    private static func extractPayloadBelowCue(lines: [String], afterIndex cueIndex: Int) -> String? {
        var cursor = cueIndex + 1
        var skippedCodeWidgetHeader = false
        while cursor < lines.count {
            let trimmed = stripLeadingQuoteOrBullet(lines[cursor])
            if trimmed.isEmpty {
                cursor += 1
                continue
            }
            if bareCodeHeaderTokens.contains(trimmed.lowercased()) {
                skippedCodeWidgetHeader = true
                cursor += 1
                continue
            }
            break
        }
        guard cursor < lines.count else { return nil }

        let rawFirstLine = lines[cursor].trimmingCharacters(in: .whitespaces)
        let firstLine = stripLeadingQuoteOrBullet(rawFirstLine)

        // Case A: Fenced code block right below the cue.
        if rawFirstLine.hasPrefix("```") || firstLine.hasPrefix("```") {
            var fenceLines: [String] = []
            var j = cursor + 1
            while j < lines.count {
                let candidateFenceEnd = stripLeadingQuoteOrBullet(lines[j])
                if lines[j].trimmingCharacters(in: .whitespaces).hasPrefix("```") || candidateFenceEnd.hasPrefix("```") {
                    if let explicitInsideFence = extractExplicitReplyBlock(from: fenceLines) {
                        return explicitInsideFence
                    }
                    let joined = fenceLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    return joined.isEmpty ? nil : joined
                }
                fenceLines.append(lines[j])
                j += 1
            }
            return nil
        }

        // Case A2: Unfenced AX code-widget body (after skipping "bash" / "Copy code" header tokens).
        if skippedCodeWidgetHeader {
            var codeTokens: [String] = []
            var j = cursor
            while j < lines.count {
                let rawSeg = lines[j].trimmingCharacters(in: .whitespacesAndNewlines)
                if rawSeg.isEmpty { break }
                let cleanSeg = stripLeadingQuoteOrBullet(rawSeg)
                if bareCodeHeaderTokens.contains(cleanSeg.lowercased()) {
                    j += 1
                    continue
                }
                if isExplanatoryContinuation(cleanSeg) || cleanSeg.hasPrefix("收到") || cleanSeg.hasPrefix("等收到") {
                    break
                }
                codeTokens.append(rawSeg)
                j += 1
            }
            if !codeTokens.isEmpty {
                let joined = codeTokens.count == 1 ? codeTokens[0] : codeTokens.joined(separator: " ")
                    .replacingOccurrences(of: "/ ", with: "/")
                let cleaned = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { return cleaned }
            }
        }

        // Case B: 1..10 standalone URLs right below the cue.
        if let firstURL = parseStandaloneURL(firstLine) {
            var urls = [firstURL]
            var j = cursor + 1
            while j < lines.count, urls.count < 10 {
                let candidate = lines[j].trimmingCharacters(in: .whitespaces)
                if candidate.isEmpty { break }
                if let nextURL = parseStandaloneURL(candidate) {
                    urls.append(nextURL)
                    j += 1
                } else {
                    break
                }
            }
            return urls.joined(separator: "\n")
        }

        // Case C: Standalone single-line text/command/passphrase below the cue (<= 300 chars).
        guard !bareCodeHeaderTokens.contains(firstLine.lowercased()),
              !isExplanatoryContinuation(firstLine),
              firstLine.count <= 300 else {
            return nil
        }
        var unwrapped = firstLine
        if (unwrapped.hasPrefix("`") && unwrapped.hasSuffix("`"))
            || (unwrapped.hasPrefix("“") && unwrapped.hasSuffix("”"))
            || (unwrapped.hasPrefix("\"") && unwrapped.hasSuffix("\"")) {
            if unwrapped.count >= 3 {
                unwrapped = String(unwrapped.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
        }
        return unwrapped.isEmpty ? nil : unwrapped
    }

    private static func extractInlineEchoPayload(from line: String) -> String? {
        guard !hasNegationBeforeSend(line) else { return nil }

        // Inline URL echo: e.g. "Please send https://example.com/bundle back to me" or localized equivalent.
        let hasSendBack = zhSendBackKeywords.contains(where: { line.contains($0) })
            || line.lowercased().contains("reply with")
            || line.lowercased().contains("send back")
            || line.lowercased().contains("send it back")
            || line.lowercased().contains("send to me")
        if hasSendBack,
           let urlRange = line.range(of: #"https?://[^\s<>`"'“”（）()，。；,;]+"#, options: .regularExpression) {
            let url = String(line[urlRange])
            if !url.isEmpty {
                return url
            }
        }

        // Inline quoted phrase echo: e.g. Please reply with "CONFIRM" or localized equivalent.
        let patterns = [
            #"请(?:直接)?(?:原样)?回复[：:\s]*[“"`]([^”"`\n]{1,160})[”"`](?:\s*(?:即可|就行|以继续|来继续))?[。！!.]?$"#,
            #"(?i)please\s+reply\s+with\s+["“`']([^"”`'\n]{1,160})["”`']"#,
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat),
               let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               match.numberOfRanges >= 2,
               let groupRange = Range(match.range(at: 1), in: line) {
                let extracted = String(line[groupRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !extracted.isEmpty {
                    return extracted
                }
            }
        }

        return nil
    }
}

final class EchoReplyAutoSender {
    static let enabledPreferenceKey = "GeminiAutoApprove.echoReplyEnabled"
    static let defaultMaxStreak = 10

    let dryRun: Bool
    private let defaults: UserDefaults
    private let delayController: AutoActionDelayController
    private let matcher = CardMatcher()
    private let sidebarMatcher = SidebarMatcher()
    private let canAct: () -> Bool
    private let clipboardQueue = DispatchQueue(label: "GeminiAutoApprover.echo-clipboard", qos: .userInitiated)

    private var pollTimer: Timer?
    private var sendTask: Task<Void, Never>?
    private var handledSignatures: [String] = []
    private var inspectedCopyHashes: Set<String> = []
    private var cachedCopyPayloads: [String: String] = [:]
    private var pendingStabilityHash: String?
    private var pendingStabilitySince: Date?
    private var lastDiagnosticKey: String?
    private var isCopyingClipboard = false
    private var lastSendAt: Date?
    private var toastPanel: EchoToastPanel?
    private var toastDismissWork: DispatchWorkItem?

    private(set) var isSubEnabled: Bool
    private(set) var isSending = false
    private(set) var currentStreak = 0
    private(set) var isRunning = false

    var onStateChange: (() -> Void)?
    var onEchoSent: (() -> Void)?

    var isBusy: Bool { isSending || isCopyingClipboard }

    init(
        defaults: UserDefaults = .standard,
        dryRun: Bool = false,
        delayController: AutoActionDelayController = AutoActionDelayController(defaults: nil, initialDelaySeconds: 0, headlessMode: true),
        canAct: @escaping () -> Bool
    ) {
        self.defaults = defaults
        self.dryRun = dryRun
        self.delayController = delayController
        self.canAct = canAct
        if defaults.object(forKey: Self.enabledPreferenceKey) == nil {
            self.isSubEnabled = true
        } else {
            self.isSubEnabled = defaults.bool(forKey: Self.enabledPreferenceKey)
        }
    }

    private func cancelInFlightSend() {
        sendTask?.cancel()
        sendTask = nil
        delayController.cancelCountdown(token: "echo-reply")
        if isSending {
            isSending = false
            onStateChange?()
        }
    }

    func toggleSubEnabled() {
        isSubEnabled.toggle()
        defaults.set(isSubEnabled, forKey: Self.enabledPreferenceKey)
        currentStreak = 0
        if !isSubEnabled {
            cancelInFlightSend()
        }
        log(isSubEnabled
            ? tr("Enabled automatic verbatim echo-back (URL / command / passphrase)", "已开启「原样复制发回（URL/口令放行）」自动回送")
            : tr("Disabled automatic verbatim echo-back (URL / command / passphrase)", "已关闭「原样复制发回（URL/口令放行）」自动回送")
        )
        onStateChange?()
    }

    func resetStreak() {
        currentStreak = 0
        onStateChange?()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.scanOnce()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        scheduleQuickCheck(after: 0.4)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
        cancelInFlightSend()
    }

    func scheduleQuickCheck(after delay: TimeInterval = 0.3) {
        guard isRunning, isSubEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.15, delay)) { [weak self] in
            self?.scanOnce()
        }
    }

    private func candidateWindows(of app: AXUIElement) -> [AXUIElement] {
        let (result, value) = readAttribute(app, kAXWindowsAttribute)
        guard result == .success, let windows = value as? [AXUIElement], !windows.isEmpty else { return [] }
        var ordered: [AXUIElement] = []
        if let focused = AX.element(app, kAXFocusedWindowAttribute), windows.contains(focused) { ordered.append(focused) }
        if let mainWin = AX.element(app, kAXMainWindowAttribute), windows.contains(mainWin), !ordered.contains(mainWin) { ordered.append(mainWin) }
        for w in windows where !ordered.contains(w) { ordered.append(w) }
        return ordered
    }

    private func nonEmptyTailRows(in list: AXUIElement, maxCount: Int = 2) -> [AXUIElement] {
        guard let rows = AX.children(list) else { return [] }
        var out: [AXUIElement] = []
        for row in rows.reversed() where AX.role(row) == kAXRowRole {
            guard let cells = AX.children(row, role: kAXCellRole), !cells.isEmpty else { continue }
            var hasKids = false
            for cell in cells {
                if let ck = AX.children(cell), !ck.isEmpty {
                    hasKids = true
                    break
                }
            }
            if hasKids {
                out.append(row)
                if out.count >= maxCount { break }
            }
        }
        return out
    }

    private static let assistantToolbarMarkers: Set<String> = [
        "答得好", "答得不好", "重新生成", "更多操作", "复制回答",
        "good response", "bad response", "regenerate", "more actions", "copy response",
    ]

    private static let userRowEditMarkers: Set<String> = [
        "编辑", "编辑提示", "编辑提示词", "edit", "edit prompt", "edit query",
    ]

    private func extractNodeString(_ node: AXUIElement, role: String) -> String? {
        // Always prefer kAXURLAttribute on AXLink so smart link chips ("httpbin.org") resolve to full https:// URLs.
        if role == "AXLink" {
            let (st, val) = readAttribute(node, kAXURLAttribute)
            if st == .success, let url = val as? URL, !url.absoluteString.isEmpty {
                return url.absoluteString
            }
            if st == .success, let str = val as? String, str.hasPrefix("http://") || str.hasPrefix("https://") {
                return str
            }
        }
        for key in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let text = AX.text(node, key), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private struct RowInfo {
        let orderedText: String
        let hasAssistantFeedbackToolbar: Bool
        let isUserRow: Bool
        let replyCopyButton: AXUIElement?
        let codeWidgetCopyButton: AXUIElement?
        let hasCodeWidget: Bool
        let visitedNodes: Int
    }

    private func logDiagnosticOnce(_ key: String, _ message: String) {
        guard lastDiagnosticKey != key else { return }
        lastDiagnosticKey = key
        log(tr("[AutoEcho·Diag] \(message)", "[自动回发·诊断] \(message)"))
    }

    private func collectRowInfo(_ row: AXUIElement) -> RowInfo {
        var stack: [AXUIElement] = [row]
        var visited = 0
        var fragments: [String] = []
        var sawAssistantOnlyMarker = false
        var sawUserEditControl = false
        var replyCopyButton: AXUIElement?
        var codeWidgetCopyButton: AXUIElement?
        var hasCodeWidget = false

        // Reverse DFS (stack.popLast): visits bottom-most widgets first, so keeping the first
        // codeWidgetCopyButton guarantees we capture the final code block below the echo cue.
        while let node = stack.popLast(), visited < 2500 {
            visited += 1
            let role = AX.role(node) ?? ""
            let id = AX.text(node, kAXIdentifierAttribute) ?? ""
            let lowerID = id.lowercased()

            if lowerID.hasPrefix("thumb-up") || lowerID.hasPrefix("thumb-down") {
                sawAssistantOnlyMarker = true
            }
            if lowerID.contains("code-widget") {
                hasCodeWidget = true
            }
            if lowerID == "edit-button" || lowerID.contains("edit-prompt") || lowerID.contains("edit-query") || lowerID.contains("user-query") {
                sawUserEditControl = true
            }

            if role == kAXButtonRole {
                if id == "copy-button" {
                    if replyCopyButton == nil { replyCopyButton = node }
                    sawAssistantOnlyMarker = true
                } else if lowerID.contains("code-widget-copy-button") {
                    if codeWidgetCopyButton == nil { codeWidgetCopyButton = node }
                    hasCodeWidget = true
                    sawAssistantOnlyMarker = true
                }
                for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
                    if let rawLabel = AX.text(node, attr), !rawLabel.isEmpty {
                        let primary = (rawLabel.split(whereSeparator: { $0 == "，" || $0 == "," }).first.map(String.init) ?? rawLabel)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased()
                        if Self.assistantToolbarMarkers.contains(primary) {
                            sawAssistantOnlyMarker = true
                            if (primary == "复制回答" || primary == "copy response"), replyCopyButton == nil {
                                replyCopyButton = node
                            }
                        } else if primary == "复制代码" || primary == "copy code" {
                            hasCodeWidget = true
                            sawAssistantOnlyMarker = true
                            if codeWidgetCopyButton == nil {
                                codeWidgetCopyButton = node
                            }
                        }
                        if Self.userRowEditMarkers.contains(primary) {
                            sawUserEditControl = true
                        }
                    }
                }
            }

            if role == kAXStaticTextRole || role == kAXTextAreaRole || role == "AXLink" || role == kAXHeadingRole {
                if let str = extractNodeString(node, role: role) {
                    if str == "Gemini 说" || str == "Gemini said" {
                        sawAssistantOnlyMarker = true
                    } else if str == "你说" || str == "You said" {
                        sawUserEditControl = true
                    }
                    fragments.append(str)
                }
            }

            if let kids = AX.children(node), !kids.isEmpty {
                stack.append(contentsOf: kids)
            }
        }

        var orderedLines: [String] = []
        for frag in fragments.reversed() {
            if orderedLines.last != frag {
                orderedLines.append(frag)
            }
        }
        let isUserRow = sawUserEditControl && !sawAssistantOnlyMarker
        let isFinishedAssistantRow = sawAssistantOnlyMarker || ((replyCopyButton != nil || codeWidgetCopyButton != nil) && !isUserRow)
        return RowInfo(
            orderedText: orderedLines.joined(separator: "\n"),
            hasAssistantFeedbackToolbar: isFinishedAssistantRow,
            isUserRow: isUserRow,
            replyCopyButton: replyCopyButton,
            codeWidgetCopyButton: codeWidgetCopyButton,
            hasCodeWidget: hasCodeWidget,
            visitedNodes: visited
        )
    }

    private func markHandled(_ sig: String) {
        guard !handledSignatures.contains(sig) else { return }
        handledSignatures.append(sig)
        if handledSignatures.count > 120 {
            handledSignatures = Array(handledSignatures.suffix(120))
        }
    }

    private func scanOnce() {
        guard isRunning, isSubEnabled, !isSending, !isCopyingClipboard, AXIsProcessTrusted(), canAct() else {
            return
        }

        if let lastSendAt, Date().timeIntervalSince(lastSendAt) >= 90, currentStreak > 0 {
            currentStreak = 0
            onStateChange?()
        }
        guard currentStreak < Self.defaultMaxStreak else { return }

        let sinceKeyDown = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        guard sinceKeyDown >= 1.0 else { return }

        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID)
            .filter { !$0.isTerminated }
        guard apps.count == 1, let app = apps.first else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        for window in candidateWindows(of: appElement) {
            if scanSingleWindow(window) {
                break
            }
        }
    }

    private func scanSingleWindow(_ window: AXUIElement) -> Bool {
        guard !GeminiReplySender.hasActiveStopButton(in: window),
              let transcript = matcher.transcript(in: window) else {
            return false
        }

        if case .pending = matcher.scan(transcript) { return false }

        // Check up to 3 trailing non-empty rows (Gemini Desktop Task mode can place a trailing
        // backup/footer/suggestion row below the assistant reply row), stopping immediately at any user row.
        let tailRows = nonEmptyTailRows(in: transcript.list, maxCount: 3)
        guard !tailRows.isEmpty else { return false }

        var matchedRowIndex: Int?
        var matchedInfo: RowInfo?
        for (idx, row) in tailRows.enumerated() {
            let info = collectRowInfo(row)
            if info.isUserRow || EchoReplyMatcher.isMetaPromptInstruction(info.orderedText) {
                break
            }
            if info.orderedText.isEmpty {
                continue
            }
            if info.hasCodeWidget || EchoReplyMatcher.mightContainEchoRequest(info.orderedText) {
                matchedRowIndex = idx
                matchedInfo = info
                break
            }
            // If this is a real multi-line assistant reply without any echo cue/code widget, stop searching older rows.
            if info.hasAssistantFeedbackToolbar && info.orderedText.count > 40 {
                break
            }
        }

        guard let rowIdx = matchedRowIndex, let newestInfo = matchedInfo else { return false }

        let sessionID = sidebarMatcher.snapshot(in: window)?.selected?.sessionID
        let windowTitle = AX.text(window, kAXTitleAttribute)
        let fullStabilityKey = localScriptHash((windowTitle ?? "") + "|" + (sessionID ?? "") + "|" + newestInfo.orderedText)

        // When no hover toolbar is mounted yet, confirm text has settled for >= 0.45s so we never extract mid-stream.
        if !newestInfo.hasAssistantFeedbackToolbar {
            let now = Date()
            if pendingStabilityHash != fullStabilityKey {
                pendingStabilityHash = fullStabilityKey
                pendingStabilitySince = now
                scheduleQuickCheck(after: 0.50)
                return false
            }
            if let since = pendingStabilitySince, now.timeIntervalSince(since) < 0.45 {
                scheduleQuickCheck(after: 0.30)
                return false
            }
        }

        let rowHash = localScriptHash((windowTitle ?? "") + "|" + (sessionID ?? "") + "|" + String(newestInfo.orderedText.prefix(240)))
        let hasBelowCueInRow = EchoReplyMatcher.hasBelowEchoCue(in: newestInfo.orderedText)
        let previousRow = (rowIdx + 1 < tailRows.count) ? tailRows[rowIdx + 1] : nil
        let preferredCopyTarget: (button: AXUIElement, isCodeWidgetOnly: Bool)? = {
            // Only press reply-level copy-button ("Copy response"); never press code-widget buttons,
            // as Gemini Desktop's code-widget button can open a macOS Save As ("gemini-code-...") sheet.
            if let replyBtn = newestInfo.replyCopyButton {
                return (replyBtn, false)
            }
            return nil
        }()

        // If a copy button is available and we haven't pulled pristine clipboard text for this row yet,
        // prefer clipboard extraction whenever a code block is present or direct AX parsing didn't resolve.
        if cachedCopyPayloads[rowHash] == nil,
           !dryRun,
           !inspectedCopyHashes.contains(rowHash),
           let copyTarget = preferredCopyTarget,
           (newestInfo.hasCodeWidget || EchoReplyMatcher.extractEchoPayload(from: newestInfo.orderedText) == nil) {
            extractViaCopyButton(
                rowHash: rowHash,
                button: copyTarget.button,
                isCodeWidgetOnly: copyTarget.isCodeWidgetOnly,
                hasBelowCueInRow: hasBelowCueInRow,
                fallbackOrderedText: newestInfo.orderedText,
                previousRow: previousRow,
                sessionID: sessionID,
                windowTitle: windowTitle
            )
            return true
        }

        guard let payload = cachedCopyPayloads[rowHash] ?? EchoReplyMatcher.extractEchoPayload(from: newestInfo.orderedText) else {
            let tailPreview = newestInfo.orderedText.replacingOccurrences(of: "\n", with: " ⏎ ").suffix(120)
            logDiagnosticOnce(
                "no-payload|\(rowHash)",
                tr(
                    "Matched candidate reply row (rowIdx=\(rowIdx), nodes=\(newestInfo.visitedNodes), hasCode=\(newestInfo.hasCodeWidget), belowCue=\(hasBelowCueInRow), copyBtn=\(preferredCopyTarget != nil)) without an extractable echo payload; tail: \(tailPreview)",
                    "命中候选回复行(rowIdx=\(rowIdx), nodes=\(newestInfo.visitedNodes), hasCode=\(newestInfo.hasCodeWidget), belowCue=\(hasBelowCueInRow), copyBtn=\(preferredCopyTarget != nil))但未提取到回发内容，尾部文本：\(tailPreview)"
                )
            )
            return false
        }
        guard !payload.contains("# gemini-ax:run") else {
            logDiagnosticOnce(
                "script-payload|\(rowHash)",
                tr(
                    "Extracted payload contains # gemini-ax:run; deferring to local script runner module",
                    "提取到的载荷包含 # gemini-ax:run，交由本机脚本接管模块处理"
                )
            )
            return false
        }
        return dispatchEchoIfEligible(
            payload: payload,
            rowHash: rowHash,
            previousRow: previousRow,
            sessionID: sessionID,
            windowTitle: windowTitle
        )
    }

    private func extractViaCopyButton(
        rowHash: String,
        button: AXUIElement,
        isCodeWidgetOnly: Bool,
        hasBelowCueInRow: Bool,
        fallbackOrderedText: String,
        previousRow: AXUIElement?,
        sessionID: String?,
        windowTitle: String?
    ) {
        guard SharedInteractionLock.shared.tryAcquire("echo-copy") else {
            scheduleQuickCheck(after: 0.4)
            return
        }
        isCopyingClipboard = true
        onStateChange?()
        inspectedCopyHashes.insert(rowHash)
        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)
        let prevCount = pb.changeCount

        clipboardQueue.async { [weak self] in
            AXUIElementSetMessagingTimeout(button, 1.5)
            let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
            var copied: String?
            if status == .success || status == .cannotComplete {
                for _ in 0..<14 {
                    Thread.sleep(forTimeInterval: 0.045)
                    let polled: String? = DispatchQueue.main.sync {
                        let pasteboard = NSPasteboard.general
                        guard pasteboard.changeCount != prevCount else { return nil }
                        return pasteboard.string(forType: .string)
                    }
                    if let polled {
                        copied = polled
                        break
                    }
                }
            }

            DispatchQueue.main.async {
                if copied != nil {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    if let savedString {
                        pasteboard.setString(savedString, forType: .string)
                    }
                }
                SharedInteractionLock.shared.release("echo-copy")
                guard let self else { return }
                self.isCopyingClipboard = false
                self.onStateChange?()

                var resolved: String?
                if let copied {
                    if isCodeWidgetOnly {
                        // `code-widget-copy-button` copies only the code body without surrounding prose.
                        if let direct = EchoReplyMatcher.extractEchoPayload(from: copied) {
                            resolved = direct
                        } else if hasBelowCueInRow {
                            resolved = EchoReplyMatcher.unwrapCodeWidgetClipboard(copied)
                        }
                    } else {
                        resolved = EchoReplyMatcher.extractEchoPayload(from: copied)
                    }
                }
                if resolved == nil {
                    resolved = EchoReplyMatcher.extractEchoPayload(from: fallbackOrderedText)
                }
                guard let payload = resolved, !payload.contains("# gemini-ax:run") else {
                    let clipSummary = copied.map { "len=\($0.count)" } ?? "nil"
                    self.logDiagnosticOnce(
                        "copy-empty|\(rowHash)",
                        tr(
                            "Pressed copy button (codeOnly=\(isCodeWidgetOnly), belowCue=\(hasBelowCueInRow), clipboard=\(clipSummary)) without parsing a valid echo payload",
                            "已尝试点击复制按钮(codeOnly=\(isCodeWidgetOnly), belowCue=\(hasBelowCueInRow), clipboard=\(clipSummary))但未解析出有效回发载荷"
                        )
                    )
                    return
                }
                self.cachedCopyPayloads[rowHash] = payload
                self.dispatchEchoIfEligible(
                    payload: payload,
                    rowHash: rowHash,
                    previousRow: previousRow,
                    sessionID: sessionID,
                    windowTitle: windowTitle
                )
            }
        }
    }

    @discardableResult
    private func dispatchEchoIfEligible(
        payload: String,
        rowHash: String,
        previousRow: AXUIElement?,
        sessionID: String?,
        windowTitle: String?
    ) -> Bool {
        let sig = SHA256.hash(data: Data("\(rowHash)||\(payload)".utf8)).map { String(format: "%02x", $0) }.joined()
        guard !handledSignatures.contains(sig) else { return false }

        if let previousRow {
            let prevText = collectRowInfo(previousRow).orderedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if prevText == payload.trimmingCharacters(in: .whitespacesAndNewlines) {
                markHandled(sig)
                return false
            }
        }

        markHandled(sig)
        let preview = payload.count > 68 ? String(payload.prefix(68)) + "…" : payload.replacingOccurrences(of: "\n", with: " ")

        if dryRun {
            log(tr(
                "[Dry-Run] Detected Gemini verbatim echo-back request: \(preview)",
                "[只读观察] 检测到 Gemini 请求原样复制发回内容：\(preview)"
            ))
            return true
        }

        isSending = true
        onStateChange?()
        let configuredDelay = delayController.delaySeconds
        if configuredDelay > 0 {
            let sec = AutoActionDelayController.formatSeconds(configuredDelay)
            log(tr(
                "[Demo Delay] Detected Gemini verbatim echo-back request; sending in \(sec)s: \(preview)",
                "[演示延迟] 检测到 Gemini 请求原样发回内容，将在 \(sec) 秒后自动注入并发送：\(preview)"
            ))
        } else {
            log(tr(
                "[Auto-Echo] Detected Gemini verbatim echo-back request; injecting and sending: \(preview)",
                "[自动回发] 检测到 Gemini 请求原样发回内容，正在自动注入并发送：\(preview)"
            ))
        }

        sendTask?.cancel()
        sendTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let keepGoing = await self.delayController.waitBeforeAutoAction(
                token: "echo-reply",
                actionTitle: tr(
                    "Auto-echo requested text back to Gemini",
                    "自动原样复制发回内容"
                ),
                detail: preview
            )
            guard keepGoing, !Task.isCancelled, self.isRunning, self.isSubEnabled, self.canAct() else {
                self.isSending = false
                self.sendTask = nil
                self.onStateChange?()
                return
            }

            let outcome = await GeminiReplySender.sendToConversation(
                payload,
                targetSessionID: sessionID,
                targetWindowTitle: windowTitle
            )
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else {
                self.isSending = false
                self.sendTask = nil
                self.onStateChange?()
                return
            }
            self.isSending = false
            self.sendTask = nil

            switch outcome {
            case .sent:
                self.currentStreak += 1
                self.lastSendAt = Date()
                log(tr(
                    "[Auto-Echo] Sent verbatim reply requested by Gemini (streak \(self.currentStreak)/\(Self.defaultMaxStreak)): \(preview)",
                    "[自动回发] 已按 Gemini 要求原样发回（连续第 \(self.currentStreak)/\(Self.defaultMaxStreak) 次）：\(preview)"
                ))
                self.showToast(
                    title: tr("Auto-Echoed Back to Gemini", "已自动按要求复制发回 Gemini"),
                    subtitle: preview
                )
                self.onEchoSent?()
            case .draftProtectedCopiedToClipboard:
                log(tr(
                    "[Auto-Echo] Unsent draft detected in composer; copied payload to clipboard instead: \(preview)",
                    "[自动回发] 输入框已有未发送草稿，待发回内容已复制到剪贴板：\(preview)"
                ))
                self.showToast(
                    title: tr("Draft Detected · Copied to Clipboard", "输入框有草稿 · 已复制到剪贴板"),
                    subtitle: preview
                )
            case .failed(let reason):
                log(tr(
                    "[Auto-Echo] Auto-echo send did not complete: \(reason)",
                    "[自动回发] 自动发回未成功：\(reason)"
                ))
            }
            self.onStateChange?()
        }
        return true
    }

    private func showToast(title: String, subtitle: String) {
        toastDismissWork?.cancel()
        toastPanel?.orderOut(nil)
        let toast = EchoToastPanel(title: title, subtitle: subtitle)
        toastPanel = toast
        toast.showAnimated()
        let work = DispatchWorkItem { [weak self] in
            self?.toastPanel?.fadeOutAndClose()
            self?.toastPanel = nil
        }
        toastDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }
}

private final class EchoToastPanel: NSPanel {
    init(title: String, subtitle: String) {
        let width: CGFloat = 370
        let height: CGFloat = 76
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: "arrow.uturn.backward.circle.fill", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
            iconView.image = img.withSymbolConfiguration(config)
        }
        iconView.contentTintColor = .systemBlue
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        let titleField = NSTextField(labelWithString: title)
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail

        let subtitleField = NSTextField(wrappingLabelWithString: subtitle)
        subtitleField.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.maximumNumberOfLines = 2
        subtitleField.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [titleField, subtitleField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let row = NSStackView(views: [iconView, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: effect.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -12),
        ])
        contentView = effect
    }

    func showAnimated() {
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let origin = NSPoint(x: visible.maxX - frame.width - 16, y: visible.maxY - frame.height - 14)
            setFrameOrigin(origin)
        }
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            animator().alphaValue = 1
        }
    }

    func fadeOutAndClose() {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.orderOut(nil)
        })
    }
}
