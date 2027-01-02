import AppKit
import ApplicationServices
import GeminiAccessibility

struct DetectedLocalScriptBatch {
    let scripts: [MarkedLocalScript]
    let originSessionID: String?
    let windowTitle: String?
}

final class MarkedScriptWatcher {
    let dryRun: Bool
    private let matcher = CardMatcher()
    private let sidebarMatcher = SidebarMatcher()
    private let canInspect: () -> Bool
    private let onBatchDetected: (DetectedLocalScriptBatch) -> Void
    private let clipboardQueue = DispatchQueue(label: "GeminiAutoApprover.script-clipboard", qos: .userInitiated)
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var observedElements = Set<AXUIElement>()
    private var workspaceTokens: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var debounceTimer: Timer?
    private var incompleteRetryTimer: Timer?
    private var isCopyingClipboard = false
    private var cachedReplyScripts: [String: [MarkedLocalScript]] = [:]
    private var incompleteReplyAttempts: [String: Int] = [:]
    private var inspectedReplyHashes: Set<String> = []
    private var dryRunReportedIDs: Set<String> = []
    private var lastDiagnosticKey: String?

    private(set) var isRunning = false
    var isBusy: Bool { isCopyingClipboard }
    var onBusyStateChanged: (() -> Void)?

    init(
        dryRun: Bool = false,
        canInspect: @escaping () -> Bool = { true },
        onBatchDetected: @escaping (DetectedLocalScriptBatch) -> Void
    ) {
        self.dryRun = dryRun
        self.canInspect = canInspect
        self.onBatchDetected = onBatchDetected
    }

    func start() {
        guard !isRunning else { return }
        guard AXIsProcessTrusted() else { return }
        isRunning = true
        subscribeWorkspace()
        attachIfPossible()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        scheduleDebouncedScan(delay: 0.25)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
        debounceTimer?.invalidate()
        debounceTimer = nil
        incompleteRetryTimer?.invalidate()
        incompleteRetryTimer = nil
        for token in workspaceTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceTokens.removeAll()
        detachObserver()
    }

    func triggerImmediateScan() {
        guard isRunning else { return }
        scheduleDebouncedScan(delay: 0.15)
    }

