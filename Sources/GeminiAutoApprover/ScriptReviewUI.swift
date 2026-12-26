import AppKit
import Foundation

private struct QueuedScriptTask {
    let script: MarkedLocalScript
    let originSessionID: String?
    let windowTitle: String?
}

final class ScriptExecutionController {
    private static let handledHashesKey = "GeminiAutoApprove.handledLocalScriptHashes"
    private let defaults: UserDefaults
    private let delayController: AutoActionDelayController
    private var rules: LocalScriptRules
    private var handledHashes: [String]
    private var queue: [QueuedScriptTask] = []
    private var isExecuting = false
    private var executionTask: Task<Void, Never>?
    private var autoIterationStreak = 0
    private var lastAutoExecAt: Date?
    private var postFeedbackLockUntil: Date?
    private var activePanel: ScriptReviewPanel?
    private var activeTask: QueuedScriptTask?
    private var toastPanel: ScriptToastPanel?
    private var toastDismissWork: DispatchWorkItem?
    private lazy var reviewSound = NSSound(named: "Tink")
    private lazy var successSound = NSSound(named: "Hero")
    private lazy var failureSound = NSSound(named: "Basso")

    var onStateChange: (() -> Void)?
    var onScriptSucceededWithoutFeedback: (() -> Void)?

    var isEnabled: Bool { rules.enabled }
    var sendFeedbackByDefault: Bool { rules.sendFeedbackByDefault }
    var autoApproveNonHighRisk: Bool { rules.autoApproveNonHighRisk }
    var allowAllIncludingHighRisk: Bool { rules.allowAllIncludingHighRisk }
    /// 0 represents unlimited rounds ("不限轮数").
    var rawMaxAutoIterations: Int { rules.maxAutoIterations }
    var maxIterationsDisplay: String {
        rules.maxAutoIterations <= 0 ? "∞" : "\(rules.maxAutoIterations)"
    }
    var currentAutoStreak: Int { autoIterationStreak }
    var isBusy: Bool {
        if isExecuting || pendingCount > 0 { return true }
        if let lockUntil = postFeedbackLockUntil, Date() < lockUntil { return true }
        return false
    }
    var pendingCount: Int { queue.count + (activePanel?.script == nil ? 0 : 1) }
    var hasLastRunLog: Bool { FileManager.default.fileExists(atPath: LocalScriptRunner.logFileURL.path) }

    init(
        defaults: UserDefaults = .standard,
        delayController: AutoActionDelayController = AutoActionDelayController(defaults: nil, initialDelaySeconds: 0, headlessMode: true)
    ) {
        self.defaults = defaults
        self.delayController = delayController
        self.rules = LocalScriptRules.loadOrCreate()
        self.handledHashes = defaults.stringArray(forKey: Self.handledHashesKey) ?? []
    }

    func reloadRules() {
        rules = LocalScriptRules.loadOrCreate()
        onStateChange?()
    }

    func cancelActiveExecution() {
        executionTask?.cancel()
        executionTask = nil
        delayController.cancelCountdown(token: "script-exec")
        delayController.cancelCountdown(token: "script-feedback")
        if isExecuting {
            isExecuting = false
        }
    }

    func toggleEnabled() {
        reloadRules()
        rules.enabled.toggle()
        try? rules.save()
        if !rules.enabled {
            cancelActiveExecution()
            queue.removeAll()
            closePanel()
        }
        autoIterationStreak = 0
        log(rules.enabled ? "已开启 # gemini-ax:run 本机脚本接管" : "已关闭 # gemini-ax:run 本机脚本接管")
        onStateChange?()
    }

    func toggleSendFeedbackByDefault() {
        reloadRules()
        rules.sendFeedbackByDefault.toggle()
        try? rules.save()
        log(rules.sendFeedbackByDefault ? "已开启脚本输出默认回传至 Gemini" : "已关闭脚本输出默认回传至 Gemini")
        onStateChange?()
    }

