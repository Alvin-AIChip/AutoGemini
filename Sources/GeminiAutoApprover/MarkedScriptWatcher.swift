import AppKit
import ApplicationServices
import GeminiAccessibility

struct DetectedLocalScriptBatch {
    let scripts: [MarkedLocalScript]
    let originSessionID: String?
    let windowTitle: String?
}

/// Finite retry backoff for script extraction only.
/// Persistent execution deduplication remains owned by `ScriptExecutionController`.
struct ExtractionRetries {
    static let defaultDelays: [TimeInterval] = [2, 8, 30, 60]
    static let parseFailureCap = 2

    private struct Entry {
        let sessionKey: String
        var count: Int
        var next: TimeInterval
    }

    private var failures: [String: Entry] = [:]
    private let delays: [TimeInterval]

    init(delays: [TimeInterval] = defaultDelays) {
        self.delays = delays.isEmpty ? Self.defaultDelays : delays
    }

    func ready(_ key: String, at now: TimeInterval) -> Bool {
        guard let item = failures[key] else { return true }
        return now >= item.next
    }

    func isPaused(_ key: String) -> Bool {
        failures[key]?.next == .infinity
    }

    mutating func failed(
        _ key: String,
        sessionKey: String = "",
        at now: TimeInterval,
        terminalCap: Int? = nil
    ) -> (attempt: Int, paused: Bool) {
        let count = (failures[key]?.count ?? 0) + 1
        let cap = max(1, min(terminalCap ?? delays.count, delays.count))
        let paused = count > cap
        let next: TimeInterval = paused ? .infinity : now + delays[count - 1]
        failures[key] = Entry(sessionKey: sessionKey, count: count, next: next)
        return (count, paused)
    }

    mutating func reset(_ key: String) {
        failures.removeValue(forKey: key)
    }

    mutating func reset(sessionKey: String) {
        guard !sessionKey.isEmpty else { return }
        failures = failures.filter { $0.value.sessionKey != sessionKey }
    }

    mutating func resetAll() {
        failures.removeAll()
    }
}

struct RowFingerprint: Equatable {
    let hash: String
    let isLowEntropy: Bool

    private static let genericTokens: Set<String> = [
        "复制回答",
        "copy response",
        "复制代码",
        "copy code",
        "bash",
        "sh",
        "zsh",
        "shell",
        "# gemini-ax:run",
        "gemini-ax:run",
        "# gemini-ax:end",
        "gemini-ax:end",
    ]

    static func normalizedSessionKey(sessionID: String?, windowTitle: String?) -> String {
        if let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return sid
        }
        return (windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func build(
        windowTitle: String?,
        sessionID: String?,
        rowIdentifier: String? = nil,
        rowIndex: Int? = nil,
        textFragments: [String],
        auxiliaryTexts: [String] = []
    ) -> RowFingerprint {
        let trimmedRowID = rowIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)

        var contentParts: [String] = []
        var seenParts = Set<String>()
        var totalChars = 0
        let maxContentChars = 2048
        for raw in textFragments + auxiliaryTexts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenParts.insert(trimmed).inserted else { continue }
            let remaining = maxContentChars - totalChars
            guard remaining > 0 else { break }
            let piece = trimmed.count > remaining ? String(trimmed.prefix(remaining)) : trimmed
            contentParts.append(piece)
            totalChars += piece.count
        }

        let meaningfulBytes = contentParts.reduce(0) { acc, piece in
            let lowered = piece.lowercased()
            if genericTokens.contains(lowered) { return acc }
            return acc + piece.utf8.count
        }

        // Only real deduplicated content entropy exempts low-entropy invalidation.
        // Keep rowIdentifier/rowIndex in sourceParts for hashing, never for bypassing invalidation.
        let isLowEntropy = meaningfulBytes < 48
        var sourceParts = [
            windowTitle ?? "",
            sessionID ?? "",
            trimmedRowID ?? "",
            rowIndex.map(String.init) ?? "",
        ]
        sourceParts.append(contentsOf: contentParts)
        let hash = localScriptHash(sourceParts.joined(separator: "|"))
        return RowFingerprint(hash: hash, isLowEntropy: isLowEntropy)
    }
}

struct ReplyScriptCache {
    static let defaultMaxEntries = 256

    private struct Entry {
        let scripts: [MarkedLocalScript]
        let sessionKey: String
        let isLowEntropy: Bool
        var lastAccessSeq: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var accessSeq: UInt64 = 0
    let maxEntries: Int

