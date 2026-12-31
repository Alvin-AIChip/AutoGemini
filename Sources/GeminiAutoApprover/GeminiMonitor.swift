import AppKit
import ApplicationServices
import GeminiAccessibility

private struct Subscription: Hashable {
    let element: AXUIElement
    let notification: String
}

private final class Observation {
    let pid: pid_t
    let application: AXUIElement
    private let observer: AXObserver
    private var requested = Set<Subscription>()
    private var registered = Set<Subscription>()
    private var retryable = Set<Subscription>()
    private var lastReportedCounts: (Int, Int)?
    private let onEvent: (String) -> Void

    var hasSubscriptions: Bool { !registered.isEmpty }
    var needsRegistrationRetry: Bool { !retryable.isEmpty }

    init?(pid: pid_t, onEvent: @escaping (String) -> Void) {
        var result: AXObserver?
        let status = AXObserverCreate(pid, { _, _, name, context in
            guard let context else { return }
            Unmanaged<Observation>.fromOpaque(context).takeUnretainedValue().onEvent(name as String)
        }, &result)
        guard status == .success, let result else {
            log(tr(
                "Failed to create AXObserver (\(status.rawValue))",
                "AXObserver 创建失败（\(status.rawValue)）"
            ))
            return nil
        }
        self.pid = pid
        self.application = AXUIElementCreateApplication(pid)
        self.observer = result
        self.onEvent = onEvent
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
    }

    func rebind(
        windows: [AXUIElement],
        transcripts: [Transcript],
        sidebarOutlines: [AXUIElement]
    ) {
        let layout = [kAXCreatedNotification, kAXLayoutChangedNotification]
        let messageChanges = [kAXLayoutChangedNotification, kAXRowCountChangedNotification]
        let sidebarChanges = [
            kAXLayoutChangedNotification,
            kAXRowCountChangedNotification,
            kAXSelectedRowsChangedNotification,
        ]
        var next = Set((layout + [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification])
            .map { Subscription(element: application, notification: $0) })
        for window in windows {
            next.formUnion((layout + [kAXTitleChangedNotification]).map { Subscription(element: window, notification: $0) })
        }
        for transcript in transcripts {
            for element in [transcript.scrollArea, transcript.list] {
                next.formUnion(messageChanges.map { Subscription(element: element, notification: $0) })
            }
        }
        for sidebarOutline in sidebarOutlines {
            next.formUnion(sidebarChanges.map { Subscription(element: sidebarOutline, notification: $0) })
        }
        guard next != requested else { return }
        for entry in registered.subtracting(next) {
            AXObserverRemoveNotification(observer, entry.element, entry.notification as CFString)
            registered.remove(entry)
        }
        retryable.formIntersection(next)
        let added = next.subtracting(requested)
        requested = next
        register(added, reportFailures: true)
        reportSubscriptions()
    }

    func retryRegistrations() -> Bool {
        let previousCount = registered.count
        register(retryable, reportFailures: false)
        guard registered.count > previousCount else { return false }
        reportSubscriptions()
        return true
    }