    func toggleAutoApproveNonHighRisk() {
        reloadRules()
        rules.autoApproveNonHighRisk.toggle()
        if !rules.autoApproveNonHighRisk, rules.allowAllIncludingHighRisk {
            rules.allowAllIncludingHighRisk = false
        }
        try? rules.save()
        autoIterationStreak = 0
        log(rules.autoApproveNonHighRisk
            ? "已开启非高危脚本免弹窗自动执行并回传（上限 \(maxIterationsDisplay) 轮）"
            : "已关闭非高危脚本免弹窗自动执行（恢复弹窗确认）")
        onStateChange?()
    }

    func toggleAllowAllIncludingHighRisk() {
        reloadRules()
        rules.allowAllIncludingHighRisk.toggle()
        if rules.allowAllIncludingHighRisk {
            rules.enabled = true
            rules.autoApproveNonHighRisk = true
        }
        try? rules.save()
        autoIterationStreak = 0
        log(rules.allowAllIncludingHighRisk
            ? "⚡ 已开启「全放通模式」：所有本机脚本（含 sudo / 强制删除 / 强推等高危命令）均免弹窗自动执行并回传！"
            : "已关闭「全放通模式」：高危命令已恢复橙色弹窗人工拦截")
        onStateChange?()

        // If a review panel is currently waiting on screen and Full Passthrough was just turned ON, auto-run it immediately!
        if rules.allowAllIncludingHighRisk, !isExecuting, let waitingTask = activeTask {
            closePanel()
            autoIterationStreak += 1
            lastAutoExecAt = Date()
            log("[⚡全放通模式] 自动放行当前挂起的本机脚本（SHA-256 前8位：\(waitingTask.script.id.prefix(8))）")
            execute(waitingTask, sendFeedback: rules.sendFeedbackByDefault, remember: false, isAutoTriggered: true)
        }
    }

    func setMaxAutoIterations(_ limit: Int) {
        reloadRules()
        rules.maxAutoIterations = limit <= 0 ? 0 : limit
        try? rules.save()
        autoIterationStreak = 0
        let label = rules.maxAutoIterations <= 0 ? "不限轮数" : "\(rules.maxAutoIterations) 轮"
        log("本机脚本连续自动闭环上限已设为：\(label)")
        onStateChange?()
    }

    func resetAutoStreak() {
        autoIterationStreak = 0
        onStateChange?()
    }

    private func isWithinAutoIterationLimit() -> Bool {
        rules.maxAutoIterations <= 0 || autoIterationStreak < rules.maxAutoIterations
    }

    func enqueueBatch(_ batch: DetectedLocalScriptBatch) {
        reloadRules()
        guard rules.enabled else { return }

        if let lastAutoExecAt, Date().timeIntervalSince(lastAutoExecAt) >= 120, autoIterationStreak > 0 {
            autoIterationStreak = 0
        }

        var added = false
        for script in batch.scripts where script.isComplete {
            guard !handledHashes.contains(script.id),
                  activePanel?.script.id != script.id,
                  !queue.contains(where: { $0.script.id == script.id }) else {
                continue
            }
            queue.append(
                QueuedScriptTask(
                    script: script,
                    originSessionID: batch.originSessionID,
                    windowTitle: batch.windowTitle
                )
            )
            added = true
        }
        if added {
            onStateChange?()
            processNextIfIdle()
        }
    }

    func showActivePanelIfPresent() {
        activePanel?.orderFrontRegardless()
    }

    func openLastRunLog() {
        guard FileManager.default.fileExists(atPath: LocalScriptRunner.logFileURL.path) else {
            let alert = NSAlert()
            alert.messageText = "暂无本机脚本执行日志"
            alert.informativeText = LocalScriptRunner.logFileURL.path
            alert.runModal()
            return
        }
        NSWorkspace.shared.open(LocalScriptRunner.logFileURL)
    }