    init(maxEntries: Int = defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    var count: Int { entries.count }

    static func shouldUseCachedScripts(isStreaming: Bool, hasReplyCopyButton: Bool) -> Bool {
        !(isStreaming && !hasReplyCopyButton)
    }

    mutating func lookup(_ hash: String) -> [MarkedLocalScript]? {
        guard var entry = entries[hash] else { return nil }
        accessSeq &+= 1
        entry.lastAccessSeq = accessSeq
        entries[hash] = entry
        return entry.scripts
    }

    mutating func store(
        _ scripts: [MarkedLocalScript],
        forHash hash: String,
        sessionKey: String,
        isLowEntropy: Bool
    ) {
        accessSeq &+= 1
        entries[hash] = Entry(
            scripts: scripts,
            sessionKey: sessionKey,
            isLowEntropy: isLowEntropy,
            lastAccessSeq: accessSeq
        )
        if entries.count > maxEntries {
            let overflow = entries.count - maxEntries
            let victims = entries
                .sorted { $0.value.lastAccessSeq < $1.value.lastAccessSeq }
                .prefix(overflow)
                .map(\.key)
            for key in victims {
                entries.removeValue(forKey: key)
            }
        }
    }

    mutating func invalidateLowEntropy(forSessionKey sessionKey: String) {
        guard !sessionKey.isEmpty else { return }
        entries = entries.filter { _, entry in
            !(entry.sessionKey == sessionKey && entry.isLowEntropy)
        }
    }

    mutating func removeAll() {
        entries.removeAll()
    }
}

enum FallbackRowDecision: Equatable {
    case useCached([MarkedLocalScript])
    case streamingIncomplete
    case scheduleCopy
    case skipDiagnostic
}

struct SessionScriptCacheState {
    var replyCache = ReplyScriptCache()
    var retries = ExtractionRetries()
    private var lastStreamingBySession: [String: Bool] = [:]

    mutating func observeStreaming(sessionKey: String, isStreaming: Bool) {
        guard !sessionKey.isEmpty else { return }
        if let wasStreaming = lastStreamingBySession[sessionKey], wasStreaming != isStreaming {
            invalidateForNewTurn(sessionKey: sessionKey)
        }
        lastStreamingBySession[sessionKey] = isStreaming
    }

    mutating func invalidateForNewTurn(sessionKey: String) {
        guard !sessionKey.isEmpty else { return }
        replyCache.invalidateLowEntropy(forSessionKey: sessionKey)
        retries.reset(sessionKey: sessionKey)
    }

    mutating func resetAll() {
        retries.resetAll()
        replyCache.removeAll()
        lastStreamingBySession.removeAll()
    }

    mutating func evaluateFallbackRow(
        fingerprint: RowFingerprint,
        isStreaming: Bool,
        hasReplyCopyButton: Bool,
        dryRun: Bool,
        hasPendingCopyCandidate: Bool,
        now: TimeInterval
    ) -> FallbackRowDecision {
        let canUseCache = ReplyScriptCache.shouldUseCachedScripts(
            isStreaming: isStreaming,
            hasReplyCopyButton: hasReplyCopyButton
        )
        if canUseCache, let cached = replyCache.lookup(fingerprint.hash) {
            return .useCached(cached)
        }
        if isStreaming {
            return .streamingIncomplete
        }
        if !dryRun, retries.ready(fingerprint.hash, at: now), !hasPendingCopyCandidate, hasReplyCopyButton {
            return .scheduleCopy
        }
        return .skipDiagnostic
    }

    mutating func recordExtractionSuccess(
        _ scripts: [MarkedLocalScript],
        fingerprint: RowFingerprint,
        sessionKey: String
    ) {
        retries.reset(fingerprint.hash)
        replyCache.store(
            scripts,
            forHash: fingerprint.hash,
            sessionKey: sessionKey,
            isLowEntropy: fingerprint.isLowEntropy
        )
    }

    mutating func recordExtractionFailure(
        hash: String,
        sessionKey: String,
        isParseFailure: Bool,
        now: TimeInterval
    ) -> (attempt: Int, paused: Bool) {
        retries.failed(
            hash,
            sessionKey: sessionKey,
            at: now,
            terminalCap: isParseFailure ? ExtractionRetries.parseFailureCap : nil
        )
    }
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
    private var cacheState = SessionScriptCacheState()
    private var foundTranscript = false
    private var misses = 0
    private var lastRecovery = -TimeInterval.infinity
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

