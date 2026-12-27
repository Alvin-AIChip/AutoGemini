import AppKit
import ApplicationServices
import CryptoKit
import GeminiAccessibility

enum FollowUpMatcher {
    // Target Gemini Desktop affirmative suggestion chip labels across Chinese and English locales.
    static let affirmativeLabels: Set<String> = [
        "是",
        "是的",
        "好的",
        "是，请继续",
        "确认",
        "yes",
        "yes, please",
        "yes please",
        "yes, continue",
        "yes continue",
        "confirm",
    ]

    // Target Gemini Desktop negative suggestion chip labels across Chinese and English locales.
    static let negativeLabels: Set<String> = [
        "否",
        "不",
        "不用",
        "不用了",
        "取消",
        "稍后",
        "跳过",
        "no",
        "no, thanks",
        "no thanks",
        "nope",
        "cancel",
        "not now",
        "skip",
        "dismiss",
    ]

    static let inlineWaitingMarkers: Set<String> = [
        "正在等待输入",
        "Waiting for input",
        "需要输入内容",
        "Needs input",
    ]

    private static let excludedIdentifierPrefixes: [String] = [
        "tab_stop_允许",
        "tab_stop_取消",
        "tab_stop_拒绝",
        "tab_stop_不允许",
        "tab_stop_始终允许",
        "tab_stop_继续",
        "tab_stop_停止",
        "tab_stop_是",
        "tab_stop_否",
        "tab_stop_确认",
        "tab_stop_Allow",
        "tab_stop_Cancel",
        "tab_stop_Deny",
        "tab_stop_Don't allow",
        "tab_stop_Always allow",
        "tab_stop_Continue",
        "tab_stop_Stop",
        "tab_stop_Yes",
        "tab_stop_No",
        "tab_stop_Confirm",
        "copy-button",
        "code-widget",
        "cua_artifact",
        "thumb-up",
        "thumb-down",
        "sidebar.",
        "messageTree.carousel",
    ]

    private static let excludedNormalizedTitles: Set<String> = [
        "答得好", "答得不好", "重新生成", "复制回答", "更多操作", "打开", "已收起", "已展开",
        "good response", "bad response", "regenerate", "copy response", "more actions", "open",
        "发送", "send", "停止", "stop",
    ]

    private static let stripCharacters: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.insert(charactersIn: "↳↪→➔➤⏎⮑•·!.\u{FFFC}\u{FE0E}\u{FE0F}")
        return set
    }()

    static func normalizeLabel(_ raw: String) -> String {
        var base = raw
        for marker in ["，键盘快捷键", ", keyboard shortcut"] {
            if let range = base.range(of: marker, options: .caseInsensitive) {
                base = String(base[..<range.lowerBound])
            }
        }
        let trimmed = base.trimmingCharacters(in: stripCharacters)
        let lowered = trimmed.lowercased()
        if affirmativeLabels.contains(lowered) || negativeLabels.contains(lowered) {
            return lowered
        }
        let parts = lowered
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: stripCharacters) }
            .filter { !$0.isEmpty }
        if parts.count == 2, parts[0].count <= 32,
           affirmativeLabels.contains(parts[1]) || negativeLabels.contains(parts[1]) {
            return parts[1]
        }
        return lowered
    }

    static func isAffirmative(_ raw: String) -> Bool {
        affirmativeLabels.contains(normalizeLabel(raw))
    }

    static func isNegative(_ raw: String) -> Bool {
        negativeLabels.contains(normalizeLabel(raw))
    }

    static func isExcludedIdentifier(_ identifier: String?) -> Bool {
        guard let identifier, !identifier.isEmpty else { return false }
        return excludedIdentifierPrefixes.contains { identifier.hasPrefix($0) }
    }

    static func isExcludedTitle(_ raw: String) -> Bool {
        excludedNormalizedTitles.contains(normalizeLabel(raw))
    }

    static func resolveGroupLabels(_ rawLabels: [String]) -> Int? {
        let nonEmptyIndices = rawLabels.indices.filter { !normalizeLabel(rawLabels[$0]).isEmpty }
        guard !nonEmptyIndices.isEmpty else { return nil }
        let yesIndices = nonEmptyIndices.filter { isAffirmative(rawLabels[$0]) }
        guard yesIndices.count == 1, let yesIndex = yesIndices.first else { return nil }
        let others = nonEmptyIndices.filter { $0 != yesIndex }
        if others.isEmpty {
            return yesIndex
        }
        if others.count == 1, isNegative(rawLabels[others[0]]) {
            return yesIndex
        }
        return nil
    }
}