    func openRulesFile() {
        if !FileManager.default.fileExists(atPath: LocalScriptRules.fileURL.path) {
            try? rules.save()
        }
        if !NSWorkspace.shared.open(LocalScriptRules.fileURL) {
            let alert = NSAlert()
            alert.messageText = "无法打开本机脚本规则文件"
            alert.informativeText = LocalScriptRules.fileURL.path
            alert.runModal()
        }
    }

    private func markHandled(_ id: String) {
        guard !handledHashes.contains(id) else { return }
        handledHashes.append(id)
        if handledHashes.count > 200 {
            handledHashes = Array(handledHashes.suffix(200))
        }
        defaults.set(handledHashes, forKey: Self.handledHashesKey)
    }

    private func processNextIfIdle() {
        guard rules.enabled, !isExecuting, activePanel == nil, !queue.isEmpty else { return }
        let nextTask = queue.removeFirst()
        let next = nextTask.script
        activeTask = nextTask
        onStateChange?()

        let highRisk = LocalScriptRules.isHighRisk(next.command)
        if rules.allowsAutomatically(next.command), isWithinAutoIterationLimit() {
            autoIterationStreak += 1
            lastAutoExecAt = Date()
            let tag = (highRisk && rules.allowAllIncludingHighRisk) ? "[⚡全放通·高危直通] " : ""
            log("\(tag)自动执行本机脚本（第 \(autoIterationStreak)/\(maxIterationsDisplay) 轮，SHA-256 前8位：\(next.id.prefix(8))）")
            execute(nextTask, sendFeedback: rules.sendFeedbackByDefault, remember: false, isAutoTriggered: true)
            return
        }

        let capReachedNotice = (rules.allowsAutomatically(next.command) && !isWithinAutoIterationLimit())
            ? "已达连续自动迭代上限（\(maxIterationsDisplay) 轮），请人工确认是否继续执行："
            : nil
        let panel = ScriptReviewPanel(
            script: next,
            isHighRisk: highRisk,
            defaultSendFeedback: rules.sendFeedbackByDefault,
            customNotice: capReachedNotice,
            onExecute: { [weak self] sendFeedback, remember in
                self?.autoIterationStreak = 0
                self?.execute(nextTask, sendFeedback: sendFeedback, remember: remember, isAutoTriggered: false)
            },
            onEnableFullPassthroughAndExecute: { [weak self] sendFeedback in
                guard let self else { return }
                self.reloadRules()
                self.rules.enabled = true
                self.rules.autoApproveNonHighRisk = true
                self.rules.allowAllIncludingHighRisk = true
                try? self.rules.save()
                self.autoIterationStreak = 1
                self.lastAutoExecAt = Date()
                log("⚡ 已从审核弹窗一键开启「全放通模式」并放行高危脚本（SHA-256 前8位：\(next.id.prefix(8))）")
                self.onStateChange?()
                self.execute(nextTask, sendFeedback: sendFeedback, remember: false, isAutoTriggered: false)
            },
            onIgnore: { [weak self] in
                guard let self else { return }
                self.markHandled(next.id)
                log("已忽略一条 # gemini-ax:run 本机脚本（SHA-256 前8位：\(next.id.prefix(8))）")
                self.closePanel()
                self.onStateChange?()
                self.processNextIfIdle()
            }
        )
        activePanel = panel
        onStateChange?()
        panel.center()
        panel.orderFrontRegardless()
        reviewSound?.play()
    }

    private static func commandPreview(for command: String) -> String {
        let line = command
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? "zsh script"
        return line.count > 56 ? String(line.prefix(56)) + "…" : line
    }