    func rescan() {
        guard isRunning, !isCopyingClipboard else {
            log(tr(
                "Script watcher is not running or currently extracting; please retry shortly",
                "脚本监听未启动或正在提取，请稍后重试"
            ))
            return
        }
        cacheState.resetAll()
        reconnect()
        log(tr(
            "Manually reconnected script watcher and cleared extraction cache (keeping execution dedup history)",
            "已手动重连脚本监听并重置提取缓存（保留已执行去重记录）"
        ))
    }

    func notifyFeedbackSent(sessionID: String?, windowTitle: String?) {
        let sessionKey = RowFingerprint.normalizedSessionKey(sessionID: sessionID, windowTitle: windowTitle)
        cacheState.invalidateForNewTurn(sessionKey: sessionKey)
    }

    func notifyEnteredScheduledTarget(sessionID: String?, windowTitle: String? = nil) {
        let sessionKey = RowFingerprint.normalizedSessionKey(sessionID: sessionID, windowTitle: windowTitle)
        cacheState.invalidateForNewTurn(sessionKey: sessionKey)
        triggerImmediateScan()
    }

    private func reconnect() {
        misses = 0
        lastRecovery = ProcessInfo.processInfo.systemUptime
        detachObserver()
        attachIfPossible()
        triggerImmediateScan()
    }