final class FollowUpAutoClicker {
    static let enabledPreferenceKey = "GeminiAutoApprove.followUpYesEnabled"
    static let maxStreakPreferenceKey = "GeminiAutoApprove.followUpMaxStreak"
    static let defaultMaxStreak = 10
    private static var liveProbeURL: URL { AppLog.directory.appendingPathComponent("tail_buttons_probe.txt") }
    private static var assistantSnapshotURL: URL { AppLog.directory.appendingPathComponent("followup_ax_dump.txt") }

    let dryRun: Bool
    private let defaults: UserDefaults
    private let delayController: AutoActionDelayController
    private let matcher = CardMatcher()
    private let sidebarMatcher = SidebarMatcher()
    private let canAct: () -> Bool
    private var pollTimer: Timer?
    private var confirmHandle: DelayedActionHandle?
    private var pendingSignature: String?
    private var handledSignatures: [String] = []
    private var lastLiveProbe: String?
    private var lastAssistantDump: String?
    private var lastClickAt: Date?

    private(set) var isSubEnabled: Bool
    private(set) var maxStreak: Int
    private(set) var currentStreak: Int = 0
    private(set) var isRunning = false

    var onStateChange: (() -> Void)?
    var onActionTriggered: (() -> Void)?
    var hasPendingConfirmation: Bool { pendingSignature != nil }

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
        let savedMax = defaults.integer(forKey: Self.maxStreakPreferenceKey)
        self.maxStreak = savedMax > 0 ? savedMax : Self.defaultMaxStreak
    }

    private func cancelPendingConfirmation() {
        confirmHandle?.cancel()
        confirmHandle = nil
        pendingSignature = nil
    }

    func toggleSubEnabled() {
        isSubEnabled.toggle()
        defaults.set(isSubEnabled, forKey: Self.enabledPreferenceKey)
        resetStreak()
        cancelPendingConfirmation()
        log(isSubEnabled
            ? tr("Enabled auto-clicking trailing \"↳ Yes / No\" follow-up confirmations", "已开启自动点击末尾「↳ 是 / Yes-No」确认")
            : tr("Disabled auto-clicking trailing \"↳ Yes / No\" follow-up confirmations", "已关闭自动点击末尾「↳ 是 / Yes-No」确认")
        )
        onStateChange?()
    }

    func setMaxStreak(_ limit: Int) {
        maxStreak = max(1, limit)
        defaults.set(maxStreak, forKey: Self.maxStreakPreferenceKey)
        resetStreak()
        log(tr(
            "Set trailing \"Yes\" consecutive click limit to \(maxStreak)",
            "自动点击「是 / Yes」单轮连续上限已设为 \(maxStreak) 次"
        ))
        onStateChange?()
    }

    func resetStreak() {
        currentStreak = 0
        onStateChange?()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        resetStreak()
        let timer = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
            self?.scanOnce()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        scheduleQuickCheck(after: 0.35)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
        cancelPendingConfirmation()
    }

    func scheduleQuickCheck(after delay: TimeInterval = 0.45) {
        guard isRunning, isSubEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.15, delay)) { [weak self] in
            self?.scanOnce()
        }
    }

    private func scanOnce() {
        guard isRunning, isSubEnabled, AXIsProcessTrusted(), canAct() else {
            cancelPendingConfirmation()
            return
        }

        if let lastClickAt, Date().timeIntervalSince(lastClickAt) >= 90, currentStreak > 0 {
            currentStreak = 0
            onStateChange?()
        }

        guard currentStreak < maxStreak else { return }

        let sinceKeyDown = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        guard sinceKeyDown >= 1.2 else {
            cancelPendingConfirmation()
            return
        }

        guard let candidate = findLatestFollowUpYes() else {
            cancelPendingConfirmation()
            return
        }

        guard !handledSignatures.contains(candidate.signature) else { return }

        if dryRun {
            markHandled(candidate.signature)
            log(tr(
                "[Dry-Run] Detected trailing \"Yes\" confirmation control (label: \(candidate.label))",
                "[只读观察] 检测到末尾「是 / Yes」确认控件（标签：\(candidate.label)）"
            ))
            return
        }

        guard pendingSignature != candidate.signature else { return }
        cancelPendingConfirmation()
        pendingSignature = candidate.signature

        let configuredDelay = delayController.delaySeconds
        if configuredDelay > 0 {
            let sec = AutoActionDelayController.formatSeconds(configuredDelay)
            log(tr(
                "[Demo Delay] Detected trailing confirmation control \"\(candidate.label)\"; auto-clicking in \(sec)s",
                "[演示延迟] 检测到末尾确认控件「\(candidate.label)」，将在 \(sec) 秒后自动点击"
            ))
        }

        let expectedSig = candidate.signature
        confirmHandle = delayController.scheduleDelayedAction(
            token: "followup",
            minimumFloor: 0.55,
            actionTitle: tr(
                "Auto-click trailing confirmation \"\(candidate.label)\"",
                "自动点击末尾确认「\(candidate.label)」"
            ),
            detail: tr(
                "Reply-end follow-up / Yes-No confirmation",
                "会话末尾建议 / 二选一确认"
            )
        ) { [weak self] in
            guard let self else { return }
            self.confirmHandle = nil
            guard self.isRunning, self.isSubEnabled, self.canAct() else {
                self.pendingSignature = nil
                return
            }
            guard self.currentStreak < self.maxStreak else {
                self.pendingSignature = nil
                return
            }
            let idleKeys = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            guard idleKeys >= 1.2 else {
                self.pendingSignature = nil
                return
            }
            guard let verified = self.findLatestFollowUpYes(),
                  verified.signature == expectedSig,
                  !self.handledSignatures.contains(verified.signature) else {
                self.pendingSignature = nil
                return
            }

            self.markHandled(verified.signature)
            self.pendingSignature = nil
            let status = self.triggerClick(on: verified.button)
            if status == .success || status == .cannotComplete {
                self.currentStreak += 1
                self.lastClickAt = Date()
                log(tr(
                    "[Follow-Up] Auto-clicked \"\(verified.label)\" (streak \(self.currentStreak)/\(self.maxStreak))",
                    "[追问确认] 已自动点击「\(verified.label)」（连续第 \(self.currentStreak)/\(self.maxStreak) 次）"
                ))
                self.onStateChange?()
                self.onActionTriggered?()
            } else {
                log(tr(
                    "[Follow-Up] Clicking \"\(verified.label)\" returned status \(status.rawValue)",
                    "[追问确认] 点击「\(verified.label)」返回状态码 \(status.rawValue)"
                ))
            }
        }
    }

    private struct Candidate {
        let button: AXUIElement
        let label: String
        let signature: String
    }

    private func markHandled(_ signature: String) {
        guard !handledSignatures.contains(signature) else { return }
        handledSignatures.append(signature)
        if handledSignatures.count > 120 {
            handledSignatures = Array(handledSignatures.suffix(120))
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

    private func actionsList(_ element: AXUIElement) -> [String] {
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success else { return [] }
        return (actions as? [String]) ?? []
    }

    private func canPressOrConfirm(_ element: AXUIElement) -> Bool {
        let (status, value) = readAttribute(element, kAXEnabledAttribute)
        if status == .success, let value, CFGetTypeID(value) == CFBooleanGetTypeID() {
            if !CFEqual(value, kCFBooleanTrue) { return false }
        }
        let actions = actionsList(element)
        return actions.contains(kAXPressAction) || actions.contains(kAXConfirmAction)
    }

    private func triggerClick(on element: AXUIElement) -> AXError {
        let actions = actionsList(element)
        if actions.contains(kAXPressAction) {
            return AXUIElementPerformAction(element, kAXPressAction as CFString)
        }
        if actions.contains(kAXConfirmAction) {
            return AXUIElementPerformAction(element, kAXConfirmAction as CFString)
        }
        return AXUIElementPerformAction(element, kAXPressAction as CFString)
    }

    private func elementDirectStrings(_ element: AXUIElement) -> [String] {
        var out: [String] = []
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute] {
            if let value = AX.text(element, attr), !value.isEmpty {
                out.append(value)
            }
        }
        return out
    }

    private func buttonPrimaryLabel(_ element: AXUIElement) -> (normalized: String, rawDebug: String)? {
        var candidates = elementDirectStrings(element)
        var queue: [(AXUIElement, Int)] = [(element, 0)]
        var head = 0
        while head < queue.count, head < 30 {
            let (curr, depth) = queue[head]
            head += 1
            if depth > 0 {
                let role = AX.role(curr) ?? ""
                if role == kAXStaticTextRole || role == kAXButtonRole || role == "AXLink" {
                    candidates.append(contentsOf: elementDirectStrings(curr))
                }
            }
            if depth < 3, let kids = AX.children(curr) {
                for k in kids { queue.append((k, depth + 1)) }
            }
        }
        guard !candidates.isEmpty else { return nil }
        let shortDebug = candidates
            .map { $0.count <= 32 ? $0.replacingOccurrences(of: "\n", with: "\\n") : "<len:\($0.count)>" }
            .joined(separator: " | ")

        for item in candidates {
            if FollowUpMatcher.isAffirmative(item) || FollowUpMatcher.isNegative(item) {
                return (FollowUpMatcher.normalizeLabel(item), shortDebug)
            }
        }
        return (FollowUpMatcher.normalizeLabel(candidates[0]), shortDebug)
    }

    private func nonEmptyContentRows(in list: AXUIElement, maxCount: Int = 3) -> [AXUIElement] {
        guard let rows = AX.children(list) else { return [] }
        var result: [AXUIElement] = []
        for row in rows.reversed() where AX.role(row) == kAXRowRole {
            guard let cells = AX.children(row, role: kAXCellRole), !cells.isEmpty else { continue }
            var hasContent = false
            for cell in cells {
                if let cellKids = AX.children(cell), !cellKids.isEmpty {
                    hasContent = true
                    break
                }
            }
            if hasContent {
                result.append(row)
                if result.count >= maxCount { break }
            }
        }
        return result
    }

    /// Locates the chat pane root (parent of `transcript.scrollArea`) so sibling bars below `scrollArea` are also inspected.
    private func chatPaneContainer(in window: AXUIElement, scrollArea: AXUIElement) -> AXUIElement? {
        guard let hosting = AX.children(window, role: kAXGroupRole) else { return nil }
        var stack = hosting
        var visited = 0
        while let curr = stack.popLast(), visited < 40 {
            visited += 1
            if let kids = AX.children(curr) {
                if kids.contains(where: { $0 == scrollArea }) {
                    return curr
                }
                stack.append(contentsOf: kids)
            }
        }
        return nil
    }

    /// Dumps a structural AX subtree (redacting text > 24 chars) for local diagnostics on custom Elements/WebView roles.
    private func dumpSubtree(_ root: AXUIElement, label: String, maxNodes: Int = 180) -> [String] {
        var lines = ["=== \(label) ==="]
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var count = 0
        while let (node, depth) = stack.popLast(), count < maxNodes {
            count += 1
            let indent = String(repeating: "  ", count: min(depth, 14))
            let role = AX.role(node) ?? "?"
            let subrole = AX.text(node, kAXSubroleAttribute) ?? ""
            let id = AX.text(node, kAXIdentifierAttribute) ?? ""
            let actions = actionsList(node).joined(separator: ",")
            let texts = elementDirectStrings(node).map { s -> String in
                let clean = s.replacingOccurrences(of: "\n", with: "\\n")
                if FollowUpMatcher.isAffirmative(s) || FollowUpMatcher.isNegative(s) || clean.count <= 24 {
                    return "\"\(clean)\""
                }
                return "<text len:\(clean.count) suffix:\"\(clean.suffix(10))\">"
            }.joined(separator: " ")
            var desc = "\(indent)[\(role)"
            if !subrole.isEmpty { desc += "/\(subrole)" }
            desc += "]"
            if !id.isEmpty { desc += " id=\(id)" }
            if !actions.isEmpty { desc += " act=[\(actions)]" }
            if !texts.isEmpty { desc += " \(texts)" }
            lines.append(desc)

            if depth < 14, let kids = AX.children(node), !kids.isEmpty {
                for child in kids.reversed() {
                    stack.append((child, depth + 1))
                }
            }
        }
        return lines
    }

    private func writeFileIfChanged(_ lines: [String], to url: URL, cache: inout String?) {
        let body = lines.joined(separator: "\n") + "\n"
        guard body != cache else { return }
        cache = body
        let dir = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try? body.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    /// Walks a subtree collecting pressable affirmative/negative candidates (including StaticText whose parent exposes AXPress).
    private func collectButtonsInRoot(_ root: AXUIElement, maxNodes: Int = 500) -> (
        groups: [[(button: AXUIElement, label: String)]],
        staticTexts: [String],
        sawWaiting: Bool,
        hasAssistantToolbar: Bool
    ) {
        var stack: [(node: AXUIElement, ancestors: [AXUIElement])] = [(root, [])]
        var visited = 0
        var staticTexts: [String] = []
        var sawWaiting = false
        var hasAssistantToolbar = false
        var groups: [[(button: AXUIElement, label: String)]] = []
        var claimedTargets: [AXUIElement] = []

        while let (node, ancestors) = stack.popLast(), visited < maxNodes {
            visited += 1
            let role = AX.role(node) ?? ""
            let nodeID = AX.text(node, kAXIdentifierAttribute) ?? ""
            if nodeID == "copy-button" || nodeID.hasPrefix("thumb-up") {
                hasAssistantToolbar = true
            }

            if role == kAXStaticTextRole || role == kAXTextAreaRole {
                for val in elementDirectStrings(node) {
                    if FollowUpMatcher.inlineWaitingMarkers.contains(val) {
                        sawWaiting = true
                    }
                    staticTexts.append(String(val.prefix(100)))

                    // Fallback: if StaticText itself displays an affirmative label (e.g. "Yes" / "↳ Yes") and a nearby ancestor (depth <= 3) has AXPress.
                    if FollowUpMatcher.isAffirmative(val) {
                        if let pressTarget = ([node] + ancestors.suffix(3).reversed()).first(where: { canPressOrConfirm($0) }) {
                            let targetID = AX.text(pressTarget, kAXIdentifierAttribute)
                            if !FollowUpMatcher.isExcludedIdentifier(targetID),
                               !claimedTargets.contains(where: { $0 == pressTarget }) {
                                claimedTargets.append(pressTarget)
                                groups.append([(pressTarget, FollowUpMatcher.normalizeLabel(val))])
                            }
                        }
                    }
                }
            }

            guard let children = AX.children(node), !children.isEmpty else { continue }

            var directPressable: [(button: AXUIElement, label: String)] = []
            for child in children {
                let cID = AX.text(child, kAXIdentifierAttribute)
                if cID == "copy-button" || (cID?.hasPrefix("thumb-up") == true) {
                    hasAssistantToolbar = true
                }
                guard !FollowUpMatcher.isExcludedIdentifier(cID), canPressOrConfirm(child) else { continue }
                if let parsed = buttonPrimaryLabel(child),
                   !parsed.normalized.isEmpty,
                   !FollowUpMatcher.isExcludedTitle(parsed.normalized) {
                    directPressable.append((child, parsed.normalized))
                }
            }
            if !directPressable.isEmpty {
                for item in directPressable where !claimedTargets.contains(where: { $0 == item.button }) {
                    claimedTargets.append(item.button)
                }
                groups.append(directPressable)
            }

            let nextAncestors = ancestors + [node]
            for child in children {
                stack.append((child, nextAncestors))
            }
        }
        return (groups, staticTexts, sawWaiting, hasAssistantToolbar)
    }

    private func findLatestFollowUpYes() -> Candidate? {
        // Tell AppKit/SwiftUI/WebKit views to expose full accessibility subtrees (crucial for WebArea / Elements cards).
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID)
            .filter { !$0.isTerminated }
        guard apps.count == 1, let app = apps.first else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        for (winIdx, window) in candidateWindows(of: appElement).enumerated() {
            guard let transcript = matcher.transcript(in: window) else { continue }
            if case .pending = matcher.scan(transcript) { continue }

            let totalRows = AX.children(transcript.list)?.count ?? 0
            let contentRows = nonEmptyContentRows(in: transcript.list, maxCount: 2)
            guard let newestRow = contentRows.first else { continue }

            let rowScan = collectButtonsInRoot(newestRow, maxNodes: 600)
            var allCandidateGroups = rowScan.groups
            let contextTexts = rowScan.staticTexts

            var paneSiblingsDump: [String] = []
            if let pane = chatPaneContainer(in: window, scrollArea: transcript.scrollArea),
               let paneKids = AX.children(pane) {
                for sibling in paneKids where sibling != transcript.scrollArea {
                    let sibScan = collectButtonsInRoot(sibling, maxNodes: 220)
                    allCandidateGroups.append(contentsOf: sibScan.groups)
                    paneSiblingsDump.append(contentsOf: dumpSubtree(sibling, label: "ChatPaneSibling", maxNodes: 90))
                }
            }

            if winIdx == 0 {
                var liveLines = ["totalRows=\(totalRows) newestIsAssistant=\(rowScan.hasAssistantToolbar) groups=\(allCandidateGroups.count)"]
                for (gi, g) in allCandidateGroups.enumerated() {
                    liveLines.append("group[\(gi)]: " + g.map(\.label).joined(separator: ", "))
                }
                writeFileIfChanged(liveLines, to: Self.liveProbeURL, cache: &lastLiveProbe)

                if rowScan.hasAssistantToolbar {
                    var fullDump = ["Captured when newestRow == AssistantReply (totalRows=\(totalRows))"]
                    fullDump.append(contentsOf: dumpSubtree(newestRow, label: "NewestAssistantRow", maxNodes: 260))
                    fullDump.append(contentsOf: paneSiblingsDump)
                    writeFileIfChanged(fullDump, to: Self.assistantSnapshotURL, cache: &lastAssistantDump)
                }
            }

            guard !rowScan.sawWaiting else { continue }
            let sessionID = sidebarMatcher.snapshot(in: window)?.selected?.sessionID ?? ""
            let windowTitle = AX.text(window, kAXTitleAttribute) ?? ""

            for buttons in allCandidateGroups {
                let labels = buttons.map(\.label)
                if let idx = FollowUpMatcher.resolveGroupLabels(labels) {
                    let matched = buttons[idx]
                    let tailContext = contextTexts.prefix(6).joined(separator: "|") + "|rows=\(totalRows)"
                    let rawSig = "\(windowTitle)||\(sessionID)||\(matched.label)||\(tailContext)"
                    let sigHash = SHA256.hash(data: Data(rawSig.utf8)).map { String(format: "%02x", $0) }.joined()
                    if !handledSignatures.contains(sigHash) {
                        return Candidate(button: matched.button, label: matched.label, signature: sigHash)
                    }
                }
            }
        }

        return nil
    }
}