    private func execute(
        _ task: QueuedScriptTask,
        sendFeedback: Bool,
        remember: Bool,
        isAutoTriggered: Bool
    ) {
        guard !isExecuting else { return }
        let script = task.script
        isExecuting = true
        markHandled(script.id)
        if remember {
            reloadRules()
            if rules.rememberCommand(script.command) {
                try? rules.save()
                log("已将该本机脚本加入精确白名单（SHA-256 前8位：\(script.id.prefix(8))）")
            }
        }
        activePanel?.setExecutingState(
            sendFeedback ? "正在本机 /bin/zsh 执行，完成后将自动把输出回送至原会话…" : "正在本机 /bin/zsh 中执行脚本…"
        )
        let cmdPreview = Self.commandPreview(for: script.command)

        executionTask?.cancel()
        executionTask = Task { @MainActor [weak self] in
            guard let self else { return }

            if isAutoTriggered, self.delayController.delaySeconds > 0 {
                let dText = AutoActionDelayController.formatSeconds(self.delayController.delaySeconds)
                log("[演示延迟] 将在 \(dText) 秒后自动执行本机脚本（`\(cmdPreview)`，SHA-256 前8位：\(script.id.prefix(8))）")
                let ok = await self.delayController.waitBeforeAutoAction(
                    token: "script-exec",
                    actionTitle: "自动执行 # gemini-ax:run 本机脚本",
                    detail: cmdPreview
                )
                guard ok, !Task.isCancelled, self.rules.enabled else {
                    self.isExecuting = false
                    self.executionTask = nil
                    self.closePanel()
                    self.onStateChange?()
                    return
                }
            }

            log("开始执行本机标记脚本（回送输出：\(sendFeedback ? "是" : "否")，SHA-256 前8位：\(script.id.prefix(8))）")
            let result = await LocalScriptRunner.run(script.command)
            guard !Task.isCancelled else {
                self.isExecuting = false
                self.executionTask = nil
                self.closePanel()
                self.onStateChange?()
                return
            }

            let lastLine = result.output
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .last { !$0.isEmpty }

            var feedbackNote = ""
            var preAnnouncedResultToast = false
            if sendFeedback {
                let feedbackDelay = self.delayController.delaySeconds
                if feedbackDelay > 0 {
                    preAnnouncedResultToast = true
                    self.closePanel()
                    let dText = AutoActionDelayController.formatSeconds(feedbackDelay)
                    let statusTag = result.succeeded
                        ? "执行成功（退出码 0）"
                        : (result.timedOut ? "执行超时 180s" : "执行报错（退出码 \(result.exitCode)）")
                    if result.succeeded {
                        self.successSound?.play()
                    } else {
                        self.failureSound?.play()
                    }
                    self.showToast(
                        title: "\(statusTag) · \(dText)s 后回送",
                        subtitle: lastLine ?? "即将自动将输出回传至原 Gemini 会话",
                        succeeded: result.succeeded
                    )
                    log("[演示延迟] 本机脚本\(statusTag)，将在 \(dText) 秒后自动把输出回送至原 Gemini 会话")
                    let ok = await self.delayController.waitBeforeAutoAction(
                        token: "script-feedback",
                        actionTitle: "自动将脚本执行结果回送 Gemini",
                        detail: "\(statusTag) · \(cmdPreview)"
                    )
                    guard ok, !Task.isCancelled, self.rules.enabled else {
                        self.isExecuting = false
                        self.executionTask = nil
                        self.onStateChange?()
                        return
                    }
                }

                let lockSeconds: TimeInterval = 2.5
                self.postFeedbackLockUntil = Date().addingTimeInterval(lockSeconds)
                DispatchQueue.main.asyncAfter(deadline: .now() + lockSeconds + 0.1) { [weak self] in
                    self?.onStateChange?()
                }
                self.activePanel?.setExecutingState("脚本已执行完毕，正在锁定原会话并回送输出…")
                let payload = GeminiReplySender.formatFeedbackMessage(command: script.command, result: result)
                let sendOutcome = await GeminiReplySender.sendToConversation(
                    payload,
                    targetSessionID: task.originSessionID,
                    targetWindowTitle: task.windowTitle
                )
                switch sendOutcome {
                case .sent:
                    feedbackNote = " · 输出已回送 Gemini"
                    log("本机脚本输出已自动回送至原 Gemini 会话")
                case .draftProtectedCopiedToClipboard:
                    feedbackNote = " · 输入框有草稿，回传内容已复制"
                    log("Gemini 输入框已有未发送草稿，回传结果已写入剪贴板以保护草稿")
                case .failed(let err):
                    feedbackNote = " · 回送提示(\(err))"
                    log("本机脚本输出回送提示：\(err)")
                }
            }

            self.isExecuting = false
            self.executionTask = nil
            self.closePanel()

            if result.succeeded {
                log("本机标记脚本执行成功\(feedbackNote)")
                if !preAnnouncedResultToast {
                    self.successSound?.play()
                }
                self.showToast(
                    title: "执行成功\(feedbackNote)",
                    subtitle: lastLine ?? "点击查看 last-script-run.log",
                    succeeded: true
                )
                if !sendFeedback {
                    self.onScriptSucceededWithoutFeedback?()
                }
            } else {
                let reason = result.timedOut ? "超时 180s" : "退出码 \(result.exitCode)"
                log("本机标记脚本执行失败（\(reason)）\(feedbackNote)")
                if !preAnnouncedResultToast {
                    self.failureSound?.play()
                }
                self.showToast(
                    title: "执行报错（\(reason)）\(feedbackNote)",
                    subtitle: lastLine ?? "错误已回送 Gemini 继续排查，点击查看完整日志",
                    succeeded: false
                )
            }
            self.onStateChange?()
            self.processNextIfIdle()
        }
    }

