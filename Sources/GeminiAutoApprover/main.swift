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
    private var redFlagPollToggleItem: NSMenuItem?
    private var blueDotPollToggleItem: NSMenuItem?
    private var sidebarIdleThresholdItem: NSMenuItem?
    private var followUpToggleItem: NSMenuItem?
    private var followUpLimitItem: NSMenuItem?
    private var echoReplyToggleItem: NSMenuItem?
    private var scriptToggleItem: NSMenuItem?
    private var scriptFeedbackToggleItem: NSMenuItem?
    private var scriptAutoIterToggleItem: NSMenuItem?
    private var scriptFullPassthroughItem: NSMenuItem?
    private var scriptIterLimitItem: NSMenuItem?
    private var pendingScriptItem: NSMenuItem?
    private var scriptLogItem: NSMenuItem?
    private var countdownTimer: Timer?
    private var trustPollTimer: Timer?
    private var hotKey: GlobalHotKey?
    private var menuHotKey: GlobalHotKey?
    private var hasHotKey = false
    private var isTrackingMenu = false
    private var sidebarIdleSeconds: Int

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
            title: "自定义延迟秒数…",
            action: #selector(promptCustomActionDelay),
            keyEquivalent: ""
        )
        customDelayItem.target = self
        delayMenu.addItem(customDelayItem)
        delayMenu.addItem(.separator())
        let delayHUDToggle = NSMenuItem(
            title: "延迟期间显示顶部倒计时悬浮提示（录屏推荐）",
            action: #selector(toggleActionDelayHUD),
            keyEquivalent: ""
        )
        delayHUDToggle.target = self
        delayMenu.addItem(delayHUDToggle)
        actionDelay.submenu = delayMenu
        menu.addItem(actionDelay)

        menu.addItem(.separator())

        let redFlagToggle = NSMenuItem(
            title: "轮询左侧栏「小红旗」待审批会话",
            action: #selector(toggleRedFlagPolling),
            keyEquivalent: ""
        )
        redFlagToggle.target = self
        menu.addItem(redFlagToggle)

        let blueDotToggle = NSMenuItem(
            title: "轮询左侧栏「小蓝点」新回复会话",
            action: #selector(toggleBlueDotPolling),
            keyEquivalent: ""
        )
        blueDotToggle.target = self
        menu.addItem(blueDotToggle)

        let idleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let idleMenu = NSMenu()
        for sec in UserIdleGate.supportedIdleChoices {
            let item = NSMenuItem(
                title: "前台静止 \(sec) 秒后轮询（后台 0 秒立即）",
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
            title: "自动点击末尾「↳ 是 / Yes-No」确认",
            action: #selector(toggleFollowUpYes),
            keyEquivalent: ""
        )
        followUpToggle.target = self
        menu.addItem(followUpToggle)

        let followUpLimit = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let limitMenu = NSMenu()
        for limit in Self.streakChoices {
            let item = NSMenuItem(
                title: "连续最多 \(limit) 次（防死循环）",
                action: #selector(selectFollowUpLimit(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = limit
            limitMenu.addItem(item)
        }
        limitMenu.addItem(.separator())
        let resetStreak = NSMenuItem(
            title: "清零当前连续计数",
            action: #selector(resetFollowUpStreak),
            keyEquivalent: ""
        )
        resetStreak.target = self
        limitMenu.addItem(resetStreak)
        followUpLimit.submenu = limitMenu
        menu.addItem(followUpLimit)

        let echoReplyToggle = NSMenuItem(
            title: "自动按要求复制发回网址/口令（如 URL 放行请求）",
            action: #selector(toggleEchoReply),
            keyEquivalent: ""
        )
        echoReplyToggle.target = self
        menu.addItem(echoReplyToggle)

        menu.addItem(.separator())

        let scriptToggle = NSMenuItem(
            title: "接管 # gemini-ax:run 本机脚本",
            action: #selector(toggleScriptRunner),
            keyEquivalent: ""
        )
        scriptToggle.target = self
        menu.addItem(scriptToggle)

        let scriptFeedbackToggle = NSMenuItem(
            title: "脚本执行后自动回送输出（闭环迭代）",
            action: #selector(toggleScriptFeedback),
            keyEquivalent: ""
        )
        scriptFeedbackToggle.target = self
        menu.addItem(scriptFeedbackToggle)

        let scriptAutoIterToggle = NSMenuItem(
            title: "免弹窗自动执行非高危脚本",
            action: #selector(toggleScriptAutoIter),
            keyEquivalent: ""
        )
        scriptAutoIterToggle.target = self
        menu.addItem(scriptAutoIterToggle)

        let scriptFullPassthrough = NSMenuItem(
            title: "⚡ 全放通模式（高危命令也免弹窗直接放通）",
            action: #selector(toggleFullPassthroughMode),
            keyEquivalent: ""
        )
        scriptFullPassthrough.target = self
        menu.addItem(scriptFullPassthrough)

        let scriptIterLimit = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let scriptIterMenu = NSMenu()
        for choice in LocalScriptRules.iterationLimitChoices {
            let label = choice <= 0 ? "不限连续轮数（全自动到底）" : "单次连续最多 \(choice) 轮"
            let item = NSMenuItem(
                title: label,
                action: #selector(selectScriptIterLimit(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = choice <= 0 ? -1 : choice
            scriptIterMenu.addItem(item)
        }
        scriptIterMenu.addItem(.separator())
        let resetScriptStreakItem = NSMenuItem(
            title: "清零当前脚本连续轮数",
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

        let scriptLog = NSMenuItem(
            title: "打开上次本机脚本日志",
            action: #selector(openLastScriptLog),
            keyEquivalent: ""
        )
        scriptLog.target = self
        menu.addItem(scriptLog)

        let scriptRules = NSMenuItem(
            title: "编辑本机脚本白名单…",
            action: #selector(openScriptRules),
            keyEquivalent: ""
        )
        scriptRules.target = self
        menu.addItem(scriptRules)

        menu.addItem(.separator())

        let logs = NSMenuItem(title: "打开审批活动日志", action: #selector(openLog), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)

        let samples = NSMenuItem(title: "打开卡片样本", action: #selector(openCardSamples), keyEquivalent: "")
        samples.target = self
        menu.addItem(samples)

        let quit = NSMenuItem(title: "退出 AutoGemini", action: #selector(quit), keyEquivalent: "q")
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
        self.redFlagPollToggleItem = redFlagToggle
        self.blueDotPollToggleItem = blueDotToggle
        self.sidebarIdleThresholdItem = idleItem
        self.followUpToggleItem = followUpToggle
        self.followUpLimitItem = followUpLimit
        self.echoReplyToggleItem = echoReplyToggle
        self.scriptToggleItem = scriptToggle
        self.scriptFeedbackToggleItem = scriptFeedbackToggle
        self.scriptAutoIterToggleItem = scriptAutoIterToggle
        self.scriptFullPassthroughItem = scriptFullPassthrough
        self.scriptIterLimitItem = scriptIterLimit
        self.pendingScriptItem = pendingScript
        self.scriptLogItem = scriptLog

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

        log("已启动全自动闭环版 AutoGemini v0.4.13（启动自动注册辅助功能授权 + 同行坐标无损脚本提取 + 多窗口无饥饿扫描 + 全放通模式）")
        let toggleShortcut = GlobalHotKey.Shortcut.toggle.display
        log(hasHotKey ? "全局快捷键 \(toggleShortcut) 已注册" : "监听快捷键 \(toggleShortcut) 注册失败（\(result)）")
        let menuShortcut = GlobalHotKey.Shortcut.menu.display
        log(menuShortcutResult == noErr
            ? "全局快捷键 \(menuShortcut) 可打开菜单"
            : "菜单快捷键 \(menuShortcut) 注册失败（\(menuShortcutResult)）")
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

    @objc private func toggleRedFlagPolling() {
        monitor.allowRedFlagPolling.toggle()
        defaults.set(monitor.allowRedFlagPolling, forKey: Self.redFlagPollKey)
        log(monitor.allowRedFlagPolling ? "已开启轮询左侧栏「小红旗」待审批会话" : "已关闭轮询左侧栏「小红旗」待审批会话")
        if monitor.allowRedFlagPolling {
            monitor.triggerImmediatePollIfIdle()
        }
        render()
    }

    @objc private func toggleBlueDotPolling() {
        monitor.allowBlueDotPolling.toggle()
        defaults.set(monitor.allowBlueDotPolling, forKey: Self.blueDotPollKey)
        log(monitor.allowBlueDotPolling ? "已开启轮询左侧栏「小蓝点」新回复会话" : "已关闭轮询左侧栏「小蓝点」新回复会话")
        if monitor.allowBlueDotPolling {
            monitor.triggerImmediatePollIfIdle()
        }
        render()
    }

    @objc private func selectSidebarIdleThreshold(_ sender: NSMenuItem) {
        let sec = max(5, sender.tag)
        sidebarIdleSeconds = sec
        defaults.set(sec, forKey: UserIdleGate.idleThresholdPreferenceKey)
        log("侧栏轮询前台静止等待阈值已设为 \(sec) 秒（Gemini 在后台时仍为 0 秒立即轮询）")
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
        issueItem?.title = issue.map { "异常：\($0.summary)" } ?? ""
        let state: String
        if let issue {
            state = "异常（\(issue.summary)）"
        } else {
            state = monitor.enabled ? "自动审批运行中" : "自动审批已暂停"
        }
        let title = monitor.enabled ? "暂停自动审批" : "开启自动审批"
        let mode = monitor.dryRun ? " · 只读观察" : ""
        toggleItem?.title = (hasHotKey ? "\(title)  \(GlobalHotKey.Shortcut.toggle.display)" : title) + mode
        durationItem?.title = "运行时长 · \(monitor.duration.label)"
        for item in durationItem?.submenu?.items ?? [] {
            item.state = item.representedObject as? String == monitor.duration.rawValue ? .on : .off
        }

        actionDelayItem?.title = delayController.menuSummaryTitle
        for item in actionDelayItem?.submenu?.items ?? [] {
            if let number = item.representedObject as? NSNumber {
                item.state = delayController.matchesPreset(number.doubleValue) ? .on : .off
            }
        }
        if delayController.isCustomValueSelected() {
            customActionDelayItem?.title = "自定义延迟秒数（当前：\(AutoActionDelayController.formatSeconds(delayController.delaySeconds)) 秒）…"
            customActionDelayItem?.state = .on
        } else {
            customActionDelayItem?.title = "自定义延迟秒数…"
            customActionDelayItem?.state = .off
        }
        actionDelayHUDToggleItem?.state = delayController.showCountdownHUD ? .on : .off

        redFlagPollToggleItem?.state = monitor.allowRedFlagPolling ? .on : .off
        blueDotPollToggleItem?.state = monitor.allowBlueDotPolling ? .on : .off
        let anyPollOn = monitor.allowRedFlagPolling || monitor.allowBlueDotPolling
        sidebarIdleThresholdItem?.title = "侧栏轮询等待 · 前台静止 \(sidebarIdleSeconds) 秒（后台立即）"
        sidebarIdleThresholdItem?.isEnabled = anyPollOn
        for item in sidebarIdleThresholdItem?.submenu?.items ?? [] where item.tag > 0 {
            item.state = item.tag == sidebarIdleSeconds ? .on : .off
        }

        let followOn = followUpClicker?.isSubEnabled == true
        followUpToggleItem?.state = followOn ? .on : .off
        let streak = followUpClicker?.currentStreak ?? 0
        let maxStreak = followUpClicker?.maxStreak ?? FollowUpAutoClicker.defaultMaxStreak
        followUpLimitItem?.title = "「是 / Yes」连点上限 · \(streak)/\(maxStreak) 次"
        followUpLimitItem?.isEnabled = followOn
        for item in followUpLimitItem?.submenu?.items ?? [] where item.tag > 0 {
            item.state = item.tag == maxStreak ? .on : .off
        }

        echoReplyToggleItem?.state = (echoReplySender?.isSubEnabled == true) ? .on : .off

        let scriptOn = scriptController.isEnabled
        let fullPassthrough = scriptController.allowAllIncludingHighRisk
        scriptToggleItem?.state = scriptOn ? .on : .off
        scriptFeedbackToggleItem?.state = scriptController.sendFeedbackByDefault ? .on : .off
        scriptFeedbackToggleItem?.isEnabled = scriptOn
        scriptAutoIterToggleItem?.state = (scriptController.autoApproveNonHighRisk || fullPassthrough) ? .on : .off
        scriptAutoIterToggleItem?.isEnabled = scriptOn
        scriptFullPassthroughItem?.state = fullPassthrough ? .on : .off

        let rawLimit = scriptController.rawMaxAutoIterations
        scriptIterLimitItem?.title = "脚本连续自动闭环上限 · \(scriptController.currentAutoStreak)/\(scriptController.maxIterationsDisplay) 轮"
        scriptIterLimitItem?.isEnabled = scriptOn && (scriptController.autoApproveNonHighRisk || fullPassthrough)
        for item in scriptIterLimitItem?.submenu?.items ?? [] where item.tag != 0 {
            let matches = (item.tag < 0 && rawLimit <= 0) || (item.tag > 0 && item.tag == rawLimit)
            item.state = matches ? .on : .off
        }

        let pendingScripts = scriptController.pendingCount
        pendingScriptItem?.isHidden = pendingScripts == 0
        if pendingScripts > 0 {
            pendingScriptItem?.title = "审核待执行的本机脚本（\(pendingScripts)）…"
        }
        scriptLogItem?.isEnabled = scriptController.hasLastRunLog

        updateCountdown()
        let scriptBadge: String
        if scriptOn && fullPassthrough {
            scriptBadge = " · ⚡全放通已开启"
        } else if scriptOn {
            scriptBadge = " · 脚本闭环已开启"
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
            remainingItem?.title = "剩余 \(text)"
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
        scriptWatcher?.triggerImmediateScan()
        echoReplySender?.scheduleQuickCheck(after: 0.15)
        updateCountdown()
        render()
        log("已打开控制菜单")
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
        alert.messageText = "无法打开本地日志"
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
        alert.messageText = "无法打开卡片样本"
        alert.informativeText = directory.path
        alert.runModal()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        countdownTimer?.invalidate()
        trustPollTimer?.invalidate()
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
        log("已退出")
        AppLog.local.flush()
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--check"] {
    exit(runBuiltInSelfChecks())
}
if arguments == ["--help"] {
    print("swift run GeminiAutoApprover [--dry-run | --check]")
    print("全自动闭环菜单栏工具 v0.4.13（启动自动注册辅助功能授权 + 同行坐标无损脚本提取 + 多窗口无饥饿扫描 + 全放通模式）")
    exit(EXIT_SUCCESS)
}
guard arguments.isEmpty || arguments == ["--dry-run"] else {
    FileHandle.standardError.write(Data("用法：swift run GeminiAutoApprover [--dry-run | --check]\n".utf8))
    exit(EXIT_FAILURE)
}

let instanceLock: SingleInstanceLock?
do {
    instanceLock = try SingleInstanceLock.acquire(in: AppLog.directory)
} catch {
    FileHandle.standardError.write(Data("AutoGemini 单实例锁初始化失败：\(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
guard let instanceLock else {
    let message = "已有 AutoGemini 实例正在运行，本次启动已退出。"
    log(message)
    AppLog.local.flush()
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = MenuBarApp(dryRun: arguments == ["--dry-run"])
application.delegate = delegate
withExtendedLifetime((delegate, instanceLock)) { application.run() }
