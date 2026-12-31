import AppKit
import ApplicationServices

final class MenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let streakChoices = [3, 5, 10, 25, 100]
    private static let redFlagPollKey = "GeminiAutoApprove.allowBackgroundRedFlagSwitch"
    private static let blueDotPollKey = "GeminiAutoApprove.allowBackgroundBlueDotPoll"
    private let defaults: UserDefaults
    private let delayController: AutoActionDelayController
    private let monitor: GeminiMonitor
    private let scriptController: ScriptExecutionController
    private var scriptWatcher: MarkedScriptWatcher?
    private var followUpClicker: FollowUpAutoClicker?
    private var echoReplySender: EchoReplyAutoSender?
    private var statusItem: NSStatusItem?
    private var issueItem: NSMenuItem?
    private var toggleItem: NSMenuItem?
    private var durationItem: NSMenuItem?
    private var remainingItem: NSMenuItem?
    private var actionDelayItem: NSMenuItem?
    private var customActionDelayItem: NSMenuItem?
    private var actionDelayHUDToggleItem: NSMenuItem?
    private var languageItem: NSMenuItem?
    private var redFlagPollToggleItem: NSMenuItem?
    private var blueDotPollToggleItem: NSMenuItem?
    private var sidebarIdleThresholdItem: NSMenuItem?
    private var followUpToggleItem: NSMenuItem?
    private var followUpLimitItem: NSMenuItem?
    private var resetFollowUpStreakItem: NSMenuItem?
    private var echoReplyToggleItem: NSMenuItem?
    private var scriptToggleItem: NSMenuItem?
    private var scriptFeedbackToggleItem: NSMenuItem?
    private var scriptQuietFeedbackToggleItem: NSMenuItem?
    private var scriptAutoIterToggleItem: NSMenuItem?
    private var scriptFullPassthroughItem: NSMenuItem?
    private var scriptIterLimitItem: NSMenuItem?
    private var resetScriptStreakMenuItem: NSMenuItem?
    private var pendingScriptItem: NSMenuItem?
    private var pendingFeedbackItem: NSMenuItem?
    private var scriptLogItem: NSMenuItem?
    private var scriptRulesItem: NSMenuItem?
    private var activityLogItem: NSMenuItem?
    private var cardSamplesItem: NSMenuItem?
    private var quitItem: NSMenuItem?
    private var countdownTimer: Timer?
    private var trustPollTimer: Timer?
    private var hotKey: GlobalHotKey?
    private var menuHotKey: GlobalHotKey?
    private var hasHotKey = false
    private var isTrackingMenu = false
    private var sidebarIdleSeconds: Int
    private var languageObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard, dryRun: Bool = false) {
        self.defaults = defaults
        let savedIdle = defaults.integer(forKey: UserIdleGate.idleThresholdPreferenceKey)
        let initialIdle = UserIdleGate.supportedIdleChoices.contains(savedIdle)
            ? savedIdle
            : Int(UserIdleGate.defaultIdleThreshold)
        self.sidebarIdleSeconds = initialIdle

        let sharedDelayController = AutoActionDelayController(defaults: defaults)
        self.delayController = sharedDelayController

        let choice = MonitoringDuration(savedValue: defaults.string(forKey: MonitoringDuration.preferenceKey))
        var idleBox: () -> TimeInterval = { TimeInterval(initialIdle) }
        let dynamicIdleGate = UserIdleGate(idleThresholdProvider: { idleBox() })
        let geminiMonitor = GeminiMonitor(
            duration: choice,
            samples: AppLog.samples,
            dryRun: dryRun,
            delayController: sharedDelayController,
            idleGate: dynamicIdleGate
        )
        if defaults.object(forKey: Self.redFlagPollKey) != nil {
            geminiMonitor.allowRedFlagPolling = defaults.bool(forKey: Self.redFlagPollKey)
        }
        if defaults.object(forKey: Self.blueDotPollKey) != nil {
            geminiMonitor.allowBlueDotPolling = defaults.bool(forKey: Self.blueDotPollKey)
        }
        self.monitor = geminiMonitor

        let controller = ScriptExecutionController(defaults: defaults, delayController: sharedDelayController)
        self.scriptController = controller
        super.init()
        idleBox = { [weak self] in
            TimeInterval(self?.sidebarIdleSeconds ?? initialIdle)
        }

        let watcher = MarkedScriptWatcher(
            dryRun: dryRun,
            canInspect: { [weak geminiMonitor] in
                (geminiMonitor?.schedulerState ?? .idle).allowsTargetInspection
            },
            onBatchDetected: { [weak controller] batch in
                controller?.enqueueBatch(batch)
            }
        )
        self.scriptWatcher = watcher

        watcher.onBusyStateChanged = { [weak geminiMonitor] in
            geminiMonitor?.notifyExternalTaskStateChanged()
        }

        let echoSender = EchoReplyAutoSender(
            defaults: defaults,
            dryRun: dryRun,
            delayController: sharedDelayController,
            canAct: { [weak geminiMonitor, weak controller, weak watcher] in
                guard let geminiMonitor,
                      geminiMonitor.enabled,
                      geminiMonitor.schedulerState.allowsTargetInspection else {
                    return false
                }
                return controller?.isBusy != true && watcher?.isBusy != true
            }
        )
        self.echoReplySender = echoSender

        let clicker = FollowUpAutoClicker(
            defaults: defaults,
            dryRun: dryRun,
            delayController: sharedDelayController,
            canAct: { [weak geminiMonitor, weak controller, weak watcher, weak echoSender] in
                guard let geminiMonitor,
                      geminiMonitor.enabled,
                      geminiMonitor.schedulerState.allowsTargetInspection else {
                    return false
                }
                return controller?.isBusy != true && watcher?.isBusy != true && echoSender?.isBusy != true
            }
        )
        clicker.onActionTriggered = { [weak geminiMonitor] in
            geminiMonitor?.notifyFollowUpActionTriggered()
        }
        self.followUpClicker = clicker

        geminiMonitor.isExternalTaskBusy = { [weak controller, weak watcher, weak echoSender] in
            controller?.isBusy == true || watcher?.isBusy == true || echoSender?.isBusy == true
        }
        geminiMonitor.isAuxiliaryConfirmationPending = { [weak clicker] in
            clicker?.hasPendingConfirmation == true
        }
        geminiMonitor.onEnteredScheduledTarget = { [weak watcher, weak echoSender, weak clicker] in
            watcher?.triggerImmediateScan()
            echoSender?.scheduleQuickCheck(after: 0.20)
            clicker?.scheduleQuickCheck(after: 0.25)
        }
        controller.onScriptSucceededWithoutFeedback = { [weak clicker] in
            clicker?.scheduleQuickCheck(after: 0.7)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let statusItem = NSStatusBar.system.statusItem(withLength: 24)
        statusItem.autosaveName = "GeminiAutoApprover"
        let menu = NSMenu()
        menu.delegate = self

        let issue = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        issue.isHidden = true
        menu.addItem(issue)

        let toggle = NSMenuItem(title: "", action: #selector(toggleMonitoring), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)

        let remaining = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        menu.addItem(remaining)

        let duration = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let choices = NSMenu()
        for choice in MonitoringDuration.allCases {
            let item = NSMenuItem(title: choice.label, action: #selector(selectDuration(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            choices.addItem(item)
        }
        duration.submenu = choices
        menu.addItem(duration)

        let actionDelay = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let delayMenu = NSMenu()
        for preset in AutoActionDelayController.presets {
            let item = NSMenuItem(
                title: preset.title,
                action: #selector(selectActionDelayPreset(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = NSNumber(value: preset.seconds)
            delayMenu.addItem(item)
        }
        delayMenu.addItem(.separator())
        let customDelayItem = NSMenuItem(
            title: "",
            action: #selector(promptCustomActionDelay),
            keyEquivalent: ""
        )
        customDelayItem.target = self
        delayMenu.addItem(customDelayItem)
        delayMenu.addItem(.separator())
        let delayHUDToggle = NSMenuItem(
            title: "",
            action: #selector(toggleActionDelayHUD),
            keyEquivalent: ""
        )
        delayHUDToggle.target = self
        delayMenu.addItem(delayHUDToggle)
        actionDelay.submenu = delayMenu
        menu.addItem(actionDelay)

        let language = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let languageMenu = NSMenu()
        for option in AppLanguagePreference.allCases {
            let item = NSMenuItem(
                title: option.menuOptionTitle(),
                action: #selector(selectLanguagePreference(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            languageMenu.addItem(item)
        }
        language.submenu = languageMenu
        menu.addItem(language)

        menu.addItem(.separator())

        let redFlagToggle = NSMenuItem(
            title: "",
            action: #selector(toggleRedFlagPolling),
            keyEquivalent: ""
        )
        redFlagToggle.target = self
        menu.addItem(redFlagToggle)

        let blueDotToggle = NSMenuItem(
            title: "",
            action: #selector(toggleBlueDotPolling),
            keyEquivalent: ""
        )
        blueDotToggle.target = self
        menu.addItem(blueDotToggle)

        let idleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let idleMenu = NSMenu()
        for sec in UserIdleGate.supportedIdleChoices {
            let item = NSMenuItem(
                title: "",
                action: #selector(selectSidebarIdleThreshold(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = sec
            idleMenu.addItem(item)
        }
        idleItem.submenu = idleMenu
        menu.addItem(idleItem)

        let followUpToggle = NSMenuItem(
            title: "",
            action: #selector(toggleFollowUpYes),
            keyEquivalent: ""
        )
        followUpToggle.target = self
        menu.addItem(followUpToggle)

        let followUpLimit = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let limitMenu = NSMenu()
        for limit in Self.streakChoices {
            let item = NSMenuItem(
                title: "",
                action: #selector(selectFollowUpLimit(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = limit
            limitMenu.addItem(item)
        }
        limitMenu.addItem(.separator())
        let resetStreak = NSMenuItem(
            title: "",
            action: #selector(resetFollowUpStreak),
            keyEquivalent: ""
        )
        resetStreak.target = self
        limitMenu.addItem(resetStreak)
        followUpLimit.submenu = limitMenu
        menu.addItem(followUpLimit)

        let echoReplyToggle = NSMenuItem(
            title: "",
            action: #selector(toggleEchoReply),
            keyEquivalent: ""
        )
        echoReplyToggle.target = self
        menu.addItem(echoReplyToggle)

        menu.addItem(.separator())

        let scriptToggle = NSMenuItem(
            title: "",
            action: #selector(toggleScriptRunner),
            keyEquivalent: ""
        )
        scriptToggle.target = self
        menu.addItem(scriptToggle)

        let scriptFeedbackToggle = NSMenuItem(
            title: "",
            action: #selector(toggleScriptFeedback),
            keyEquivalent: ""
        )
        scriptFeedbackToggle.target = self
        menu.addItem(scriptFeedbackToggle)

        let scriptQuietToggle = NSMenuItem(
            title: "",
            action: #selector(toggleQuietScriptFeedback),
            keyEquivalent: ""
        )
        scriptQuietToggle.target = self
        menu.addItem(scriptQuietToggle)

        let scriptAutoIterToggle = NSMenuItem(
            title: "",
            action: #selector(toggleScriptAutoIter),
            keyEquivalent: ""
        )
        scriptAutoIterToggle.target = self
        menu.addItem(scriptAutoIterToggle)

        let scriptFullPassthrough = NSMenuItem(
            title: "",
            action: #selector(toggleFullPassthroughMode),
            keyEquivalent: ""
        )
        scriptFullPassthrough.target = self
        menu.addItem(scriptFullPassthrough)

        let scriptIterLimit = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let scriptIterMenu = NSMenu()
        for choice in LocalScriptRules.iterationLimitChoices {
            let item = NSMenuItem(
                title: "",
                action: #selector(selectScriptIterLimit(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = choice <= 0 ? -1 : choice
            scriptIterMenu.addItem(item)
        }
        scriptIterMenu.addItem(.separator())
        let resetScriptStreakItem = NSMenuItem(
            title: "",
            action: #selector(resetScriptAutoStreak),
            keyEquivalent: ""
        )
        resetScriptStreakItem.target = self
        scriptIterMenu.addItem(resetScriptStreakItem)
        scriptIterLimit.submenu = scriptIterMenu
        menu.addItem(scriptIterLimit)

        let pendingScript = NSMenuItem(
            title: "",
            action: #selector(showPendingScriptPanel),
            keyEquivalent: ""
        )
        pendingScript.target = self
        pendingScript.isHidden = true
        menu.addItem(pendingScript)

        let pendingFeedback = NSMenuItem(
            title: "",
            action: #selector(showPendingFeedbackPanel),
            keyEquivalent: ""
        )
        pendingFeedback.target = self
        pendingFeedback.isHidden = true
        menu.addItem(pendingFeedback)

        let scriptLog = NSMenuItem(
            title: "",
            action: #selector(openLastScriptLog),
            keyEquivalent: ""
        )
        scriptLog.target = self
        menu.addItem(scriptLog)

        let scriptRules = NSMenuItem(
            title: "",
            action: #selector(openScriptRules),
            keyEquivalent: ""
        )
        scriptRules.target = self
        menu.addItem(scriptRules)

        menu.addItem(.separator())

        let logs = NSMenuItem(title: "", action: #selector(openLog), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)

        let samples = NSMenuItem(title: "", action: #selector(openCardSamples), keyEquivalent: "")
        samples.target = self
        menu.addItem(samples)

        let quit = NSMenuItem(title: "", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        self.statusItem = statusItem
        self.issueItem = issue
        self.toggleItem = toggle
        self.durationItem = duration
        self.remainingItem = remaining
        self.actionDelayItem = actionDelay
        self.customActionDelayItem = customDelayItem
        self.actionDelayHUDToggleItem = delayHUDToggle
        self.languageItem = language
        self.redFlagPollToggleItem = redFlagToggle
        self.blueDotPollToggleItem = blueDotToggle
        self.sidebarIdleThresholdItem = idleItem
        self.followUpToggleItem = followUpToggle
        self.followUpLimitItem = followUpLimit
        self.resetFollowUpStreakItem = resetStreak
        self.echoReplyToggleItem = echoReplyToggle
        self.scriptToggleItem = scriptToggle
        self.scriptFeedbackToggleItem = scriptFeedbackToggle
        self.scriptQuietFeedbackToggleItem = scriptQuietToggle
        self.scriptAutoIterToggleItem = scriptAutoIterToggle
        self.scriptFullPassthroughItem = scriptFullPassthrough
        self.scriptIterLimitItem = scriptIterLimit
        self.resetScriptStreakMenuItem = resetScriptStreakItem
        self.pendingScriptItem = pendingScript
        self.pendingFeedbackItem = pendingFeedback
        self.scriptLogItem = scriptLog
        self.scriptRulesItem = scriptRules
        self.activityLogItem = logs
        self.cardSamplesItem = samples
        self.quitItem = quit

        languageObserver = NotificationCenter.default.addObserver(
            forName: L10n.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.render()
        }
        delayController.onChanged = { [weak self] in
            self?.render()
        }
        monitor.onStateChange = { [weak self] in
            self?.syncAuxiliaryWatchers()
            self?.render()
        }
        scriptController.onStateChange = { [weak self] in
            self?.syncAuxiliaryWatchers()
            self?.monitor.notifyExternalTaskStateChanged()
            self?.render()
        }
        echoReplySender?.onStateChange = { [weak self] in
            self?.monitor.notifyExternalTaskStateChanged()
            self?.render()
        }
        followUpClicker?.onStateChange = { [weak self] in
            self?.render()
        }

        let hotKey = GlobalHotKey(.toggle) { [weak self] in self?.toggleMonitoring() }
        let result = hotKey.register()
        self.hotKey = hotKey
        hasHotKey = result == noErr
        let menuHotKey = GlobalHotKey(.menu) { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.showMenu() }
        }
        let menuShortcutResult = menuHotKey.register()
        self.menuHotKey = menuHotKey

        if !AXIsProcessTrusted() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        syncAuxiliaryWatchers()
        startTrustPollIfNeeded()
        render()
        statusItem.isVisible = true

        log(tr(
            "Launched AutoGemini v\(L10n.versionString) (auto-prompt Accessibility permission + visual-line lossless script extraction + multi-window starvation-free scan + Full Passthrough + EN/ZH UI)",
            "已启动全自动闭环版 AutoGemini v\(L10n.versionString)（启动自动注册辅助功能授权 + 同行坐标无损脚本提取 + 多窗口无饥饿扫描 + 全放通模式 + 中英双语切换）"
        ))
        let toggleShortcut = GlobalHotKey.Shortcut.toggle.display
        log(hasHotKey
            ? tr("Registered global shortcut \(toggleShortcut)", "全局快捷键 \(toggleShortcut) 已注册")
            : tr("Failed to register toggle shortcut \(toggleShortcut) (\(result))", "监听快捷键 \(toggleShortcut) 注册失败（\(result)）")
        )
        let menuShortcut = GlobalHotKey.Shortcut.menu.display
        log(menuShortcutResult == noErr
            ? tr("Global shortcut \(menuShortcut) opens control menu", "全局快捷键 \(menuShortcut) 可打开菜单")
            : tr("Failed to register menu shortcut \(menuShortcut) (\(menuShortcutResult))", "菜单快捷键 \(menuShortcut) 注册失败（\(menuShortcutResult)）")
        )
    }

    private func syncAuxiliaryWatchers() {
        let trusted = AXIsProcessTrusted()
        if scriptController.isEnabled, trusted {
            scriptWatcher?.start()
        } else {
            scriptWatcher?.stop()
        }

        if monitor.enabled, followUpClicker?.isSubEnabled == true, trusted {
            followUpClicker?.start()
        } else {
            followUpClicker?.stop()
        }

        if monitor.enabled, echoReplySender?.isSubEnabled == true, trusted {
            echoReplySender?.start()
        } else {
            echoReplySender?.stop()
        }
    }

    private func startTrustPollIfNeeded() {
        trustPollTimer?.invalidate()
        guard !AXIsProcessTrusted() else {
            trustPollTimer = nil
            return
        }
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] t in
            guard let self else {
                t.invalidate()
                return
            }
            if AXIsProcessTrusted() {
                t.invalidate()
                self.trustPollTimer = nil
                self.syncAuxiliaryWatchers()
                self.render()
            }
        }
        trustPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func toggleMonitoring() {
        monitor.toggle()
        syncAuxiliaryWatchers()
        render()
    }

    @objc private func selectLanguagePreference(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        let selected = AppLanguagePreference(savedValue: raw)
        L10n.setPreference(selected, defaults: defaults)
        log(tr(
            "Switched UI language to \(L10n.current.displayName) (preference: \(selected.rawValue))",
            "界面语言已切换为 \(L10n.current.displayName)（偏好：\(selected.rawValue)）"
        ))
        render()
    }

    @objc private func toggleRedFlagPolling() {
        monitor.allowRedFlagPolling.toggle()
        defaults.set(monitor.allowRedFlagPolling, forKey: Self.redFlagPollKey)
        log(monitor.allowRedFlagPolling
            ? tr("Enabled polling sidebar \"Red Flag\" sessions (Needs Attention)", "已开启轮询左侧栏「小红旗」待审批会话")
            : tr("Disabled polling sidebar \"Red Flag\" sessions (Needs Attention)", "已关闭轮询左侧栏「小红旗」待审批会话")
        )
        if monitor.allowRedFlagPolling {
            monitor.triggerImmediatePollIfIdle()
        }
        render()
    }

    @objc private func toggleBlueDotPolling() {
        monitor.allowBlueDotPolling.toggle()
        defaults.set(monitor.allowBlueDotPolling, forKey: Self.blueDotPollKey)
        log(monitor.allowBlueDotPolling
            ? tr("Enabled polling sidebar \"Blue Dot\" sessions (Unread / Ready)", "已开启轮询左侧栏「小蓝点」新回复会话")
            : tr("Disabled polling sidebar \"Blue Dot\" sessions (Unread / Ready)", "已关闭轮询左侧栏「小蓝点」新回复会话")
        )
        if monitor.allowBlueDotPolling {
            monitor.triggerImmediatePollIfIdle()
        }
        render()
    }

    @objc private func selectSidebarIdleThreshold(_ sender: NSMenuItem) {
        let sec = max(5, sender.tag)
        sidebarIdleSeconds = sec
        defaults.set(sec, forKey: UserIdleGate.idleThresholdPreferenceKey)
        log(tr(
            "Set sidebar poll frontmost idle threshold to \(sec)s (0s immediate when Gemini is in background)",
            "侧栏轮询前台静止等待阈值已设为 \(sec) 秒（Gemini 在后台时仍为 0 秒立即轮询）"
        ))
        monitor.triggerImmediatePollIfIdle()
        render()
    }

    @objc private func toggleFollowUpYes() {
        followUpClicker?.toggleSubEnabled()
        syncAuxiliaryWatchers()
        render()
    }

    @objc private func selectFollowUpLimit(_ sender: NSMenuItem) {
        followUpClicker?.setMaxStreak(sender.tag)
        render()
    }

    @objc private func resetFollowUpStreak() {
        followUpClicker?.resetStreak()
        render()
    }

    @objc private func toggleEchoReply() {
        echoReplySender?.toggleSubEnabled()
        syncAuxiliaryWatchers()
        render()
    }

    @objc private func toggleScriptRunner() {
        if !scriptController.isEnabled, !AXIsProcessTrusted() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        scriptController.toggleEnabled()
        syncAuxiliaryWatchers()
        startTrustPollIfNeeded()
        render()
    }

    @objc private func toggleScriptFeedback() {
        scriptController.toggleSendFeedbackByDefault()
        render()
    }

    @objc private func toggleQuietScriptFeedback() {
        let currentlyQuiet = !defaults.bool(forKey: "AllowScriptForegroundFallback")
        defaults.set(currentlyQuiet, forKey: "AllowScriptForegroundFallback")
        log(currentlyQuiet
            ? tr("Allowed foreground fallback when sending script output", "已允许脚本回送置前回退")
            : tr("Enabled silent fail-closed script feedback (no focus steal)", "已开启脚本静默防串会话回送（不主动置前）")
        )
        render()
    }

    @objc private func showPendingFeedbackPanel() {
        scriptController.showFeedbackRecoveryPanel()
    }

    @objc private func toggleScriptAutoIter() {
        scriptController.toggleAutoApproveNonHighRisk()
        render()
    }

    @objc private func toggleFullPassthroughMode() {
        if !AXIsProcessTrusted() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        scriptController.toggleAllowAllIncludingHighRisk()
        syncAuxiliaryWatchers()
        startTrustPollIfNeeded()
        render()
    }

    @objc private func selectScriptIterLimit(_ sender: NSMenuItem) {
        let value = sender.tag < 0 ? 0 : sender.tag
        scriptController.setMaxAutoIterations(value)
        render()
    }

    @objc private func resetScriptAutoStreak() {
        scriptController.resetAutoStreak()
        render()
    }

    @objc private func showPendingScriptPanel() {
        scriptController.showActivePanelIfPresent()
    }

    @objc private func openLastScriptLog() {
        scriptController.openLastRunLog()
    }

    @objc private func openScriptRules() {
        scriptController.openRulesFile()
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let choice = MonitoringDuration(rawValue: value) else {
            return
        }
        defaults.set(choice.rawValue, forKey: MonitoringDuration.preferenceKey)
        monitor.selectDuration(choice)
    }

    @objc private func selectActionDelayPreset(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NSNumber else { return }
        delayController.setDelaySeconds(number.doubleValue)
    }

    @objc private func promptCustomActionDelay() {
        delayController.promptForCustomDelay()
    }

    @objc private func toggleActionDelayHUD() {
        delayController.toggleShowCountdownHUD()
    }

    private func render() {
        let issue = monitor.issue
        issueItem?.isHidden = issue == nil
        issueItem?.title = issue.map { tr("Issue: \($0.summary)", "异常：\($0.summary)") } ?? ""

        let state: String
        if let issue {
            state = tr("Issue (\(issue.summary))", "异常（\(issue.summary)）")
        } else {
            state = monitor.enabled
                ? tr("Auto-Approval Active", "自动审批运行中")
                : tr("Auto-Approval Paused", "自动审批已暂停")
        }

        let title = monitor.enabled
            ? tr("Pause Auto-Approval", "暂停自动审批")
            : tr("Start Auto-Approval", "开启自动审批")
        let mode = monitor.dryRun ? tr(" · Dry-Run", " · 只读观察") : ""
        toggleItem?.title = (hasHotKey ? "\(title)  \(GlobalHotKey.Shortcut.toggle.display)" : title) + mode

        durationItem?.title = tr("Session Duration · \(monitor.duration.label)", "运行时长 · \(monitor.duration.label)")
        for item in durationItem?.submenu?.items ?? [] {
            if let raw = item.representedObject as? String,
               let choice = MonitoringDuration(rawValue: raw) {
                item.title = choice.label
                item.state = choice == monitor.duration ? .on : .off
            }
        }

        actionDelayItem?.title = delayController.menuSummaryTitle
        for item in actionDelayItem?.submenu?.items ?? [] {
            if let number = item.representedObject as? NSNumber {
                let sec = number.doubleValue
                if let preset = AutoActionDelayController.presets.first(where: { abs($0.seconds - sec) < 0.02 }) {
                    item.title = preset.title
                }
                item.state = delayController.matchesPreset(sec) ? .on : .off
            }
        }
        if delayController.isCustomValueSelected() {
            let formatted = AutoActionDelayController.formatSeconds(delayController.delaySeconds)
            customActionDelayItem?.title = tr(
                "Custom Delay Seconds (Current: \(formatted)s)…",
                "自定义延迟秒数（当前：\(formatted) 秒）…"
            )
            customActionDelayItem?.state = .on
        } else {
            customActionDelayItem?.title = tr("Custom Delay Seconds…", "自定义延迟秒数…")
            customActionDelayItem?.state = .off
        }
        actionDelayHUDToggleItem?.title = tr(
            "Show Top Countdown HUD During Delay (Recommended)",
            "延迟期间显示顶部倒计时悬浮提示（录屏推荐）"
        )
        actionDelayHUDToggleItem?.state = delayController.showCountdownHUD ? .on : .off

        languageItem?.title = L10n.menuSummaryTitle()
        let activePref = L10n.preference
        for item in languageItem?.submenu?.items ?? [] {
            if let raw = item.representedObject as? String {
                let opt = AppLanguagePreference(savedValue: raw)
                item.title = opt.menuOptionTitle()
                item.state = opt == activePref ? .on : .off
            }
        }

        redFlagPollToggleItem?.title = tr(
            "Poll Sidebar \"Red Flag\" Sessions (Needs Attention)",
            "轮询左侧栏「小红旗」待审批会话"
        )
        redFlagPollToggleItem?.state = monitor.allowRedFlagPolling ? .on : .off

        blueDotPollToggleItem?.title = tr(
            "Poll Sidebar \"Blue Dot\" Sessions (Unread / Ready)",
            "轮询左侧栏「小蓝点」新回复会话"
        )
        blueDotPollToggleItem?.state = monitor.allowBlueDotPolling ? .on : .off

        let anyPollOn = monitor.allowRedFlagPolling || monitor.allowBlueDotPolling
        sidebarIdleThresholdItem?.title = tr(
            "Sidebar Poll Wait · \(sidebarIdleSeconds)s Frontmost Idle (0s Background)",
            "侧栏轮询等待 · 前台静止 \(sidebarIdleSeconds) 秒（后台立即）"
        )
        sidebarIdleThresholdItem?.isEnabled = anyPollOn
        for item in sidebarIdleThresholdItem?.submenu?.items ?? [] where item.tag > 0 {
            item.title = tr(
                "Poll after \(item.tag)s idle in foreground (0s immediate in background)",
                "前台静止 \(item.tag) 秒后轮询（后台 0 秒立即）"
            )
            item.state = item.tag == sidebarIdleSeconds ? .on : .off
        }

        let followOn = followUpClicker?.isSubEnabled == true
        followUpToggleItem?.title = tr(
            "Auto-Click Trailing \"↳ Yes / No\" Confirmations",
            "自动点击末尾「↳ 是 / Yes-No」确认"
        )
        followUpToggleItem?.state = followOn ? .on : .off
        let streak = followUpClicker?.currentStreak ?? 0
        let maxStreak = followUpClicker?.maxStreak ?? FollowUpAutoClicker.defaultMaxStreak
        followUpLimitItem?.title = tr(
            "\"Yes\" Click Streak Limit · \(streak)/\(maxStreak)",
            "「是 / Yes」连点上限 · \(streak)/\(maxStreak) 次"
        )
        followUpLimitItem?.isEnabled = followOn
        for item in followUpLimitItem?.submenu?.items ?? [] where item.tag > 0 {
            item.title = tr(
                "Up to \(item.tag) consecutive clicks (anti-loop)",
                "连续最多 \(item.tag) 次（防死循环）"
            )
            item.state = item.tag == maxStreak ? .on : .off
        }
        resetFollowUpStreakItem?.title = tr("Reset Current Click Streak", "清零当前连续计数")

        echoReplyToggleItem?.title = tr(
            "Auto-Echo Requested URLs / Commands / Passphrases",
            "自动按要求复制发回网址/口令（如 URL 放行请求）"
        )
        echoReplyToggleItem?.state = (echoReplySender?.isSubEnabled == true) ? .on : .off

        let scriptOn = scriptController.isEnabled
        let fullPassthrough = scriptController.allowAllIncludingHighRisk
        scriptToggleItem?.title = tr(
            "Handle # gemini-ax:run Local Scripts",
            "接管 # gemini-ax:run 本机脚本"
        )
        scriptToggleItem?.state = scriptOn ? .on : .off

        scriptFeedbackToggleItem?.title = tr(
            "Auto-Send Script Output Back to Gemini (Closed-Loop)",
            "脚本执行后自动回送输出（闭环迭代）"
        )
        scriptFeedbackToggleItem?.state = scriptController.sendFeedbackByDefault ? .on : .off
        scriptFeedbackToggleItem?.isEnabled = scriptOn

        let quietOn = !defaults.bool(forKey: "AllowScriptForegroundFallback")
        scriptQuietFeedbackToggleItem?.title = tr(
            "Silent Fail-Closed Script Feedback (No Focus Steal)",
            "脚本静默防串会话回送（不主动置前）"
        )
        scriptQuietFeedbackToggleItem?.state = quietOn ? .on : .off
        scriptQuietFeedbackToggleItem?.isEnabled = scriptOn && scriptController.sendFeedbackByDefault

        scriptAutoIterToggleItem?.title = tr(
            "Auto-Run Non-High-Risk Scripts Without Prompt",
            "免弹窗自动执行非高危脚本"
        )
        scriptAutoIterToggleItem?.state = (scriptController.autoApproveNonHighRisk || fullPassthrough) ? .on : .off
        scriptAutoIterToggleItem?.isEnabled = scriptOn

        scriptFullPassthroughItem?.title = tr(
            "⚡ Full Passthrough Mode (Auto-Run High-Risk Commands Too)",
            "⚡ 全放通模式（高危命令也免弹窗直接放通）"
        )
        scriptFullPassthroughItem?.state = fullPassthrough ? .on : .off

        let rawLimit = scriptController.rawMaxAutoIterations
        scriptIterLimitItem?.title = tr(
            "Script Auto-Loop Limit · \(scriptController.currentAutoStreak)/\(scriptController.maxIterationsDisplay) rounds",
            "脚本连续自动闭环上限 · \(scriptController.currentAutoStreak)/\(scriptController.maxIterationsDisplay) 轮"
        )
        scriptIterLimitItem?.isEnabled = scriptOn && (scriptController.autoApproveNonHighRisk || fullPassthrough)
        for item in scriptIterLimitItem?.submenu?.items ?? [] where item.tag != 0 {
            if item.tag < 0 {
                item.title = tr("Unlimited Rounds (Fully Autonomous)", "不限连续轮数（全自动到底）")
            } else {
                item.title = tr("Up to \(item.tag) consecutive rounds", "单次连续最多 \(item.tag) 轮")
            }
            let matches = (item.tag < 0 && rawLimit <= 0) || (item.tag > 0 && item.tag == rawLimit)
            item.state = matches ? .on : .off
        }
        resetScriptStreakMenuItem?.title = tr("Reset Current Script Streak", "清零当前脚本连续轮数")

        let pendingScripts = scriptController.pendingCount
        pendingScriptItem?.isHidden = pendingScripts == 0
        if pendingScripts > 0 {
            pendingScriptItem?.title = tr(
                "Review Pending Local Scripts (\(pendingScripts))…",
                "审核待执行的本机脚本（\(pendingScripts)）…"
            )
        }
        let hasRecovery = scriptController.hasPendingFeedbackRecovery
        pendingFeedbackItem?.isHidden = !hasRecovery
        if hasRecovery {
            pendingFeedbackItem?.title = tr(
                "Resend / Copy Blocked Script Output…",
                "补发或复制被拦截的脚本回执…"
            )
        }
        scriptLogItem?.title = tr("Open Last Local Script Log", "打开上次本机脚本日志")
        scriptLogItem?.isEnabled = scriptController.hasLastRunLog
        scriptRulesItem?.title = tr("Edit Local Script Allowlist…", "编辑本机脚本白名单…")

        activityLogItem?.title = tr("Open Approval Activity Log", "打开审批活动日志")
        cardSamplesItem?.title = tr("Open Card Samples", "打开卡片样本")
        quitItem?.title = tr("Quit AutoGemini", "退出 AutoGemini")

        updateCountdown()
        let scriptBadge: String
        if scriptOn && fullPassthrough {
            scriptBadge = tr(" · ⚡Full Passthrough On", " · ⚡全放通已开启")
        } else if scriptOn {
            scriptBadge = tr(" · Script Loop On", " · 脚本闭环已开启")
        } else {
            scriptBadge = ""
        }
        let delayBadge = delayController.statusBadge.map { " · \($0)" } ?? ""
        let description = "AutoGemini · \(state)\(mode)\(scriptBadge)\(delayBadge)"
        if let button = statusItem?.button {
            let image = MenuBarIcon.image(
                isActive: monitor.enabled,
                hasIssue: issue != nil || pendingScripts > 0
            )
            image.accessibilityDescription = description
            button.image = image
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel(description)
            button.toolTip = description
        }
    }

    private func updateCountdown() {
        let remaining = monitor.remainingSeconds
        remainingItem?.isHidden = remaining == nil
        if let remaining {
            let text = String(format: "%02lld:%02lld:%02lld", remaining / 3600, (remaining / 60) % 60, remaining % 60)
            remainingItem?.title = tr("Remaining \(text)", "剩余 \(text)")
        }
        guard isTrackingMenu, remaining != nil else {
            countdownTimer?.invalidate()
            countdownTimer = nil
            return
        }
        guard countdownTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, !self.monitor.expireIfNeeded() else { return }
            self.updateCountdown()
        }
        countdownTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func showMenu() {
        guard !isTrackingMenu, let menu = statusItem?.menu else { return }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isTrackingMenu = true
        monitor.checkAccessibilityHealth()
        monitor.expireIfNeeded()
        scriptController.reloadRules()
        syncAuxiliaryWatchers()
        updateCountdown()
        render()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.scriptWatcher?.triggerImmediateScan()
            self?.echoReplySender?.scheduleQuickCheck(after: 0.15)
        }
        log(tr("Opened control menu", "已打开控制菜单"))
    }

    func menuDidClose(_ menu: NSMenu) {
        isTrackingMenu = false
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    @objc private func openLog() {
        AppLog.local.flush()
        if NSWorkspace.shared.open(AppLog.local.fileURL) { return }
        let alert = NSAlert()
        alert.messageText = tr("Unable to Open Local Log", "无法打开本地日志")
        alert.informativeText = AppLog.local.fileURL.path
        alert.runModal()
    }

    @objc private func openCardSamples() {
        AppLog.samples.flush()
        let directory = AppLog.samples.directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
        if NSWorkspace.shared.open(directory) { return }
        let alert = NSAlert()
        alert.messageText = tr("Unable to Open Card Samples", "无法打开卡片样本")
        alert.informativeText = directory.path
        alert.runModal()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        countdownTimer?.invalidate()
        trustPollTimer?.invalidate()
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
            self.languageObserver = nil
        }
        delayController.onChanged = nil
        delayController.cancelAllCountdowns()
        monitor.onStateChange = nil
        scriptController.onStateChange = nil
        scriptController.cancelActiveExecution()
        echoReplySender?.onStateChange = nil
        followUpClicker?.onStateChange = nil
        echoReplySender?.stop()
        followUpClicker?.stop()
        scriptWatcher?.stop()
        monitor.stop()
        hotKey?.unregister()
        menuHotKey?.unregister()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        AppLog.samples.flush()
        log(tr("Quit AutoGemini", "已退出"))
        AppLog.local.flush()
    }
}

private struct ParsedCLIArguments {
    var dryRun = false
    var runCheck = false
    var showHelp = false
    var languageOverride: AppLanguagePreference?
}

private func parseCLIArguments(_ rawArgs: [String]) -> ParsedCLIArguments? {
    var parsed = ParsedCLIArguments()
    var index = 0
    while index < rawArgs.count {
        let arg = rawArgs[index]
        switch arg {
        case "--dry-run":
            parsed.dryRun = true
        case "--check":
            parsed.runCheck = true
        case "--help", "-h":
            parsed.showHelp = true
        case "--lang":
            index += 1
            guard index < rawArgs.count,
                  let lang = L10n.parseExplicitLanguageToken(rawArgs[index]) else {
                return nil
            }
            parsed.languageOverride = lang
        default:
            if arg.hasPrefix("--lang=") {
                let token = String(arg.dropFirst("--lang=".count))
                guard let lang = L10n.parseExplicitLanguageToken(token) else {
                    return nil
                }
                parsed.languageOverride = lang
            } else {
                return nil
            }
        }
        index += 1
    }
    if parsed.runCheck && parsed.dryRun {
        return nil
    }
    return parsed
}

let rawArguments = Array(CommandLine.arguments.dropFirst())
guard let cli = parseCLIArguments(rawArguments) else {
    FileHandle.standardError.write(Data(tr(
        "Usage: swift run GeminiAutoApprover [--dry-run | --check] [--lang en|zh|system]\n",
        "用法：swift run GeminiAutoApprover [--dry-run | --check] [--lang en|zh|system]\n"
    ).utf8))
    exit(EXIT_FAILURE)
}

L10n.configure(cliOverride: cli.languageOverride)

if cli.showHelp {
    print("swift run GeminiAutoApprover [--dry-run | --check] [--lang en|zh|system]")
    print(tr(
        "AutoGemini v\(L10n.versionString) — Native macOS menu bar automation assistant for Google Gemini Desktop (English / Chinese UI, auto-approval, sidebar polling, URL/command echo-back, and # gemini-ax:run closed-loop debugging).",
        "全自动闭环菜单栏工具 AutoGemini v\(L10n.versionString)（支持 English / 中文界面切换、自动审批、侧栏红旗/蓝点轮询、网址/命令回发与 # gemini-ax:run 本机脚本闭环调试）。"
    ))
    exit(EXIT_SUCCESS)
}

if cli.runCheck {
    exit(runBuiltInSelfChecks())
}

let instanceLock: SingleInstanceLock?
do {
    instanceLock = try SingleInstanceLock.acquire(in: AppLog.directory)
} catch {
    FileHandle.standardError.write(Data(tr(
        "Failed to initialize AutoGemini single-instance lock: \(error.localizedDescription)\n",
        "AutoGemini 单实例锁初始化失败：\(error.localizedDescription)\n"
    ).utf8))
    exit(EXIT_FAILURE)
}
guard let instanceLock else {
    let message = tr(
        "Another AutoGemini instance is already running; exiting.",
        "已有 AutoGemini 实例正在运行，本次启动已退出。"
    )
    log(message)
    AppLog.local.flush()
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = MenuBarApp(dryRun: cli.dryRun)
application.delegate = delegate
withExtendedLifetime((delegate, instanceLock)) { application.run() }