    private func closePanel() {
        activePanel?.orderOut(nil)
        activePanel = nil
        activeTask = nil
    }

    private func showToast(title: String, subtitle: String, succeeded: Bool) {
        toastDismissWork?.cancel()
        toastPanel?.orderOut(nil)
        let toast = ScriptToastPanel(title: title, subtitle: subtitle, succeeded: succeeded) { [weak self] in
            self?.dismissToast()
            self?.openLastRunLog()
        }
        toastPanel = toast
        toast.showAnimated()
        let duration: TimeInterval = succeeded ? 4.2 : 6.2
        let work = DispatchWorkItem { [weak self] in
            self?.dismissToast()
        }
        toastDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func dismissToast() {
        toastDismissWork?.cancel()
        toastDismissWork = nil
        guard let toast = toastPanel else { return }
        toastPanel = nil
        toast.fadeOutAndClose()
    }
}

private final class ScriptReviewPanel: NSPanel, NSWindowDelegate {
    let script: MarkedLocalScript
    private let defaultSendFeedback: Bool
    private let onExecute: (_ sendFeedback: Bool, _ remember: Bool) -> Void
    private let onEnableFullPassthroughAndExecute: (_ sendFeedback: Bool) -> Void
    private let onIgnore: () -> Void
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let feedbackCheckbox: NSButton
    private var actionButtons: [NSButton] = []

    init(
        script: MarkedLocalScript,
        isHighRisk: Bool,
        defaultSendFeedback: Bool,
        customNotice: String? = nil,
        onExecute: @escaping (_ sendFeedback: Bool, _ remember: Bool) -> Void,
        onEnableFullPassthroughAndExecute: @escaping (_ sendFeedback: Bool) -> Void,
        onIgnore: @escaping () -> Void
    ) {
        self.script = script
        self.defaultSendFeedback = defaultSendFeedback
        self.onExecute = onExecute
        self.onEnableFullPassthroughAndExecute = onEnableFullPassthroughAndExecute
        self.onIgnore = onIgnore
        self.feedbackCheckbox = NSButton(
            checkboxWithTitle: "执行完成后自动把输出与退出码回送给原 Gemini 会话（闭环迭代排错）",
            target: nil,
            action: nil
        )
        self.feedbackCheckbox.state = defaultSendFeedback ? .on : .off

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 670, height: 435),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        title = "审核本机执行脚本 · AutoGemini"
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        delegate = self