    private func retryExtraction(_ key: String, sessionKey: String, isParseFailure: Bool) {
        let outcome = cacheState.recordExtractionFailure(
            hash: key,
            sessionKey: sessionKey,
            isParseFailure: isParseFailure,
            now: ProcessInfo.processInfo.systemUptime
        )
        if outcome.paused {
            log(tr(
                "Script extraction incomplete (attempt \(outcome.attempt)); paused for this turn (use Reconnect & Rescan to retry)",
                "脚本提取未完成（第 \(outcome.attempt) 次），已暂停本轮提取，可手动重新扫描"
            ))
        } else {
            log(tr(
                "Script extraction incomplete (attempt \(outcome.attempt)); will retry after backoff",
                "脚本提取未完成（第 \(outcome.attempt) 次），退避后重试"
            ))
        }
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

    private func axInt(_ element: AXUIElement, _ attribute: String) -> Int? {
        let (status, value) = readAttribute(element, attribute)
        guard status == .success, let number = value as? NSNumber else { return nil }
        return number.intValue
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

        foundTranscript = false
        defer {
            misses = foundTranscript ? 0 : misses + 1
            if misses >= 5, ProcessInfo.processInfo.systemUptime - lastRecovery >= 30 {
                log(tr(
                    "Transcript list unavailable across consecutive scans; reconnecting script watcher",
                    "连续未读到对话列表，正在重连脚本监听"
                ))
                reconnect()
            }
        }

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

        let tailRows = nonEmptyTailRows(in: transcript.list, maxCount: 3)
        guard !tailRows.isEmpty else { return false }

        foundTranscript = true
        let sessionID = sidebarMatcher.snapshot(in: window)?.selected?.sessionID
        let windowTitle = AX.text(window, kAXTitleAttribute)
        let isStreaming = GeminiReplySender.hasActiveStopButton(in: window)
        let sessionKey = RowFingerprint.normalizedSessionKey(sessionID: sessionID, windowTitle: windowTitle)
        cacheState.observeStreaming(sessionKey: sessionKey, isStreaming: isStreaming)

        var completeScripts: [MarkedLocalScript] = []
        var seenIDs = Set<String>()
        var sawIncomplete = false
        var pendingCopyCandidate: (hash: String, sessionKey: String, isLowEntropy: Bool, button: AXUIElement)?

        for row in tailRows {
            let rowIdentifier = AX.text(row, kAXIdentifierAttribute)
            let rowIndex = axInt(row, kAXIndexAttribute)
            var stack: [AXUIElement] = [row]
            var visited = 0
            var rowFoundComplete = false
            var replyCopyButton: AXUIElement?
            var rowTextFragments: [(text: String, y: CGFloat?)] = []
            var rowAuxiliaryTexts: [String] = []
            var sawRunMarkerAnywhereInRow = false

            while let current = stack.popLast(), visited < 2500 {
                visited += 1
                let role = AX.role(current) ?? ""

                if role == kAXStaticTextRole || role == kAXTextAreaRole {
                    if let text = nodeText(current) {
                        rowTextFragments.append((text, nodeYPosition(current)))
                        if text.contains("gemini-ax:run") {
                            sawRunMarkerAnywhereInRow = true
                        }
                        if text.contains("# gemini-ax:run"), let parsed = extractMarkedLocalScript(from: text) {
                            if parsed.isComplete {
                                rowFoundComplete = true
                                if seenIDs.insert(parsed.id).inserted {
                                    completeScripts.append(parsed)
                                }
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
                                if rowAuxiliaryTexts.count < 24 {
                                    rowAuxiliaryTexts.append(raw)
                                }
                            }
                        }
                    }
                } else if let aux = nodeText(current), aux.contains("gemini-ax:run") {
                    sawRunMarkerAnywhereInRow = true
                    if rowAuxiliaryTexts.count < 24 {
                        rowAuxiliaryTexts.append(aux)
                    }
                }

                if let children = AX.children(current), !children.isEmpty {
                    stack.append(contentsOf: children)
                }
            }

            // Reassemble syntax-highlighted code spans by visual line (same y-coordinate = same line)
            // so we extract pristine commands directly from AX with zero button clicks and zero Save sheets.
            if !rowFoundComplete, sawRunMarkerAnywhereInRow, !rowTextFragments.isEmpty {
                let orderedText = reassembleByVisualLine(rowTextFragments)
                let joinedExtracted = extractMarkedLocalScripts(fromMarkdown: orderedText)
                for item in joinedExtracted {
                    if item.isComplete {
                        rowFoundComplete = true
                        if seenIDs.insert(item.id).inserted {
                            completeScripts.append(item)
                        }
                    } else {
                        sawIncomplete = true
                    }
                }
            }

            // Safe fallback: only press the reply-level copy-button ("Copy response"), never code-widget buttons.
            if !rowFoundComplete, sawRunMarkerAnywhereInRow {
                let fingerprint = RowFingerprint.build(
                    windowTitle: windowTitle,
                    sessionID: sessionID,
                    rowIdentifier: rowIdentifier,
                    rowIndex: rowIndex,
                    textFragments: rowTextFragments.map(\.text),
                    auxiliaryTexts: rowAuxiliaryTexts
                )
                let decision = cacheState.evaluateFallbackRow(
                    fingerprint: fingerprint,
                    isStreaming: isStreaming,
                    hasReplyCopyButton: replyCopyButton != nil,
                    dryRun: dryRun,
                    hasPendingCopyCandidate: pendingCopyCandidate != nil,
                    now: ProcessInfo.processInfo.systemUptime
                )
                switch decision {
                case .useCached(let cached):
                    for item in cached where item.isComplete && seenIDs.insert(item.id).inserted {
                        rowFoundComplete = true
                        completeScripts.append(item)
                    }
                case .streamingIncomplete:
                    sawIncomplete = true
                case .scheduleCopy:
                    if let targetButton = replyCopyButton {
                        pendingCopyCandidate = (fingerprint.hash, sessionKey, fingerprint.isLowEntropy, targetButton)
                    }
                case .skipDiagnostic:
                    logDiagnosticOnce(
                        "unparsed|\(windowTitle ?? "")|\(sessionID ?? "")|\(rowTextFragments.count)|\(fingerprint.isLowEntropy)",
                        tr(
                            "Detected gemini-ax:run marker without a complete script block (streaming=\(isStreaming), replyBtn=\(replyCopyButton != nil), frags=\(rowTextFragments.count), lowEntropy=\(fingerprint.isLowEntropy), rowID=\(rowIdentifier ?? "nil"), rowIdx=\(rowIndex.map(String.init) ?? "nil"))",
                            "检测到 gemini-ax:run 但未解析出完整脚本(streaming=\(isStreaming), replyBtn=\(replyCopyButton != nil), frags=\(rowTextFragments.count), lowEntropy=\(fingerprint.isLowEntropy), rowID=\(rowIdentifier ?? "nil"), rowIdx=\(rowIndex.map(String.init) ?? "nil"))"
                        )
                    )
                }
            }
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
                sessionKey: candidate.sessionKey,
                isLowEntropy: candidate.isLowEntropy,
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
        sessionKey: String,
        isLowEntropy: Bool,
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

                guard self.isRunning, let copiedText else {
                    self.retryExtraction(hash, sessionKey: sessionKey, isParseFailure: false)
                    return
                }

                let extracted = extractMarkedLocalScripts(fromMarkdown: copiedText)
                guard !extracted.isEmpty, extracted.allSatisfy(\.isComplete) else {
                    self.retryExtraction(hash, sessionKey: sessionKey, isParseFailure: true)
                    return
                }

                self.cacheState.recordExtractionSuccess(
                    extracted,
                    fingerprint: RowFingerprint(hash: hash, isLowEntropy: isLowEntropy),
                    sessionKey: sessionKey
                )
                self.deliver(extracted, sessionID: sessionID, windowTitle: windowTitle)
            }
        }
    }
}