    private func subscribeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
        ]
        workspaceTokens = names.map { name in
            center.addObserver(forName: name, object: NSWorkspace.shared, queue: .main) { [weak self] note in
                guard let self, self.isRunning,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == geminiBundleID else { return }
                if name == NSWorkspace.didTerminateApplicationNotification {
                    self.detachObserver()
                } else {
                    self.attachIfPossible()
                    self.scheduleDebouncedScan(delay: 0.2)
                }
            }
        }
    }

    private func tick() {
        guard isRunning else { return }
        guard AXIsProcessTrusted() else {
            detachObserver()
            return
        }
        attachIfPossible()
        scheduleDebouncedScan(delay: 0.1)
    }

    private func attachIfPossible() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID)
            .filter { !$0.isTerminated }
        guard apps.count == 1, let app = apps.first else {
            detachObserver()
            return
        }
        let pid = app.processIdentifier
        if observedPID == pid, observer != nil { return }
        detachObserver()

        var created: AXObserver?
        let status = AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<MarkedScriptWatcher>.fromOpaque(context).takeUnretainedValue()
                .scheduleDebouncedScan(delay: 0.3)
        }, &created)
        guard status == .success, let created else { return }
        observer = created
        observedPID = pid
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        registerNotifications(
            on: appElement,
            names: [
                kAXLayoutChangedNotification,
                kAXCreatedNotification,
                kAXFocusedWindowChangedNotification,
            ]
        )
    }

    private func registerNotifications(on element: AXUIElement, names: [String]) {
        guard let observer, !observedElements.contains(element) else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        var added = false
        for name in names {
            let res = AXObserverAddNotification(observer, element, name as CFString, context)
            if res == .success || res == .notificationAlreadyRegistered {
                added = true
            }
        }
        if added {
            observedElements.insert(element)
        }
    }

    private func detachObserver() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        observedPID = nil
        observedElements.removeAll()
    }

    private func scheduleDebouncedScan(delay: TimeInterval) {
        guard isRunning, debounceTimer == nil else { return }
        let timer = Timer(timeInterval: max(0.08, delay), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.debounceTimer = nil
            self.scanCandidateWindows()
        }
        debounceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func scheduleIncompleteRetry() {
        guard isRunning, incompleteRetryTimer == nil else { return }
        let timer = Timer(timeInterval: 0.85, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.incompleteRetryTimer = nil
            self.scanCandidateWindows()
        }
        incompleteRetryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Supports multiple open Gemini windows cleanly (prioritizing Focused -> Main -> all windows).
    private func candidateWindows(of app: AXUIElement) -> [AXUIElement] {
        let (result, value) = readAttribute(app, kAXWindowsAttribute)
        guard result == .success, let windows = value as? [AXUIElement], !windows.isEmpty else { return [] }
        var ordered: [AXUIElement] = []
        if let focused = AX.element(app, kAXFocusedWindowAttribute), windows.contains(focused) {
            ordered.append(focused)
        }
        if let mainWin = AX.element(app, kAXMainWindowAttribute), windows.contains(mainWin), !ordered.contains(mainWin) {
            ordered.append(mainWin)
        }
        for w in windows where !ordered.contains(w) {
            ordered.append(w)
        }
        return ordered
    }

    private func nodeText(_ element: AXUIElement) -> String? {
        for key in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let text = AX.text(element, key), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private func nonEmptyTailRows(in list: AXUIElement, maxCount: Int = 3) -> [AXUIElement] {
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

    private func nodeYPosition(_ element: AXUIElement) -> CGFloat? {
        let (status, value) = readAttribute(element, kAXPositionAttribute)
        guard status == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &pt) else { return nil }
        return pt.y
    }

    private func reassembleByVisualLine(_ reversedFragments: [(text: String, y: CGFloat?)]) -> String {
        let ordered = reversedFragments.reversed()
        var out = ""
        var prevY: CGFloat?
        for item in ordered {
            if out.isEmpty {
                out = item.text
            } else if let y = item.y, let lastY = prevY, abs(y - lastY) <= 6.0 {
                out += item.text
            } else {
                out += "\n" + item.text
            }
            if item.y != nil {
                prevY = item.y
            }
        }
        return out
    }

    private func logDiagnosticOnce(_ key: String, _ message: String) {
        guard lastDiagnosticKey != key else { return }
        lastDiagnosticKey = key
        log(tr("[LocalScript·Diag] \(message)", "[本机脚本·诊断] \(message)"))
    }

    private func scanCandidateWindows() {
        guard isRunning, !isCopyingClipboard, canInspect(), let pid = observedPID else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let windows = candidateWindows(of: app)
        guard !windows.isEmpty else { return }

        for window in windows {
            // Only break if an exclusive clipboard copy operation was started; never starve other windows
            // just because an earlier window still contains an already-handled script in its tail.
            if scanSingleWindow(window) {
                break
            }
        }
    }

    /// Returns true ONLY if an exclusive clipboard copy extraction was started on this window.
    private func scanSingleWindow(_ window: AXUIElement) -> Bool {
        guard let transcript = matcher.transcript(in: window) else { return false }
        registerNotifications(
            on: transcript.list,
            names: [kAXLayoutChangedNotification, kAXRowCountChangedNotification]
        )

        // Inspect up to the newest 2 non-empty rows: Gemini Desktop appends a standalone
        // "View backup" / "查看备份" row below an assistant reply whenever local files were edited.
        // We skip that footer row to inspect the actual newest reply, and stop immediately once we
        // hit a feedback row or finish inspecting the single newest real reply (never rescanning older turns).
        let tailRows = nonEmptyTailRows(in: transcript.list, maxCount: 2)
        guard !tailRows.isEmpty else { return false }

        let sessionID = sidebarMatcher.snapshot(in: window)?.selected?.sessionID
        let windowTitle = AX.text(window, kAXTitleAttribute)
        let isStreaming = GeminiReplySender.hasActiveStopButton(in: window)

        var completeScripts: [MarkedLocalScript] = []
        var seenIDs = Set<String>()
        var sawIncomplete = false
        var pendingCopyCandidate: (hash: String, button: AXUIElement)?

        for row in tailRows {
            var stack: [AXUIElement] = [row]
            var visited = 0
            var rowFoundComplete = false
            var replyCopyButton: AXUIElement?
            var rowTextFragments: [(text: String, y: CGFloat?)] = []
            var sawRunMarkerAnywhereInRow = false

            var rowDirectScripts: [MarkedLocalScript] = []

            while let current = stack.popLast(), visited < 2500 {
                visited += 1
                let role = AX.role(current) ?? ""

                if role == kAXStaticTextRole || role == kAXTextAreaRole {
                    if let text = nodeText(current) {
                        rowTextFragments.append((text, nodeYPosition(current)))
                        if text.contains("gemini-ax:run") || text.contains("gemini-ax") {
                            sawRunMarkerAnywhereInRow = true
                        }
                        if text.contains("# gemini-ax:run"), let parsed = extractMarkedLocalScript(from: text) {
                            if parsed.isComplete {
                                rowFoundComplete = true
                                rowDirectScripts.append(parsed)
                            } else {
                                sawIncomplete = true
                            }
                        }
                    }
                } else if role == kAXButtonRole {
                    // NEVER press code-widget buttons (Gemini Desktop's code-widget download/save button can
                    // trigger a macOS "Save As gemini-code-..." sheet). Only track the reply-level copy-button.
                    let identifier = AX.text(current, kAXIdentifierAttribute) ?? ""
                    if identifier == "copy-button" {
                        if replyCopyButton == nil { replyCopyButton = current }
                    }
                    for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
                        if let raw = AX.text(current, attr), !raw.isEmpty {
                            let primary = (raw.split(whereSeparator: { $0 == "，" || $0 == "," }).first.map(String.init) ?? raw)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .lowercased()
                            // Match target Gemini Desktop reply-copy button label across locales.
                            if (primary == "复制回答" || primary == "copy response"), replyCopyButton == nil {
                                replyCopyButton = current
                            }
                            if raw.contains("gemini-ax:run") {
                                sawRunMarkerAnywhereInRow = true
                            }
                        }
                    }
                }

                if let children = AX.children(current), !children.isEmpty {
                    stack.append(contentsOf: children)
                }
            }

            if rowTextFragments.contains(where: { $0.text.contains("[AutoGemini") }) {
                break
            }

            // Skip Gemini Desktop's standalone "View backup" / "查看备份" footer row and inspect the reply above it.
            let joinedRowPlain = rowTextFragments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if replyCopyButton == nil,
               !sawRunMarkerAnywhereInRow,
               (joinedRowPlain.isEmpty || joinedRowPlain == "查看备份" || joinedRowPlain.lowercased() == "view backup" || rowTextFragments.count <= 2 && (joinedRowPlain.contains("查看备份") || joinedRowPlain.lowercased().contains("view backup"))) {
                continue
            }

            let signatureSource = (windowTitle ?? "") + "|" + (sessionID ?? "") + "|"
                + rowTextFragments.prefix(6).map(\.text).joined(separator: "|")
            let rowHash = localScriptHash(signatureSource)

            for parsed in rowDirectScripts {
                let scoped = MarkedLocalScript(
                    id: localScriptHash("\(rowHash)|\(parsed.id)"),
                    command: parsed.command,
                    isComplete: parsed.isComplete
                )
                if seenIDs.insert(scoped.id).inserted {
                    completeScripts.append(scoped)
                }
            }

            // Reassemble syntax-highlighted code spans by visual line (same y-coordinate = same line)
            // so we extract pristine commands directly from AX with zero button clicks and zero Save sheets.
            if !rowFoundComplete, !rowTextFragments.isEmpty {
                let orderedText = reassembleByVisualLine(rowTextFragments)
                if orderedText.contains("gemini-ax:run") {
                    sawRunMarkerAnywhereInRow = true
                }
                if sawRunMarkerAnywhereInRow {
                    let joinedExtracted = extractMarkedLocalScripts(fromMarkdown: orderedText)
                    for item in joinedExtracted {
                        if item.isComplete {
                            rowFoundComplete = true
                            let scoped = MarkedLocalScript(
                                id: localScriptHash("\(rowHash)|\(item.id)"),
                                command: item.command,
                                isComplete: item.isComplete
                            )
                            if seenIDs.insert(scoped.id).inserted {
                                completeScripts.append(scoped)
                            }
                        } else {
                            sawIncomplete = true
                        }
                    }
                }
            }

            // Safe fallback: only press the reply-level copy-button ("Copy response"), never code-widget buttons.
            if !rowFoundComplete, sawRunMarkerAnywhereInRow {
                let hash = rowHash
                if let cached = cachedReplyScripts[hash] {
                    for item in cached where item.isComplete && seenIDs.insert(item.id).inserted {
                        rowFoundComplete = true
                        completeScripts.append(item)
                    }
                } else if !isStreaming, !dryRun, !inspectedReplyHashes.contains(hash), pendingCopyCandidate == nil,
                          let targetButton = replyCopyButton {
                    pendingCopyCandidate = (hash, targetButton)
                } else if isStreaming {
                    sawIncomplete = true
                } else if !isStreaming {
                    logDiagnosticOnce(
                        "unparsed|\(windowTitle ?? "")|\(sessionID ?? "")|\(rowTextFragments.count)",
                        tr(
                            "Detected gemini-ax:run marker without a complete script block (streaming=\(isStreaming), replyBtn=\(replyCopyButton != nil), frags=\(rowTextFragments.count))",
                            "检测到 gemini-ax:run 但未解析出完整脚本(streaming=\(isStreaming), replyBtn=\(replyCopyButton != nil), frags=\(rowTextFragments.count))"
                        )
                    )
                }
            }
            // Stop after inspecting the single newest real message row so older replies are never re-triggered.
            break
        }

        if sawIncomplete {
            scheduleIncompleteRetry()
        }

        if !completeScripts.isEmpty {
            deliver(completeScripts, sessionID: sessionID, windowTitle: windowTitle)
        }

        if let candidate = pendingCopyCandidate, !dryRun {
            let sinceKeyDown = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            guard sinceKeyDown >= 0.7 else {
                scheduleIncompleteRetry()
                return false
            }
            extractViaCopyButton(
                hash: candidate.hash,
                button: candidate.button,
                sessionID: sessionID,
                windowTitle: windowTitle
            )
            return true
        }

        return false
    }

    private func deliver(_ scripts: [MarkedLocalScript], sessionID: String?, windowTitle: String?) {
        let completed = scripts.filter(\.isComplete)
        guard !completed.isEmpty else { return }
        if dryRun {
            for item in completed where dryRunReportedIDs.insert(item.id).inserted {
                log(tr(
                    "[Dry-Run] Detected # gemini-ax:run marked local script (SHA-256 prefix: \(item.id.prefix(8)))",
                    "[只读观察] 检测到 # gemini-ax:run 本机标记脚本（SHA-256 前8位：\(item.id.prefix(8))）"
                ))
            }
            return
        }
        onBatchDetected(
            DetectedLocalScriptBatch(
                scripts: completed,
                originSessionID: sessionID,
                windowTitle: windowTitle
            )
        )
    }

    private func extractViaCopyButton(
        hash: String,
        button: AXUIElement,
        sessionID: String?,
        windowTitle: String?
    ) {
        guard SharedInteractionLock.shared.tryAcquire("script-copy") else {
            scheduleIncompleteRetry()
            return
        }
        isCopyingClipboard = true
        onBusyStateChanged?()
        let pb = NSPasteboard.general
        let previousString = pb.string(forType: .string)
        let previousCount = pb.changeCount

        clipboardQueue.async { [weak self] in
            AXUIElementSetMessagingTimeout(button, 1.5)
            let pressStatus = AXUIElementPerformAction(button, kAXPressAction as CFString)
            var copiedText: String?

            if pressStatus == .success || pressStatus == .cannotComplete {
                for _ in 0..<16 {
                    Thread.sleep(forTimeInterval: 0.045)
                    let polled: String? = DispatchQueue.main.sync {
                        let pasteboard = NSPasteboard.general
                        guard pasteboard.changeCount != previousCount else { return nil }
                        return pasteboard.string(forType: .string)
                    }
                    if let polled {
                        copiedText = polled
                        break
                    }
                }
            }

            DispatchQueue.main.async {
                if copiedText != nil {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    if let previousString {
                        pasteboard.setString(previousString, forType: .string)
                    }
                }
                SharedInteractionLock.shared.release("script-copy")
                guard let self else { return }
                self.isCopyingClipboard = false
                self.onBusyStateChanged?()

                guard let copiedText else {
                    let attempts = (self.incompleteReplyAttempts[hash] ?? 0) + 1
                    self.incompleteReplyAttempts[hash] = attempts
                    if attempts >= 4 {
                        self.inspectedReplyHashes.insert(hash)
                    } else {
                        self.scheduleIncompleteRetry()
                    }
                    return
                }

                let rawExtracted = extractMarkedLocalScripts(fromMarkdown: copiedText)
                let extracted = rawExtracted.map { item in
                    MarkedLocalScript(
                        id: localScriptHash("\(hash)|\(item.id)"),
                        command: item.command,
                        isComplete: item.isComplete
                    )
                }
                if extracted.isEmpty {
                    // False positive mention of gemini-ax:run in prose without an executable block.
                    self.inspectedReplyHashes.insert(hash)
                    self.logDiagnosticOnce(
                        "copy-empty|\(hash.prefix(8))",
                        tr(
                            "Copied reply (\(copiedText.count) chars) contained no valid # gemini-ax:run block",
                            "已复制回答（\(copiedText.count) 字符）但未解析出有效的 # gemini-ax:run 脚本块"
                        )
                    )
                    return
                }

                if extracted.contains(where: { !$0.isComplete }) {
                    let attempts = (self.incompleteReplyAttempts[hash] ?? 0) + 1
                    self.incompleteReplyAttempts[hash] = attempts
                    if attempts >= 5 {
                        self.inspectedReplyHashes.insert(hash)
                        let completedOnly = extracted.filter(\.isComplete)
                        if !completedOnly.isEmpty {
                            self.cachedReplyScripts[hash] = completedOnly
                            self.deliver(completedOnly, sessionID: sessionID, windowTitle: windowTitle)
                        }
                    } else {
                        self.scheduleIncompleteRetry()
                    }
                } else {
                    self.inspectedReplyHashes.insert(hash)
                    self.cachedReplyScripts[hash] = extracted
                    self.deliver(extracted, sessionID: sessionID, windowTitle: windowTitle)
                }
            }
        }
    }
}