        let headerText: String
        if isHighRisk {
            headerText = "⚠️ 检测到高危命令特征（如 sudo / 强制删除 / 强推），当前未开启全放通模式，请核对："
        } else if let customNotice {
            headerText = customNotice
        } else {
            headerText = "检测到 Gemini 回复中的 # gemini-ax:run 脚本，确认后将在本机 /bin/zsh 执行："
        }
        let header = NSTextField(wrappingLabelWithString: headerText)
        header.font = .systemFont(ofSize: 13, weight: isHighRisk ? .semibold : .regular)
        if isHighRisk {
            header.textColor = .systemOrange
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 626, height: 235))
        textView.autoresizingMask = [.width]
        textView.isEditable = false
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = script.displayCommand
        scroll.documentView = textView

        statusLabel.stringValue = "提示：也可在菜单栏（⌃⇧⌘M）勾选「⚡ 全放通模式」，后续高危命令将免弹窗直接执行。"
        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor

        let ignoreButton = ClickThroughButton(title: "忽略", target: self, action: #selector(handleIgnore))
        ignoreButton.keyEquivalent = "\u{1b}"

        let runOnlyButton = ClickThroughButton(title: "仅执行不回送", target: self, action: #selector(handleRunNoFeedback))

        let primaryTitle = defaultSendFeedback ? "执行并回送输出" : "在本机执行"
        let runPrimaryButton = ClickThroughButton(title: primaryTitle, target: self, action: #selector(handleRunPrimary))
        runPrimaryButton.keyEquivalent = "\r"
        runPrimaryButton.bezelColor = .controlAccentColor

        var buttonViews: [NSView] = [ignoreButton, runOnlyButton]
        actionButtons = [ignoreButton, runOnlyButton, runPrimaryButton, feedbackCheckbox]

        if isHighRisk {
            let yoloButton = ClickThroughButton(
                title: "⚡ 开启全放通并执行",
                target: self,
                action: #selector(handleEnableYoloAndRun)
            )
            buttonViews.append(yoloButton)
            actionButtons.append(yoloButton)
        } else {
            let rememberButton = ClickThroughButton(
                title: "加入白名单并执行",
                target: self,
                action: #selector(handleRunAndRemember)
            )
            buttonViews.append(rememberButton)
            actionButtons.append(rememberButton)
        }
        buttonViews.append(runPrimaryButton)

        let buttonRow = NSStackView(views: buttonViews)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10

        let stack = NSStackView(views: [header, scroll, feedbackCheckbox, statusLabel, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 11
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let contentView {
            contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
                stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
                stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -18),
                header.widthAnchor.constraint(equalTo: stack.widthAnchor),
                scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
                scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
                statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }
    }

    func setExecutingState(_ text: String) {
        statusLabel.stringValue = text
        for btn in actionButtons {
            btn.isEnabled = false
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onIgnore()
        return false
    }

    @objc private func handleIgnore() { onIgnore() }
    @objc private func handleRunNoFeedback() { onExecute(false, false) }
    @objc private func handleRunPrimary() { onExecute(feedbackCheckbox.state == .on, false) }
    @objc private func handleRunAndRemember() { onExecute(feedbackCheckbox.state == .on, true) }
    @objc private func handleEnableYoloAndRun() { onEnableFullPassthroughAndExecute(feedbackCheckbox.state == .on) }
}

private final class ClickThroughButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class ScriptToastPanel: NSPanel {
    private let onClick: () -> Void

    init(title: String, subtitle: String, succeeded: Bool, onClick: @escaping () -> Void) {
        self.onClick = onClick
        let width: CGFloat = 370
        let height: CGFloat = 78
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

        let symbolName = succeeded ? "checkmark.circle.fill" : "xmark.circle.fill"
        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
            iconView.image = img.withSymbolConfiguration(config)
        }
        iconView.contentTintColor = succeeded ? .systemGreen : .systemRed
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

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        effect.addGestureRecognizer(click)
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

    @objc private func handleClick() { onClick() }
}