    private func register(_ entries: Set<Subscription>, reportFailures: Bool) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        for entry in entries {
            retryable.remove(entry)
            let result = AXObserverAddNotification(observer, entry.element, entry.notification as CFString, context)
            if result == .success || result == .notificationAlreadyRegistered {
                registered.insert(entry)
            } else if result == .cannotComplete {
                retryable.insert(entry)
            }
            if reportFailures, result != .success, result != .notificationAlreadyRegistered,
               result != .notificationUnsupported {
                log(tr(
                    "Failed to subscribe to \(entry.notification) (\(result.rawValue))",
                    "订阅 \(entry.notification) 失败（\(result.rawValue)）"
                ))
            }
        }
    }

    private func reportSubscriptions() {
        let counts = (registered.count, requested.count)
        guard lastReportedCounts.map({ $0 != counts }) ?? true else { return }
        lastReportedCounts = counts
        log(tr(
            "AXObserver PID \(pid), subscriptions \(counts.0)/\(counts.1)",
            "AXObserver PID \(pid)，订阅 \(counts.0)/\(counts.1)"
        ))
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

struct RetryBudget {
    private let delays: [TimeInterval]
    private var attempts = 0

    init(delays: [TimeInterval] = [0.3, 0.6, 1.2]) {
        self.delays = delays
    }

    mutating func nextDelay() -> TimeInterval? {
        guard attempts < delays.count else { return nil }
        defer { attempts += 1 }
        return delays[attempts]
    }

    mutating func reset() {
        attempts = 0
    }
}

enum MonitorIssue: Equatable {
    case accessibilityRevoked
    case pressFailed(Int32)
    case gateCapacityReached

    var summary: String {
        switch self {
        case .accessibilityRevoked:
            return tr(
                "Accessibility permission revoked; please re-authorize",
                "辅助功能权限已撤销，请重新授权"
            )
        case .pressFailed(let code):
            return tr(
                "Click returned error (\(code)); manual action required",
                "点击返回失败（\(code)），请人工处理"
            )
        case .gateCapacityReached:
            return tr(
                "Unresolved session limit reached (\(AttemptGate.historyLimit))",
                "未解决会话已达上限（\(AttemptGate.historyLimit)）"
            )
        }
    }
}

struct ObserverRecovery {
    private var nextAttempt: ContinuousClock.Instant?
    private var delay = 5

    mutating func shouldAttempt(at now: ContinuousClock.Instant, needed: Bool, retryPending: Bool) -> Bool {
        guard needed else {
            self = Self()
            return false
        }
        guard !retryPending, nextAttempt.map({ now >= $0 }) ?? true else { return false }
        nextAttempt = now + .seconds(delay)
        delay = min(60, delay * 2)
        return true
    }
}

final class GeminiMonitor {
    private struct StagedCardApproval {
        let conversation: Conversation
        let card: CardIdentity
        let content: CardContent
        let handle: DelayedActionHandle
    }

    private struct PendingSidebarPress {
        let sessionID: String
        let handle: DelayedActionHandle
    }

    private static let retryDelays = [1, 2, 4, 8]
    let dryRun: Bool
    private(set) var duration: MonitoringDuration
    private(set) var issue: MonitorIssue?
    var onStateChange: (() -> Void)?
    var onEnteredScheduledTarget: ((String?) -> Void)?
    var allowRedFlagPolling: Bool = true
    var allowBlueDotPolling: Bool = true
    var isExternalTaskBusy: () -> Bool = { false }
    var isAuxiliaryConfirmationPending: () -> Bool = { false }
    var enabled: Bool { session != nil }
    var remainingSeconds: Int64? { session?.remainingSeconds(at: clock.now) }
    var schedulerState: SchedulerState { scheduler.state }
    private let clock = ContinuousClock()
    private let delayController: AutoActionDelayController
    private let isTrusted: () -> Bool
    private let promptForTrust: () -> Bool
    private let idleGate: UserIdleGate
    private var scheduler: ConversationScheduler
    private var pinnedScheduleWindow: AXUIElement?
    private var stagedCardApprovals: [AXUIElement: StagedCardApproval] = [:]
    private var pendingSidebarPress: PendingSidebarPress?
    private var session: MonitoringSession?
    private var expirationTask: Task<Void, Never>?
    private var healthTimer: Timer?
    private var schedulerTimer: Timer?
    private let matcher = CardMatcher()
    private let sidebarMatcher = SidebarMatcher(
        maxPinned: SidebarMatcher.monitorMaxPinned,
        maxUnpinned: SidebarMatcher.monitorMaxUnpinned,
        maxScannedRows: SidebarMatcher.monitorMaxScannedRows
    )
    private let samples: CardSampleStore
    private let workspace = NSWorkspace.shared
    private var workspaceTokens: [NSObjectProtocol] = []
    private var observation: Observation?
    private var recovery = ObserverRecovery()
    private var launchRetry: DispatchWorkItem?
    private var registrationRetry: DispatchWorkItem?
    private var registrationRetryCount = 0
    private var pendingScan: Timer?
    private var pendingEvents = Set<String>()
    private var lastPID: pid_t?
    private var gate = AttemptGate()
    private var scanRetry = RetryBudget()
    private var lastStatus: String?
    private var lastBackgroundCandidateSummary = ""

    init(
        duration: MonitoringDuration = .defaultChoice,
        samples: CardSampleStore,
        dryRun: Bool = false,
        delayController: AutoActionDelayController = AutoActionDelayController(defaults: nil, initialDelaySeconds: 0, headlessMode: true),
        idleGate: UserIdleGate = UserIdleGate(),
        scheduler: ConversationScheduler = ConversationScheduler(),
        isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        promptForTrust: @escaping () -> Bool = {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
    ) {
        self.duration = duration
        self.samples = samples
        self.dryRun = dryRun
        self.delayController = delayController
        self.idleGate = idleGate
        self.scheduler = scheduler
        self.isTrusted = isTrusted
        self.promptForTrust = promptForTrust
    }

    private func cancelStagedCardApproval(for window: AXUIElement) {
        if let existing = stagedCardApprovals.removeValue(forKey: window) {
            existing.handle.cancel()
        }
    }

    private func cancelAllStagedCardApprovals() {
        for (_, entry) in stagedCardApprovals {
            entry.handle.cancel()
        }
        stagedCardApprovals.removeAll()
    }

    private func cancelPendingSidebarPress() {
        pendingSidebarPress?.handle.cancel()
        pendingSidebarPress = nil
    }

    func notifyExternalTaskStateChanged() {
        guard enabled, !dryRun else { return }
        switch scheduler.state {
        case .awaitingCard, .holdingForExternalTask, .idle:
            scheduleSchedulerCheck(after: 0.15)
        default:
            break
        }
    }

    func notifyFollowUpActionTriggered() {
        guard enabled, !dryRun else { return }
        guard case .awaitingCard = scheduler.state else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            guard let self, self.enabled, !self.dryRun, let observation = self.observation else { return }
            guard case .awaitingCard = self.scheduler.state else { return }
            let targetWin = self.resolveScheduledOrPrimaryWindow(in: self.orderedWindows(of: observation.application))
            let sidebar = targetWin.flatMap { self.sidebarMatcher.snapshot(in: $0) }
            let action = self.scheduler.finishTargetAttempt(
                .succeeded,
                customSuccessLog: tr(
                    "Auto-clicked trailing \"Yes\" in polled session; returning to origin session",
                    "轮询会话末尾「是 / Yes」已自动点击，正在切回原会话"
                )
            )
            self.syncPinnedWindowAfterTick()
            _ = self.executeSchedulerAction(
                action,
                sidebar: sidebar,
                reason: tr("Follow-up click complete", "追问点击完成")
            )
        }
    }

    func triggerImmediatePollIfIdle() {
        guard enabled, !dryRun else { return }
        scheduleSchedulerCheck(after: 0.25)
    }

    func toggle() {
        if enabled {
            if expireIfNeeded() { return }
            issue = nil
            stop()
            log(tr("Paused", "已暂停"))
            return
        }
        guard promptForTrust() else {
            issue = .accessibilityRevoked
            onStateChange?()
            log(tr(
                "Missing Accessibility permission. Authorize AutoGemini (or your terminal) in System Settings and enable again.",
                "辅助功能权限缺失。请授权启动终端或应用，然后重新开启。"
            ))
            return
        }
        issue = nil
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.6)
        startSession()
        startHealthTimer()
        onStateChange?()
        let modeLabel = dryRun
            ? tr("Dry-Run", "只读观察")
            : tr("Auto-Approve All", "自动全量通过")
        log(tr(
            "Started monitoring (\(modeLabel)) · \(duration.label)",
            "开始监听（\(modeLabel)） · \(duration.label)"
        ))
        subscribeToWorkspace()
        reconcile(reason: tr("Initial scan", "开启时扫描"))
    }

    func selectDuration(_ choice: MonitoringDuration) {
        guard choice != duration else { return }
        expireIfNeeded()
        duration = choice
        if enabled {
            startSession()
            log(tr(
                "Monitoring duration changed to \(choice.label)",
                "监听时长已改为 \(choice.label)"
            ))
        }
        onStateChange?()
    }

    private func startSession() {
        expirationTask?.cancel()
        expirationTask = nil
        let next = MonitoringSession(duration: duration, startedAt: clock.now)
        session = next
        guard let deadline = next.deadline else { return }
        let clock = self.clock
        expirationTask = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.session?.deadline == deadline else { return }
            self.expireIfNeeded()
        }
    }

    @discardableResult
    func expireIfNeeded() -> Bool {
        guard session?.hasExpired(at: clock.now) == true else { return false }
        stop()
        log(tr("Session duration elapsed; paused automatically", "运行时长已到，已自动暂停"))
        return true
    }

    private func startHealthTimer() {
        healthTimer?.invalidate()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.enabled, self.checkAccessibilityHealth(), !self.expireIfNeeded() else { return }
            if self.recovery.shouldAttempt(
                at: self.clock.now,
                needed: self.observation?.needsRegistrationRetry ?? true,
                retryPending: self.launchRetry != nil || self.registrationRetry != nil
            ) {
                if let observation = self.observation {
                    if observation.retryRegistrations() {
                        self.scan(reason: tr("Health check subscription recovery", "巡检恢复订阅"))
                        return
                    }
                } else {
                    self.reconcile(
                        reason: tr("Health check reconnect", "巡检重连"),
                        launchAttempt: Self.retryDelays.count
                    )
                    return
                }
            }
            let sidebarPollingEnabled = self.allowRedFlagPolling || self.allowBlueDotPolling
            let idleAllowed = !self.idleGate.isFrontmost || self.idleGate.decision() == .allow
            if sidebarPollingEnabled,
               idleAllowed,
               Self.shouldRunPeriodicPoll(
                   enabled: self.enabled,
                   dryRun: self.dryRun,
                   schedulerState: self.scheduler.state,
                   hasSchedulerTimer: self.schedulerTimer?.isValid == true,
                   now: self.clock.now
               ) {
                let pollReason = self.idleGate.isFrontmost
                    ? tr("Frontmost idle sidebar poll", "前台空闲侧栏轮询")
                    : tr("Background periodic sidebar poll", "后台定时侧栏轮询")
                self.scan(reason: pollReason)
            }
        }
        healthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @discardableResult
    func checkAccessibilityHealth() -> Bool {
        guard enabled else { return true }
        guard isTrusted() else {
            stop()
            issue = .accessibilityRevoked
            log(tr(
                "Accessibility permission was revoked; paused monitoring automatically. Please re-authorize and re-enable.",
                "辅助功能权限已被撤销，已自动暂停监听，请重新授权后开启"
            ))
            onStateChange?()
            return false
        }
        return true
    }

    func stop() {
        let wasEnabled = enabled
        session = nil
        recovery = ObserverRecovery()
        gate = AttemptGate()
        cancelAllStagedCardApprovals()
        cancelPendingSidebarPress()
        delayController.cancelAllCountdowns()
        expirationTask?.cancel()
        expirationTask = nil
        healthTimer?.invalidate()
        healthTimer = nil
        schedulerTimer?.invalidate()
        schedulerTimer = nil
        scheduler.reset()
        pinnedScheduleWindow = nil
        for token in workspaceTokens { workspace.notificationCenter.removeObserver(token) }
        workspaceTokens.removeAll()
        detach()
        lastStatus = nil
        lastBackgroundCandidateSummary = ""
        if wasEnabled { onStateChange?() }
    }

    private func subscribeToWorkspace() {
        let names = [NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didDeactivateApplicationNotification]
        workspaceTokens = names.map { name in
            workspace.notificationCenter.addObserver(forName: name, object: workspace, queue: .main) { [weak self] note in
                guard let self, self.enabled,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == geminiBundleID else { return }
                if name == NSWorkspace.didTerminateApplicationNotification,
                   app.processIdentifier == self.observation?.pid {
                    self.detach()
                }
                if name == NSWorkspace.didDeactivateApplicationNotification, !self.dryRun {
                    self.scheduleSchedulerCheck(after: 0.3)
                }
                self.reconcile(reason: tr("Gemini lifecycle", "Gemini 生命周期"))
            }
        }
    }

    private func detach() {
        launchRetry?.cancel()
        launchRetry = nil
        resetRegistrationRetry()
        cancelAllStagedCardApprovals()
        cancelPendingSidebarPress()
        pendingScan?.invalidate()
        pendingScan = nil
        schedulerTimer?.invalidate()
        schedulerTimer = nil
        scheduler.reset()
        pinnedScheduleWindow = nil
        pendingEvents.removeAll()
        scanRetry.reset()
        lastBackgroundCandidateSummary = ""
        if let observation {
            log(tr(
                "Released AXObserver for Gemini PID \(observation.pid)",
                "已释放 Gemini PID \(observation.pid) 的 AXObserver"
            ))
        }
        observation = nil
    }

    private func runningGeminiApplications() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID)
            .filter { !$0.isTerminated }
    }

    private func reconcile(reason: String, launchAttempt: Int = 0) {
        guard enabled, checkAccessibilityHealth(), !expireIfNeeded() else { return }
        let apps = runningGeminiApplications()
        guard apps.count == 1, let app = apps.first else {
            detach()
            status(apps.isEmpty
                ? tr("Waiting for Gemini to launch", "等待 Gemini 启动")
                : tr("Multiple Gemini main client instances detected; waiting for a single instance", "有多个 Gemini 主客户端实例，等待唯一实例")
            )
            return
        }
        let pid = app.processIdentifier
        if let observation, observation.pid == pid {
            if registrationRetry == nil, observation.needsRegistrationRetry {
                registrationRetryCount = 0
                scheduleRegistrationRetry(for: observation)
            }
            return
        }
        detach()
        if lastPID != pid {
            gate = AttemptGate()
            lastPID = pid
        }
        guard let next = Observation(pid: pid, onEvent: { [weak self] in
            self?.scanRetry.reset()
            self?.scheduleScan($0)
        }) else {
            guard launchAttempt < Self.retryDelays.count else {
                status(tr(
                    "Gemini AXObserver not ready yet; waiting for health check or app activation",
                    "Gemini AXObserver 尚未就绪，等待巡检或应用激活"
                ))
                return
            }
            let work = DispatchWorkItem { [weak self] in
                self?.launchRetry = nil
                self?.reconcile(reason: reason, launchAttempt: launchAttempt + 1)
            }
            launchRetry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(Self.retryDelays[launchAttempt]), execute: work)
            return
        }
        observation = next
        lastStatus = nil
        scan(reason: reason)
    }

    private func resetRegistrationRetry() {
        registrationRetry?.cancel()
        registrationRetry = nil
        registrationRetryCount = 0
    }

    private func scheduleRegistrationRetry(for observation: Observation) {
        guard observation.needsRegistrationRetry else {
            resetRegistrationRetry()
            return
        }
        let delays = Self.retryDelays
        guard registrationRetry == nil, registrationRetryCount < delays.count else { return }
        let delay = delays[registrationRetryCount]
        registrationRetryCount += 1
        let work = DispatchWorkItem { [weak self, weak observation] in
            guard let self, let observation, self.enabled, self.observation === observation,
                  !self.expireIfNeeded() else { return }
            self.registrationRetry = nil
            if observation.retryRegistrations() {
                self.scan(reason: tr("Subscription recovered", "订阅恢复"))
            }
            if observation.needsRegistrationRetry, self.registrationRetryCount == delays.count {
                log(tr(
                    "Gemini PID \(observation.pid) still has pending AX notifications; waiting for health check or activation",
                    "Gemini PID \(observation.pid) 仍有通知未就绪，等待巡检或应用激活"
                ))
            }
            self.scheduleRegistrationRetry(for: observation)
        }
        registrationRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: work)
    }

    private func scheduleScan(_ event: String, delay: TimeInterval = 0.125) {
        guard enabled else { return }
        pendingEvents.insert(event)
        guard pendingScan == nil else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.pendingScan = nil
            let events = self.pendingEvents.sorted().joined(separator: ", ")
            self.pendingEvents.removeAll()
            self.scan(reason: events)
        }
        pendingScan = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func orderedWindows(of app: AXUIElement) -> [AXUIElement] {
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

    private func resolveScheduledOrPrimaryWindow(in windows: [AXUIElement]) -> AXUIElement? {
        if let pinned = pinnedScheduleWindow {
            if windows.contains(pinned) {
                return pinned
            }
            // The window that was running sidebar polling was closed; reset scheduler cleanly.
            scheduler.reset()
            pinnedScheduleWindow = nil
        }
        return windows.first
    }

    private func syncPinnedWindowAfterTick(activeWindow: AXUIElement? = nil) {
        switch scheduler.state {
        case .idle, .cooldown:
            pinnedScheduleWindow = nil
        default:
            if pinnedScheduleWindow == nil, let activeWindow {
                pinnedScheduleWindow = activeWindow
            }
        }
    }

    static func shouldRetryTransiently(_ scan: CardScan) -> Bool {
        switch scan {
        case .unavailable:
            return true
        case .manual(_, let sample):
            return sample?.controls == .missing
        case .clear, .pending:
            return false
        }
    }

    enum SidebarPressRetryOutcome: Equatable {
        case succeeded(retried: Bool, firstResult: AXError, retryResult: AXError?, freshFound: Bool)
        case failed(firstResult: AXError, retryResult: AXError?, freshFound: Bool)
    }

    static func isAcceptedSidebarPressResult(_ result: AXError) -> Bool {
        result == .success || result == .attributeUnsupported
    }

    static func isRetryableSidebarPressError(_ result: AXError) -> Bool {
        result == .failure || result == .invalidUIElement
    }

    static func performSidebarPressWithSingleRetry<Button>(
        initialButton: Button,
        press: (Button) -> AXError,
        refetchFreshButton: () -> Button?,
        canPress: (Button) -> Bool
    ) -> SidebarPressRetryOutcome {
        let firstResult = press(initialButton)
        if isAcceptedSidebarPressResult(firstResult) {
            return .succeeded(retried: false, firstResult: firstResult, retryResult: nil, freshFound: false)
        }
        guard isRetryableSidebarPressError(firstResult) else {
            return .failed(firstResult: firstResult, retryResult: nil, freshFound: false)
        }
        guard let freshButton = refetchFreshButton(), canPress(freshButton) else {
            return .failed(firstResult: firstResult, retryResult: nil, freshFound: false)
        }
        let retryResult = press(freshButton)
        if isAcceptedSidebarPressResult(retryResult) {
            return .succeeded(retried: true, firstResult: firstResult, retryResult: retryResult, freshFound: true)
        }
        return .failed(firstResult: firstResult, retryResult: retryResult, freshFound: true)
    }

    static func shouldRunPeriodicPoll(
        enabled: Bool,
        dryRun: Bool,
        schedulerState: SchedulerState,
        hasSchedulerTimer: Bool = false,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard enabled, !dryRun else { return false }
        if case .cooldown(let until) = schedulerState, now >= until { return true }
        return schedulerState == .idle || !hasSchedulerTimer
    }

    static func shouldRunBackgroundPoll(
        enabled: Bool,
        dryRun: Bool,
        isFrontmost: Bool,
        schedulerState: SchedulerState,
        hasSchedulerTimer: Bool = false,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard !isFrontmost else { return false }
        return shouldRunPeriodicPoll(
            enabled: enabled,
            dryRun: dryRun,
            schedulerState: schedulerState,
            hasSchedulerTimer: hasSchedulerTimer,
            now: now
        )
    }

    static func canProcessCurrentCard(in state: SchedulerState) -> Bool {
        switch state {
        case .switchingTo, .returningTo: return false
        default: return true
        }
    }

    func updateCapacityIssue(for attempts: AttemptGate) {
        if attempts.isAtCapacity {
            guard issue != .gateCapacityReached else { return }
            issue = .gateCapacityReached
        } else {
            guard issue == .gateCapacityReached else { return }
            issue = nil
        }
        onStateChange?()
    }

    func clearPressIssueIfNeeded() {
        guard case .pressFailed = issue else { return }
        issue = nil
        onStateChange?()
    }

    static var triggeredAllowClickOutcome: String {
        tr("Triggered Allow click", "已触发允许点击")
    }

    func recordPressOutcome(canPress: Bool, pressAction: () -> AXError) -> (outcome: String, shouldRetry: Bool) {
        if !canPress {
            return (tr("Allow button temporarily unavailable; waiting to retry", "允许按钮暂不可用，等待重试"), true)
        }
        if dryRun {
            return (tr("Allow button ready · Dry-Run", "允许按钮可用 · 只读观察"), false)
        }
        let pressResult = pressAction()
        if pressResult == .success {
            clearPressIssueIfNeeded()
            return (Self.triggeredAllowClickOutcome, false)
        }
        issue = .pressFailed(pressResult.rawValue)
        onStateChange?()
        return (tr("Click failed (\(pressResult.rawValue))", "点击返回失败（\(pressResult.rawValue)）"), false)
    }

    private func buildPollCandidates(
        from sidebar: SidebarSnapshot?,
        in window: AXUIElement,
        openSessionsAcrossAllWindows: Set<String>
    ) -> [SidebarPollCandidate] {
        guard let sidebar else { return [] }
        if scheduler.state == .idle, GeminiReplySender.hasUnsentComposerDraft(in: window) {
            return []
        }
        var candidates: [SidebarPollCandidate] = []
        if allowRedFlagPolling {
            for item in sidebar.backgroundNeedingAttention where !openSessionsAcrossAllWindows.contains(item.sessionID) {
                candidates.append(
                    SidebarPollCandidate(
                        sessionID: item.sessionID,
                        kind: .redFlag,
                        badgeSignature: item.badgeSignature
                    )
                )
            }
        }
        if allowBlueDotPolling {
            for item in sidebar.backgroundBlueDots where !openSessionsAcrossAllWindows.contains(item.sessionID) {
                candidates.append(
                    SidebarPollCandidate(
                        sessionID: item.sessionID,
                        kind: .blueDot,
                        badgeSignature: item.badgeSignature
                    )
                )
            }
        }
        return candidates
    }

    /// Directly handles any visible inline confirmation cards in secondary open Gemini OS windows without switching tabs.
    private func processSecondaryWindowInPlace(
        window: AXUIElement,
        transcript: Transcript,
        sidebar: SidebarSnapshot?,
        app: AXUIElement,
        reason: String
    ) {
        let conversation = Conversation(
            window: window,
            title: AX.text(window, kAXTitleAttribute),
            sessionID: sidebar?.selected?.sessionID
        )
        let result = matcher.scan(transcript)
        switch result {
        case .unavailable:
            break
        case .clear:
            cancelStagedCardApproval(for: window)
            if let previous = gate.previous(in: conversation),
               matcher.previousRowIsRetired(previous, in: transcript) {
                gate.clear(in: conversation)
                updateCapacityIssue(for: gate)
                clearPressIssueIfNeeded()
            }
        case .manual(_, let sample):
            cancelStagedCardApproval(for: window)
            if let sample { samples.record(sample) }
        case .pending(let card, let content, let permission, let sample):
            samples.record(sample)
            report(
                card,
                content: content,
                permission: permission,
                in: conversation,
                targetWindow: window,
                app: app,
                sidebar: sidebar,
                isScheduledWindow: false,
                reason: tr("\(reason)·SecondaryWindow", "\(reason)·副窗口直批")
            )
        }
    }

    private func scan(reason: String) {
        guard enabled, checkAccessibilityHealth(), !expireIfNeeded(), let observation else { return }
        AXUIElementSetAttributeValue(observation.application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        let windows = orderedWindows(of: observation.application)
        let activeWindowSet = Set(windows)
        for trackedWin in Array(stagedCardApprovals.keys) where !activeWindowSet.contains(trackedWin) {
            cancelStagedCardApproval(for: trackedWin)
        }
        if !windows.isEmpty {
            if gate.pruneUnresolved(keepingWindows: activeWindowSet) > 0 {
                updateCapacityIssue(for: gate)
            }
        }

        var windowContexts: [(window: AXUIElement, transcript: Transcript?, sidebar: SidebarSnapshot?)] = []
        var openSelectedSessions = Set<String>()
        for win in windows {
            let tr = matcher.transcript(in: win)
            let sb = sidebarMatcher.snapshot(in: win)
            if let selID = sb?.selected?.sessionID {
                openSelectedSessions.insert(selID)
            }
            windowContexts.append((win, tr, sb))
        }

        observation.rebind(
            windows: windows,
            transcripts: windowContexts.compactMap(\.transcript),
            sidebarOutlines: windowContexts.compactMap { $0.sidebar?.outline }
        )
        scheduleRegistrationRetry(for: observation)
        guard observation.hasSubscriptions else {
            let message = observation.needsRegistrationRetry
                ? tr("Waiting for Gemini accessibility notifications to become ready", "等待 Gemini 辅助功能通知就绪")
                : tr("Gemini currently exposes no usable accessibility notifications", "Gemini 当前没有可用的辅助功能通知")
            status(message, reason: reason)
            return
        }

        guard let primaryWin = resolveScheduledOrPrimaryWindow(in: windows),
              let primaryCtx = windowContexts.first(where: { $0.window == primaryWin }) else {
            status(tr("Unable to locate active Gemini window", "未定位到 Gemini 活动窗口"), reason: reason)
            scheduleTransientRetry(tr("Window retry scan", "窗口补扫"))
            return
        }

        // First, approve any visible pending inline cards in OTHER open Gemini windows in-place (zero tab switching).
        for ctx in windowContexts where ctx.window != primaryWin {
            if let tr = ctx.transcript {
                processSecondaryWindowInPlace(
                    window: ctx.window,
                    transcript: tr,
                    sidebar: ctx.sidebar,
                    app: observation.application,
                    reason: reason
                )
            }
        }

        let sidebar = primaryCtx.sidebar
        let redCount = sidebar?.backgroundNeedingAttention.filter { !openSelectedSessions.contains($0.sessionID) }.count ?? 0
        let blueCount = sidebar?.backgroundBlueDots.filter { !openSelectedSessions.contains($0.sessionID) }.count ?? 0
        let summaryKey = "\(redCount)|\(blueCount)"
        if dryRun {
            if summaryKey != lastBackgroundCandidateSummary {
                lastBackgroundCandidateSummary = summaryKey
                if redCount > 0 || blueCount > 0 {
                    log(tr(
                        "[\(reason)] Detected sidebar candidate sessions (Red Flags: \(redCount), Blue Dots: \(blueCount), Dry-Run only)",
                        "[\(reason)] 检测到侧栏候选会话（小红旗：\(redCount)，小蓝点：\(blueCount)，仅观察）"
                    ))
                }
            }
        } else {
            lastBackgroundCandidateSummary = summaryKey
        }

        guard let transcript = primaryCtx.transcript else {
            status(tr("Unable to locate active Gemini message list", "未定位到 Gemini 活动消息列表"), reason: reason)
            scheduleTransientRetry(tr("Message list retry scan", "消息列表补扫"))
            return
        }
        let conversation = Conversation(
            window: primaryWin,
            title: AX.text(primaryWin, kAXTitleAttribute),
            sessionID: sidebar?.selected?.sessionID
        )
        let result = matcher.scan(transcript)
        guard enabled, !expireIfNeeded() else { return }

        let hasActiveCard: Bool
        if case .pending = result {
            hasActiveCard = true
        } else {
            hasActiveCard = false
            if case .unavailable = result {
                // Keep staged card approval intact across transient AX unavailable hiccups.
            } else {
                cancelStagedCardApproval(for: primaryWin)
            }
        }

        if pendingSidebarPress != nil {
            if idleGate.isUserActivelyUsingGemini {
                cancelPendingSidebarPress()
                scheduler.reset()
                syncPinnedWindowAfterTick()
                log(tr(
                    "[\(reason)] [Demo Delay] User interaction detected; cancelled delayed sidebar session switch",
                    "[\(reason)] [演示延迟] 检测到用户正在操作，已取消延迟中的侧栏会话切换"
                ))
            } else if case .switchingTo(_, _, let returnTo, 1, _) = scheduler.state,
                      hasActiveCard || sidebar?.selected?.sessionID != returnTo {
                cancelPendingSidebarPress()
                scheduler.reset()
                syncPinnedWindowAfterTick()
            } else {
                return
            }
        }

        let previousState = scheduler.state
        let busy = isExternalTaskBusy() || (scheduler.state == .idle && isAuxiliaryConfirmationPending())
        let targetActionPending = stagedCardApprovals[primaryWin] != nil || isAuxiliaryConfirmationPending()
        let candidates = buildPollCandidates(
            from: sidebar,
            in: primaryWin,
            openSessionsAcrossAllWindows: openSelectedSessions
        )
        let schedulerAction = scheduler.tick(
            selectedID: sidebar?.selected?.sessionID,
            backgroundCandidates: candidates,
            hasActiveCardInCurrentSession: hasActiveCard,
            isExternalTaskBusy: busy,
            isTargetActionPending: targetActionPending,
            dryRun: dryRun,
            idleGate: idleGate
        )
        syncPinnedWindowAfterTick(activeWindow: primaryWin)
        if previousState != scheduler.state, case .awaitingCard(let targetID, _, _, _, _) = scheduler.state {
            onEnteredScheduledTarget?(targetID)
        }
        if executeSchedulerAction(schedulerAction, sidebar: sidebar, reason: reason) {
            return
        }
        guard Self.canProcessCurrentCard(in: scheduler.state) else { return }

        switch result {
        case .unavailable:
            status(tr("Message tree temporarily unreadable", "消息树暂不可读"), reason: reason)
            scheduleTransientRetry(tr("Message tree retry scan", "消息树补扫"))
        case .clear:
            scanRetry.reset()
            if let previous = gate.previous(in: conversation) {
                guard matcher.previousRowIsRetired(previous, in: transcript),
                      orderedWindows(of: observation.application).contains(primaryWin),
                      AX.text(primaryWin, kAXTitleAttribute) == conversation.title,
                      matcher.transcript(in: primaryWin)?.list == transcript.list,
                      enabled, !expireIfNeeded() else {
                    status(tr("Previous card retirement not yet confirmed", "原卡片结束状态未确认"), reason: reason)
                    return
                }
                gate.clear(in: conversation)
                updateCapacityIssue(for: gate)
                clearPressIssueIfNeeded()
                status(
                    dryRun
                        ? tr("Card retired · Dry-Run", "卡片结束等待确认 · 只读观察")
                        : tr("Card retired", "卡片结束等待确认"),
                    reason: reason
                )
                if scheduler.isAwaitingRetirement(for: conversation.sessionID) {
                    let returnAction = scheduler.finishTargetAttempt(.succeeded)
                    syncPinnedWindowAfterTick(activeWindow: primaryWin)
                    _ = executeSchedulerAction(returnAction, sidebar: sidebar, reason: reason)
                }
                return
            }
            status(tr("No pending confirmation card in current message", "当前消息无待确认卡片"), reason: reason)
        case .manual(let message, let sample):
            if let sample { samples.record(sample) }
            status(message, reason: reason)
            if Self.shouldRetryTransiently(result) {
                scheduleTransientRetry(tr("Card mount retry scan", "卡片挂载补扫"))
            } else {
                scanRetry.reset()
                if scheduler.isAwaitingCard(for: conversation.sessionID) {
                    let returnAction = scheduler.finishTargetAttempt(.needsManualAttention)
                    syncPinnedWindowAfterTick(activeWindow: primaryWin)
                    _ = executeSchedulerAction(returnAction, sidebar: sidebar, reason: reason)
                }
            }
        case .pending(let card, let content, let permission, let sample):
            samples.record(sample)
            report(
                card,
                content: content,
                permission: permission,
                in: conversation,
                targetWindow: primaryWin,
                app: observation.application,
                sidebar: sidebar,
                isScheduledWindow: true,
                reason: reason
            )
        }
    }

    private func scheduleSchedulerCheck(after delay: TimeInterval) {
        guard enabled else { return }
        schedulerTimer?.invalidate()
        let timer = Timer(timeInterval: max(0.05, delay), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.schedulerTimer = nil
            self.scan(reason: tr("Sidebar poll recheck", "侧栏轮询复查"))
        }
        schedulerTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func axBoolAttribute(_ element: AXUIElement, _ key: String) -> Bool {
        let (status, value) = readAttribute(element, key)
        guard status == .success, let value, CFGetTypeID(value) == CFBooleanGetTypeID() else {
            return false
        }
        return CFEqual(value, kCFBooleanTrue)
    }

    private func isRowSelectedSettable(_ row: AXUIElement?) -> Bool? {
        guard let row else { return nil }
        var settable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(row, kAXSelectedAttribute as CFString, &settable)
        guard status == .success else { return nil }
        return settable.boolValue
    }

    @discardableResult
    private func performImmediateSidebarPress(
        sessionID: String,
        message: String,
        sidebar: SidebarSnapshot?,
        reason: String
    ) -> Bool {
        guard let initialConversation = sidebar?.conversation(for: sessionID),
              AX.canPress(initialConversation.button) else {
            log(tr(
                "[\(reason)] Target sidebar session button unavailable; aborted current poll round",
                "[\(reason)] 侧栏目标会话按钮暂不可用，已中止本轮轮询"
            ))
            if let retryAfter = scheduler.handlePressFailure() {
                syncPinnedWindowAfterTick()
                scheduleSchedulerCheck(after: retryAfter)
            }
            return false
        }
        log("[\(reason)] \(message)")
        let targetWindow = pinnedScheduleWindow ?? observation.flatMap { orderedWindows(of: $0.application).first }
        var latestConversation: SidebarConversation? = initialConversation
        let outcome = Self.performSidebarPressWithSingleRetry(
            initialButton: initialConversation.button,
            press: { AX.press($0) },
            refetchFreshButton: { [weak self] in
                guard let self, let targetWindow else { return nil }
                let freshSidebar = self.sidebarMatcher.snapshot(in: targetWindow)
                let freshConv = freshSidebar?.conversation(for: sessionID)
                latestConversation = freshConv
                return freshConv?.button
            },
            canPress: { AX.canPress($0) }
        )
        switch outcome {
        case .succeeded(let retried, let firstResult, let retryResult, _):
            if retried {
                log(tr(
                    "[\(reason)] Sidebar switch initial click failed (\(firstResult.rawValue)); single fresh-snapshot retry succeeded (\(retryResult?.rawValue ?? 0))",
                    "[\(reason)] 侧栏切换首次失败（\(firstResult.rawValue)），同窗口刷新快照重试成功（\(retryResult?.rawValue ?? 0)）"
                ))
            }
            scheduleSchedulerCheck(after: 0.4)
            return true
        case .failed(let firstResult, let retryResult, let freshFound):
            let appActive = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == geminiBundleID
            let windowMinimized = targetWindow.map { axBoolAttribute($0, kAXMinimizedAttribute) } ?? false
            let retryText = retryResult.map { String($0.rawValue) } ?? "none"
            let settableText = isRowSelectedSettable(latestConversation?.row).map { $0 ? "true" : "false" } ?? "unknown"
            log(tr(
                "[\(reason)] Sidebar switch click failed (\(firstResult.rawValue)); aborted current poll round (appActive=\(appActive), windowMinimized=\(windowMinimized), freshFound=\(freshFound), retryResult=\(retryText), rowSelectedSettable=\(settableText))",
                "[\(reason)] 侧栏切换点击失败（\(firstResult.rawValue)），已中止本轮轮询（appActive=\(appActive), windowMinimized=\(windowMinimized), freshFound=\(freshFound), retryResult=\(retryText), rowSelectedSettable=\(settableText)）"
            ))
            if let retryAfter = scheduler.handlePressFailure() {
                syncPinnedWindowAfterTick()
                scheduleSchedulerCheck(after: retryAfter)
            }
            return false
        }
    }

    @discardableResult
    private func executeSchedulerAction(
        _ action: SchedulerAction,
        sidebar: SidebarSnapshot?,
        reason: String
    ) -> Bool {
        switch action {
        case .none:
            return false
        case .logOnly(let message):
            log("[\(reason)] \(message)")
            return false
        case .logAndScheduleCheck(let message, let delay):
            log("[\(reason)] \(message)")
            scheduleSchedulerCheck(after: delay)
            return false
        case .scheduleCheck(let delay):
            scheduleSchedulerCheck(after: delay)
            return false
        case .pressConversation(let sessionID, let message):
            guard !dryRun else { return false }
            guard let button = sidebar?.button(for: sessionID), AX.canPress(button) else {
                log(tr(
                    "[\(reason)] Target sidebar session button unavailable; aborted current poll round",
                    "[\(reason)] 侧栏目标会话按钮暂不可用，已中止本轮轮询"
                ))
                if let retryAfter = scheduler.handlePressFailure() {
                    syncPinnedWindowAfterTick()
                    scheduleSchedulerCheck(after: retryAfter)
                }
                return false
            }

            let actionDelay = delayController.delaySeconds
            guard actionDelay > 0.005 else {
                cancelPendingSidebarPress()
                return performImmediateSidebarPress(sessionID: sessionID, message: message, sidebar: sidebar, reason: reason)
            }

            if pendingSidebarPress?.sessionID == sessionID {
                return true
            }
            cancelPendingSidebarPress()

            let actionTitle: String
            let detail: String
            switch scheduler.state {
            case .switchingTo(_, let kind, _, let hops, _):
                actionTitle = hops > 1
                    ? tr("Auto-chain to next sidebar \(kind.displayLabel) session", "自动连跳至下一个侧栏\(kind.displayLabel)会话")
                    : tr("Auto-switch to sidebar \(kind.displayLabel) session", "自动切换至侧栏\(kind.displayLabel)会话")
                detail = hops > 1
                    ? tr("Burst chained poll hop #\(hops)", "突发连续轮询第 \(hops) 跳")
                    : tr("Background sidebar session inspection", "侧栏后台会话巡检")
            case .returningTo:
                actionTitle = tr("Auto-return to origin session", "自动切回原会话")
                detail = message
            default:
                actionTitle = tr("Auto-switch sidebar session", "自动切换侧栏会话")
                detail = message
            }
            let sec = AutoActionDelayController.formatSeconds(actionDelay)
            log(tr(
                "[\(reason)] [Demo Delay] \(message) (switching in \(sec)s)",
                "[\(reason)] [演示延迟] \(message)（将在 \(sec) 秒后执行切换）"
            ))

            if let handle = delayController.scheduleDelayedAction(
                token: "sidebar-press",
                actionTitle: actionTitle,
                detail: detail,
                action: { [weak self] in
                    guard let self else { return }
                    self.pendingSidebarPress = nil
                    guard self.enabled, !self.dryRun, !self.expireIfNeeded(), let observation = self.observation else {
                        return
                    }
                    guard !self.idleGate.isUserActivelyUsingGemini else {
                        log(tr(
                            "[Demo Delay] User interaction detected; aborted pending sidebar session switch",
                            "[演示延迟] 检测到用户正在操作，已中止即将执行的侧栏会话切换"
                        ))
                        self.scheduler.reset()
                        self.syncPinnedWindowAfterTick()
                        return
                    }
                    let windows = self.orderedWindows(of: observation.application)
                    guard let targetWin = self.resolveScheduledOrPrimaryWindow(in: windows) else {
                        self.scheduler.reset()
                        self.syncPinnedWindowAfterTick()
                        return
                    }
                    let freshSidebar = self.sidebarMatcher.snapshot(in: targetWin)
                    if case .switchingTo(let targetID, _, let returnTo, let hops, _) = self.scheduler.state {
                        if hops == 1 {
                            let currentHasCard: Bool
                            if let tr = self.matcher.transcript(in: targetWin), case .pending = self.matcher.scan(tr) {
                                currentHasCard = true
                            } else {
                                currentHasCard = false
                            }
                            let openElsewhere = windows.contains { w in
                                w != targetWin && self.sidebarMatcher.snapshot(in: w)?.selected?.sessionID == targetID
                            }
                            if freshSidebar?.selected?.sessionID != returnTo
                                || GeminiReplySender.hasUnsentComposerDraft(in: targetWin)
                                || currentHasCard
                                || openElsewhere {
                                self.scheduler.reset()
                                self.syncPinnedWindowAfterTick()
                                self.scan(reason: tr("Pre-switch state change recheck", "侧栏切换前状态变更重检"))
                                return
                            }
                        }
                        self.scheduler.refreshPendingTransitionStart()
                        _ = self.performImmediateSidebarPress(
                            sessionID: sessionID,
                            message: message,
                            sidebar: freshSidebar,
                            reason: tr("\(reason)·DelayElapsed", "\(reason)·延迟到期")
                        )
                    } else if case .returningTo = self.scheduler.state {
                        self.scheduler.refreshPendingTransitionStart()
                        _ = self.performImmediateSidebarPress(
                            sessionID: sessionID,
                            message: message,
                            sidebar: freshSidebar,
                            reason: tr("\(reason)·DelayElapsed", "\(reason)·延迟到期")
                        )
                    }
                }
            ) {
                pendingSidebarPress = PendingSidebarPress(sessionID: sessionID, handle: handle)
            }
            return true
        }
    }

    private func scheduleTransientRetry(_ reason: String) {
        guard let delay = scanRetry.nextDelay() else { return }
        scheduleScan(reason, delay: delay)
    }

    private func performVerifiedCardPress(
        _ current: CardIdentity,
        permission: PermissionCard,
        in conversation: Conversation,
        targetWindow: AXUIElement,
        sidebar: SidebarSnapshot?,
        isScheduledWindow: Bool,
        reason: String
    ) {
        let canPress = AX.canPress(current.button)
        guard enabled, !expireIfNeeded() else { return }
        var didTriggerSuccess = false
        let result = recordPressOutcome(canPress: canPress) {
            let err = AX.press(current.button)
            if err == .success {
                didTriggerSuccess = true
            }
            return err
        }
        if result.shouldRetry {
            status(result.outcome, reason: reason)
            scheduleTransientRetry(tr("Button readiness retry scan", "按钮就绪补扫"))
            return
        }
        scanRetry.reset()
        gate.record(current, in: conversation)
        let outcome = result.outcome
        let category = permission.category?.label ?? tr("Unclassified", "未归类")
        let displayCategory = permission.category == .mcp && permission.evidence == .cardText
            ? tr("\(category) (candidate)", "\(category)（候选）")
            : category
        var fields = [tr("Pending Card · \(displayCategory)", "待确认卡片 · \(displayCategory)")]
        fields.append(tr("Evidence: \(permission.evidence.label)", "依据：\(permission.evidence.label)"))
        if let provider = permission.provider {
            fields.append(provider)
        } else if permission.category == .mcp {
            fields.append(tr("Source unverified", "来源未核实"))
        }
        if let operation = permission.operation { fields.append(operation) }
        fields.append(tr("Parameters: \(permission.parameters.label)", "参数：\(permission.parameters.label)"))
        fields.append(outcome)
        status(fields.joined(separator: " · "), reason: reason, alwaysLog: true)
        if isScheduledWindow, scheduler.isAwaitingCard(for: conversation.sessionID) {
            if didTriggerSuccess {
                let awaitAction = scheduler.markTargetApprovalTriggered()
                syncPinnedWindowAfterTick(activeWindow: targetWindow)
                _ = executeSchedulerAction(awaitAction, sidebar: sidebar, reason: reason)
            } else {
                let returnAction = scheduler.finishTargetAttempt(.failed)
                syncPinnedWindowAfterTick(activeWindow: targetWindow)
                _ = executeSchedulerAction(returnAction, sidebar: sidebar, reason: reason)
            }
        }
    }

    private func report(
        _ card: CardIdentity,
        content: CardContent,
        permission: PermissionCard,
        in conversation: Conversation,
        targetWindow: AXUIElement,
        app: AXUIElement,
        sidebar: SidebarSnapshot?,
        isScheduledWindow: Bool,
        reason: String
    ) {
        if let blockReason = gate.considerationBlockReason(card, in: conversation) {
            cancelStagedCardApproval(for: targetWindow)
            switch blockReason {
            case .alreadyAttempted, .sameRowRedraw:
                status(tr(
                    "Skipped already-observed card or follow-up card with ambiguous identity",
                    "跳过已观察卡片或身份不明确的后续卡片"
                ), reason: reason)
            case .capacityReached:
                updateCapacityIssue(for: gate)
                status(tr(
                    "Unresolved session limit reached (\(AttemptGate.historyLimit)); paused new sessions to prevent duplicate clicks",
                    "未解决会话已达上限（\(AttemptGate.historyLimit)），为防重复点击已暂停处理新会话"
                ), reason: reason)
            }
            if isScheduledWindow, scheduler.isAwaitingCard(for: conversation.sessionID) {
                let returnAction = scheduler.finishTargetAttempt(.needsManualAttention)
                syncPinnedWindowAfterTick(activeWindow: targetWindow)
                _ = executeSchedulerAction(returnAction, sidebar: sidebar, reason: reason)
            }
            return
        }
        let cooldown = gate.cooldownRemaining
        if cooldown > 0 {
            scheduleScan(tr("Cooldown elapsed", "冷却结束"), delay: cooldown + 0.025)
            return
        }
        guard orderedWindows(of: app).contains(targetWindow),
              AX.text(targetWindow, kAXTitleAttribute) == conversation.title,
              let transcript = matcher.transcript(in: targetWindow),
              case .pending(let current, let reread, _, _) = matcher.scan(transcript),
              current == card, reread == content else {
            cancelStagedCardApproval(for: targetWindow)
            status(tr("Card second-read verification failed", "卡片二次校验未通过"), reason: reason)
            scheduleTransientRetry(tr("Second-read retry scan", "二次校验补扫"))
            return
        }
        let previousIsRetired = gate.previous(in: conversation).map {
            matcher.previousRowIsRetired($0, before: current, in: transcript)
        } ?? true
        guard gate.permits(current, in: conversation, previousIsRetired: previousIsRetired) else {
            cancelStagedCardApproval(for: targetWindow)
            status(tr(
                "Previous message retirement state unclear; manual confirmation required for current card",
                "上一条消息的确认状态不明，当前卡片需人工确认"
            ), reason: reason)
            if isScheduledWindow, scheduler.isAwaitingCard(for: conversation.sessionID) {
                let returnAction = scheduler.finishTargetAttempt(.needsManualAttention)
                syncPinnedWindowAfterTick(activeWindow: targetWindow)
                _ = executeSchedulerAction(returnAction, sidebar: sidebar, reason: reason)
            }
            return
        }
        guard orderedWindows(of: app).contains(targetWindow),
              AX.text(targetWindow, kAXTitleAttribute) == conversation.title else {
            cancelStagedCardApproval(for: targetWindow)
            status(tr("Card second-read verification failed", "卡片二次校验未通过"), reason: reason)
            scheduleTransientRetry(tr("Second-read retry scan", "二次校验补扫"))
            return
        }

        let actionDelay = dryRun ? 0 : delayController.delaySeconds
        guard actionDelay > 0.005 else {
            cancelStagedCardApproval(for: targetWindow)
            performVerifiedCardPress(
                current,
                permission: permission,
                in: conversation,
                targetWindow: targetWindow,
                sidebar: sidebar,
                isScheduledWindow: isScheduledWindow,
                reason: reason
            )
            return
        }

        if let existing = stagedCardApprovals[targetWindow] {
            if existing.card == current, existing.content == content, existing.conversation == conversation {
                return
            }
            cancelStagedCardApproval(for: targetWindow)
        }

        let category = permission.category?.label ?? tr("Unclassified", "未归类")
        let displayCategory = permission.category == .mcp && permission.evidence == .cardText
            ? tr("\(category) (candidate)", "\(category)（候选）")
            : category
        let hudDetail = [displayCategory, permission.operation].compactMap { $0 }.joined(separator: " · ")
        let token = "card-\(CFHash(targetWindow))"
        let sec = AutoActionDelayController.formatSeconds(actionDelay)
        log(tr(
            "[\(reason)] [Demo Delay] Detected pending card (\(displayCategory) · \(content.confirmLabel)); auto-clicking in \(sec)s",
            "[\(reason)] [演示延迟] 检测到待确认卡片（\(displayCategory) · \(content.confirmLabel)），将在 \(sec) 秒后自动点击"
        ))

        if let handle = delayController.scheduleDelayedAction(
            token: token,
            actionTitle: tr(
                "Auto-click confirmation card \"\(content.confirmLabel)\"",
                "自动点击确认卡片「\(content.confirmLabel)」"
            ),
            detail: hudDetail,
            action: { [weak self] in
                guard let self else { return }
                self.stagedCardApprovals.removeValue(forKey: targetWindow)
                guard self.enabled, !self.dryRun, !self.expireIfNeeded(), let observation = self.observation else {
                    return
                }
                if self.gate.considerationBlockReason(current, in: conversation) != nil {
                    return
                }
                let cd = self.gate.cooldownRemaining
                if cd > 0 {
                    self.scheduleScan(tr("Cooldown elapsed", "冷却结束"), delay: cd + 0.025)
                    return
                }
                guard self.orderedWindows(of: observation.application).contains(targetWindow),
                      AX.text(targetWindow, kAXTitleAttribute) == conversation.title,
                      let latestTranscript = self.matcher.transcript(in: targetWindow),
                      case .pending(let verifiedCard, let verifiedContent, let verifiedPermission, _) = self.matcher.scan(latestTranscript),
                      verifiedCard == current, verifiedContent == content else {
                    self.status(tr(
                        "Post-delay verification: pending card changed or was already handled manually",
                        "延迟到期复核：待确认卡片已变更或已被手动处理"
                    ), reason: reason)
                    return
                }
                let latestPrevRetired = self.gate.previous(in: conversation).map {
                    self.matcher.previousRowIsRetired($0, before: verifiedCard, in: latestTranscript)
                } ?? true
                guard self.gate.permits(verifiedCard, in: conversation, previousIsRetired: latestPrevRetired) else {
                    return
                }
                let freshSidebar = self.sidebarMatcher.snapshot(in: targetWindow)
                self.performVerifiedCardPress(
                    verifiedCard,
                    permission: verifiedPermission,
                    in: conversation,
                    targetWindow: targetWindow,
                    sidebar: freshSidebar,
                    isScheduledWindow: isScheduledWindow,
                    reason: tr("\(reason)·DelayElapsed", "\(reason)·延迟到期")
                )
            }
        ) {
            stagedCardApprovals[targetWindow] = StagedCardApproval(
                conversation: conversation,
                card: current,
                content: content,
                handle: handle
            )
        }
    }

    private func status(_ message: String, reason: String? = nil, alwaysLog: Bool = false) {
        guard alwaysLog || lastStatus != message else { return }
        lastStatus = message
        log(reason.map { "[\($0)] \(message)" } ?? message)
    }
}
