import AppKit
import Foundation

private struct QueuedScriptTask {
    let script: MarkedLocalScript
    let originSessionID: String?
    let windowTitle: String?
}

struct PendingFeedbackRecovery {
    let payload: String
    let originSessionID: String?
    let windowTitle: String?
    let reason: String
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
    private var pendingFeedback: PendingFeedbackRecovery?
    private var recoveryPanel: FeedbackRecoveryPanel?
    private var isResendingFeedback = false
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
    /// 0 represents unlimited rounds.
    var rawMaxAutoIterations: Int { rules.maxAutoIterations }
    var maxIterationsDisplay: String {
        rules.maxAutoIterations <= 0 ? "∞" : "\(rules.maxAutoIterations)"
    }
    var currentAutoStreak: Int { autoIterationStreak }
    var hasPendingFeedbackRecovery: Bool { pendingFeedback != nil }
    var isBusy: Bool {
        if isExecuting || isResendingFeedback || pendingCount > 0 { return true }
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
        log(rules.enabled
            ? tr("Enabled # gemini-ax:run local script runner", "已开启 # gemini-ax:run 本机脚本接管")
            : tr("Disabled # gemini-ax:run local script runner", "已关闭 # gemini-ax:run 本机脚本接管")
        )
        onStateChange?()
    }

    func toggleSendFeedbackByDefault() {
        reloadRules()
        rules.sendFeedbackByDefault.toggle()
        try? rules.save()
        log(rules.sendFeedbackByDefault
            ? tr("Enabled sending script output back to Gemini by default", "已开启脚本输出默认回传至 Gemini")
            : tr("Disabled sending script output back to Gemini by default", "已关闭脚本输出默认回传至 Gemini")
        )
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
            ? tr(
                "Enabled prompt-free execution & feedback for non-high-risk scripts (limit: \(maxIterationsDisplay) rounds)",
                "已开启非高危脚本免弹窗自动执行并回传（上限 \(maxIterationsDisplay) 轮）"
            )
            : tr(
                "Disabled prompt-free execution for non-high-risk scripts (manual review restored)",
                "已关闭非高危脚本免弹窗自动执行（恢复弹窗确认）"
            )
        )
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
            ? tr(
                "⚡ Enabled \"Full Passthrough Mode\": ALL local scripts (including high-risk sudo / rm -rf / force-push commands) will auto-run without prompts!",
                "⚡ 已开启「全放通模式」：所有本机脚本（含 sudo / 强制删除 / 强推等高危命令）均免弹窗自动执行并回传！"
            )
            : tr(
                "Disabled \"Full Passthrough Mode\": orange review panel restored for high-risk commands",
                "已关闭「全放通模式」：高危命令已恢复橙色弹窗人工拦截"
            )
        )
        onStateChange?()

        // If a review panel is currently waiting on screen and Full Passthrough was just turned ON, auto-run it immediately.
        if rules.allowAllIncludingHighRisk, !isExecuting, let waitingTask = activeTask {
            closePanel()
            autoIterationStreak += 1
            lastAutoExecAt = Date()
            log(tr(
                "[⚡ Full Passthrough] Auto-releasing currently pending local script (SHA-256 prefix: \(waitingTask.script.id.prefix(8)))",
                "[⚡全放通模式] 自动放行当前挂起的本机脚本（SHA-256 前8位：\(waitingTask.script.id.prefix(8))）"
            ))
            execute(waitingTask, sendFeedback: rules.sendFeedbackByDefault, remember: false, isAutoTriggered: true)
        }
    }

    func setMaxAutoIterations(_ limit: Int) {
        reloadRules()
        rules.maxAutoIterations = limit <= 0 ? 0 : limit
        try? rules.save()
        autoIterationStreak = 0
        let label = rules.maxAutoIterations <= 0
            ? tr("Unlimited", "不限轮数")
            : tr("\(rules.maxAutoIterations) rounds", "\(rules.maxAutoIterations) 轮")
        log(tr(
            "Set local script closed-loop iteration limit to: \(label)",
            "本机脚本连续自动闭环上限已设为：\(label)"
        ))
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

    func showFeedbackRecoveryPanel() {
        guard let recovery = pendingFeedback else { return }
        presentFeedbackRecovery(recovery)
    }

    func copyPendingFeedback() {
        guard let recovery = pendingFeedback else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(recovery.payload, forType: .string)
        log(tr(
            "Copied blocked script feedback payload to clipboard",
            "已将待补发的脚本回执复制到剪贴板"
        ))
        showToast(
            title: tr("Copied Script Output", "已复制脚本回执"),
            subtitle: tr("Paste it into the original Gemini conversation", "请粘贴回原 Gemini 对话"),
            succeeded: true
        )
    }

    func resendPendingFeedback(ignoreSessionCheck: Bool = false) {
        guard !isResendingFeedback, let recovery = pendingFeedback else { return }
        isResendingFeedback = true
        recoveryPanel?.setBusyState(tr("Resending to original session…", "正在核验原会话并补发…"))
        onStateChange?()
        let quietScript = !defaults.bool(forKey: "AllowScriptForegroundFallback")
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await GeminiReplySender.sendToConversation(
                recovery.payload,
                targetSessionID: recovery.originSessionID,
                targetWindowTitle: recovery.windowTitle,
                quietScript: quietScript,
                ignoreSessionCheck: ignoreSessionCheck,
                allowQuietSidebarSwitch: true
            )
            self.isResendingFeedback = false
            switch outcome {
            case .sent:
                self.pendingFeedback = nil
                self.closeRecoveryPanel()
                log(tr("Resent blocked script output to Gemini", "已成功补发此前拦截的脚本回执"))
                self.showToast(
                    title: tr("Resent Script Output", "脚本回执已补发"),
                    subtitle: tr("Delivered to original Gemini session", "已回送至原 Gemini 会话"),
                    succeeded: true
                )
            case .draftProtectedCopiedToClipboard:
                let msg = tr(
                    "Composer has an unsent draft; clear it first or copy the output manually",
                    "输入框有未发送草稿，请清空后再补发或直接复制回执"
                )
                self.recoveryPanel?.setErrorState(msg)
            case .failed(let err):
                self.recoveryPanel?.setErrorState(err)
            }
            self.onStateChange?()
        }
    }

    private func presentFeedbackRecovery(_ recovery: PendingFeedbackRecovery) {
        pendingFeedback = recovery
        recoveryPanel?.orderOut(nil)
        let panel = FeedbackRecoveryPanel(
            recovery: recovery,
            onResend: { [weak self] in self?.resendPendingFeedback(ignoreSessionCheck: false) },
            onCopy: { [weak self] in self?.copyPendingFeedback() },
            onDismiss: { [weak self] in self?.closeRecoveryPanel() }
        )
        recoveryPanel = panel
        panel.center()
        panel.orderFrontRegardless()
        onStateChange?()
    }

    private func closeRecoveryPanel() {
        recoveryPanel?.orderOut(nil)
        recoveryPanel = nil
    }

    func openLastRunLog() {
        guard FileManager.default.fileExists(atPath: LocalScriptRunner.logFileURL.path) else {
            let alert = NSAlert()
            alert.messageText = tr("No Local Script Log Yet", "暂无本机脚本执行日志")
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
            alert.messageText = tr("Unable to Open Local Script Rules File", "无法打开本机脚本规则文件")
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
            let tag = (highRisk && rules.allowAllIncludingHighRisk)
                ? tr("[⚡ Full Passthrough · High-Risk] ", "[⚡全放通·高危直通] ")
                : ""
            log(tr(
                "\(tag)Auto-executing local script (round \(autoIterationStreak)/\(maxIterationsDisplay), SHA-256 prefix: \(next.id.prefix(8)))",
                "\(tag)自动执行本机脚本（第 \(autoIterationStreak)/\(maxIterationsDisplay) 轮，SHA-256 前8位：\(next.id.prefix(8))）"
            ))
            execute(nextTask, sendFeedback: rules.sendFeedbackByDefault, remember: false, isAutoTriggered: true)
            return
        }

        let capReachedDisplay = (rules.allowsAutomatically(next.command) && !isWithinAutoIterationLimit())
            ? maxIterationsDisplay
            : nil
        let panel = ScriptReviewPanel(
            script: next,
            isHighRisk: highRisk,
            defaultSendFeedback: rules.sendFeedbackByDefault,
            iterationCapReachedDisplay: capReachedDisplay,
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
                log(tr(
                    "⚡ Enabled \"Full Passthrough Mode\" from review panel and executed high-risk script (SHA-256 prefix: \(next.id.prefix(8)))",
                    "⚡ 已从审核弹窗一键开启「全放通模式」并放行高危脚本（SHA-256 前8位：\(next.id.prefix(8))）"
                ))
                self.onStateChange?()
                self.execute(nextTask, sendFeedback: sendFeedback, remember: false, isAutoTriggered: false)
            },
            onIgnore: { [weak self] in
                guard let self else { return }
                self.markHandled(next.id)
                log(tr(
                    "Ignored # gemini-ax:run local script (SHA-256 prefix: \(next.id.prefix(8)))",
                    "已忽略一条 # gemini-ax:run 本机脚本（SHA-256 前8位：\(next.id.prefix(8))）"
                ))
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
                log(tr(
                    "Added local script to exact allowlist (SHA-256 prefix: \(script.id.prefix(8)))",
                    "已将该本机脚本加入精确白名单（SHA-256 前8位：\(script.id.prefix(8))）"
                ))
            }
        }
        activePanel?.setExecutingState(
            sendFeedback
                ? tr(
                    "Running in local /bin/zsh; output will be posted back to the session automatically…",
                    "正在本机 /bin/zsh 执行，完成后将自动把输出回送至原会话…"
                )
                : tr(
                    "Running script in local /bin/zsh…",
                    "正在本机 /bin/zsh 中执行脚本…"
                )
        )
        let cmdPreview = Self.commandPreview(for: script.command)

        executionTask?.cancel()
        executionTask = Task { @MainActor [weak self] in
            guard let self else { return }

            if isAutoTriggered, self.delayController.delaySeconds > 0 {
                let dText = AutoActionDelayController.formatSeconds(self.delayController.delaySeconds)
                log(tr(
                    "[Demo Delay] Auto-running local script in \(dText)s (`\(cmdPreview)`, SHA-256 prefix: \(script.id.prefix(8)))",
                    "[演示延迟] 将在 \(dText) 秒后自动执行本机脚本（`\(cmdPreview)`，SHA-256 前8位：\(script.id.prefix(8))）"
                ))
                let ok = await self.delayController.waitBeforeAutoAction(
                    token: "script-exec",
                    actionTitle: tr(
                        "Auto-run # gemini-ax:run local script",
                        "自动执行 # gemini-ax:run 本机脚本"
                    ),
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

            log(tr(
                "Executing marked local script (send feedback: \(sendFeedback ? "yes" : "no"), SHA-256 prefix: \(script.id.prefix(8)))",
                "开始执行本机标记脚本（回送输出：\(sendFeedback ? "是" : "否")，SHA-256 前8位：\(script.id.prefix(8))）"
            ))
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
                        ? tr("Succeeded (exit 0)", "执行成功（退出码 0）")
                        : (result.timedOut
                            ? tr("Timed out (180s)", "执行超时 180s")
                            : tr("Failed (exit \(result.exitCode))", "执行报错（退出码 \(result.exitCode)）"))
                    if result.succeeded {
                        self.successSound?.play()
                    } else {
                        self.failureSound?.play()
                    }
                    self.showToast(
                        title: tr("\(statusTag) · Sending in \(dText)s", "\(statusTag) · \(dText)s 后回送"),
                        subtitle: lastLine ?? tr(
                            "Posting output back to the originating Gemini session…",
                            "即将自动将输出回传至原 Gemini 会话"
                        ),
                        succeeded: result.succeeded
                    )
                    log(tr(
                        "[Demo Delay] Local script \(statusTag); posting output back to Gemini in \(dText)s",
                        "[演示延迟] 本机脚本\(statusTag)，将在 \(dText) 秒后自动把输出回送至原 Gemini 会话"
                    ))
                    let ok = await self.delayController.waitBeforeAutoAction(
                        token: "script-feedback",
                        actionTitle: tr(
                            "Auto-post script execution output to Gemini",
                            "自动将脚本执行结果回送 Gemini"
                        ),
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
                self.activePanel?.setExecutingState(tr(
                    "Script finished; locking origin session and sending output…",
                    "脚本已执行完毕，正在锁定原会话并回送输出…"
                ))
                let payload = GeminiReplySender.formatFeedbackMessage(command: script.command, result: result)
                let quietScript = !self.defaults.bool(forKey: "AllowScriptForegroundFallback")
                let sendOutcome = await GeminiReplySender.sendToConversation(
                    payload,
                    targetSessionID: task.originSessionID,
                    targetWindowTitle: task.windowTitle,
                    quietScript: quietScript
                )
                switch sendOutcome {
                case .sent:
                    self.pendingFeedback = nil
                    self.closeRecoveryPanel()
                    feedbackNote = tr(" · Output sent to Gemini", " · 输出已回送 Gemini")
                    log(tr(
                        "Local script output sent back to originating Gemini session",
                        "本机脚本输出已自动回送至原 Gemini 会话"
                    ))
                case .draftProtectedCopiedToClipboard:
                    if quietScript {
                        let reason = tr(
                            "Unsent draft detected in Gemini composer; silent send paused without overwriting your clipboard.",
                            "检测到 Gemini 输入框有未发送草稿，静默回送已拦截且未覆盖你的剪贴板。"
                        )
                        self.presentFeedbackRecovery(PendingFeedbackRecovery(
                            payload: payload,
                            originSessionID: task.originSessionID,
                            windowTitle: task.windowTitle,
                            reason: reason
                        ))
                        feedbackNote = tr(" · Draft protected (recovery panel opened)", " · 输入框有草稿，已弹出补发面板")
                    } else {
                        feedbackNote = tr(" · Draft detected, copied to clipboard", " · 输入框有草稿，回传内容已复制")
                    }
                    log(tr(
                        "Unsent draft detected in Gemini composer; protected user draft",
                        "Gemini 输入框已有未发送草稿，已保护草稿未覆盖"
                    ))
                case .failed(let err):
                    if quietScript {
                        self.presentFeedbackRecovery(PendingFeedbackRecovery(
                            payload: payload,
                            originSessionID: task.originSessionID,
                            windowTitle: task.windowTitle,
                            reason: err
                        ))
                    }
                    feedbackNote = tr(" · Feedback notice (\(err))", " · 回送提示(\(err))")
                    log(tr(
                        "Local script feedback notice: \(err)",
                        "本机脚本输出回送提示：\(err)"
                    ))
                }
            }

            self.isExecuting = false
            self.executionTask = nil
            self.closePanel()

            if result.succeeded {
                log(tr("Marked local script succeeded\(feedbackNote)", "本机标记脚本执行成功\(feedbackNote)"))
                if !preAnnouncedResultToast {
                    self.successSound?.play()
                }
                self.showToast(
                    title: tr("Succeeded\(feedbackNote)", "执行成功\(feedbackNote)"),
                    subtitle: lastLine ?? tr("Click to view last-script-run.log", "点击查看 last-script-run.log"),
                    succeeded: true
                )
                if !sendFeedback {
                    self.onScriptSucceededWithoutFeedback?()
                }
            } else {
                let reason = result.timedOut
                    ? tr("timeout 180s", "超时 180s")
                    : tr("exit code \(result.exitCode)", "退出码 \(result.exitCode)")
                log(tr(
                    "Marked local script failed (\(reason))\(feedbackNote)",
                    "本机标记脚本执行失败（\(reason)）\(feedbackNote)"
                ))
                if !preAnnouncedResultToast {
                    self.failureSound?.play()
                }
                self.showToast(
                    title: tr("Failed (\(reason))\(feedbackNote)", "执行报错（\(reason)）\(feedbackNote)"),
                    subtitle: lastLine ?? tr(
                        "Error sent to Gemini for debugging; click to view full log",
                        "错误已回送 Gemini 继续排查，点击查看完整日志"
                    ),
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
    private let isHighRisk: Bool
    private let defaultSendFeedback: Bool
    private let iterationCapReachedDisplay: String?
    private let onExecute: (_ sendFeedback: Bool, _ remember: Bool) -> Void
    private let onEnableFullPassthroughAndExecute: (_ sendFeedback: Bool) -> Void
    private let onIgnore: () -> Void
    private let headerLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let feedbackCheckbox: NSButton
    private let ignoreButton: ClickThroughButton
    private let runOnlyButton: ClickThroughButton
    private let runPrimaryButton: ClickThroughButton
    private var yoloButton: ClickThroughButton?
    private var rememberButton: ClickThroughButton?
    private var actionButtons: [NSButton] = []
    private var isCurrentlyExecuting = false
    private var languageObserver: NSObjectProtocol?

    init(
        script: MarkedLocalScript,
        isHighRisk: Bool,
        defaultSendFeedback: Bool,
        iterationCapReachedDisplay: String? = nil,
        onExecute: @escaping (_ sendFeedback: Bool, _ remember: Bool) -> Void,
        onEnableFullPassthroughAndExecute: @escaping (_ sendFeedback: Bool) -> Void,
        onIgnore: @escaping () -> Void
    ) {
        self.script = script
        self.isHighRisk = isHighRisk
        self.defaultSendFeedback = defaultSendFeedback
        self.iterationCapReachedDisplay = iterationCapReachedDisplay
        self.onExecute = onExecute
        self.onEnableFullPassthroughAndExecute = onEnableFullPassthroughAndExecute
        self.onIgnore = onIgnore
        self.feedbackCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        self.feedbackCheckbox.state = defaultSendFeedback ? .on : .off
        self.ignoreButton = ClickThroughButton(title: "", target: nil, action: nil)
        self.runOnlyButton = ClickThroughButton(title: "", target: nil, action: nil)
        self.runPrimaryButton = ClickThroughButton(title: "", target: nil, action: nil)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 435),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        delegate = self

        headerLabel.font = .systemFont(ofSize: 13, weight: isHighRisk ? .semibold : .regular)
        if isHighRisk {
            headerLabel.textColor = .systemOrange
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 636, height: 235))
        textView.autoresizingMask = [.width]
        textView.isEditable = false
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = script.displayCommand
        scroll.documentView = textView

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor

        ignoreButton.target = self
        ignoreButton.action = #selector(handleIgnore)
        ignoreButton.keyEquivalent = "\u{1b}"

        runOnlyButton.target = self
        runOnlyButton.action = #selector(handleRunNoFeedback)

        runPrimaryButton.target = self
        runPrimaryButton.action = #selector(handleRunPrimary)
        runPrimaryButton.keyEquivalent = "\r"
        runPrimaryButton.bezelColor = .controlAccentColor

        var buttonViews: [NSView] = [ignoreButton, runOnlyButton]
        actionButtons = [ignoreButton, runOnlyButton, runPrimaryButton, feedbackCheckbox]

        if isHighRisk {
            let yolo = ClickThroughButton(title: "", target: self, action: #selector(handleEnableYoloAndRun))
            self.yoloButton = yolo
            buttonViews.append(yolo)
            actionButtons.append(yolo)
        } else {
            let remember = ClickThroughButton(title: "", target: self, action: #selector(handleRunAndRemember))
            self.rememberButton = remember
            buttonViews.append(remember)
            actionButtons.append(remember)
        }
        buttonViews.append(runPrimaryButton)

        let buttonRow = NSStackView(views: buttonViews)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10

        let stack = NSStackView(views: [headerLabel, scroll, feedbackCheckbox, statusLabel, buttonRow])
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
                headerLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
                scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
                scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
                statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }

        refreshLocalizedStrings()
        languageObserver = NotificationCenter.default.addObserver(
            forName: L10n.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshLocalizedStrings()
        }
    }

    deinit {
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
        }
    }

    private func refreshLocalizedStrings() {
        title = tr("Review Local Script · AutoGemini", "审核本机执行脚本 · AutoGemini")
        if isHighRisk {
            headerLabel.stringValue = tr(
                "⚠️ High-risk command pattern detected (e.g. sudo / rm -rf / force-push). Full Passthrough Mode is currently OFF—please review:",
                "⚠️ 检测到高危命令特征（如 sudo / 强制删除 / 强推），当前未开启全放通模式，请核对："
            )
        } else if let cap = iterationCapReachedDisplay {
            headerLabel.stringValue = tr(
                "Reached consecutive auto-iteration limit (\(cap) rounds). Please confirm whether to continue running:",
                "已达连续自动迭代上限（\(cap) 轮），请人工确认是否继续执行："
            )
        } else {
            headerLabel.stringValue = tr(
                "Detected a # gemini-ax:run script in Gemini's reply. Confirm to execute in local /bin/zsh:",
                "检测到 Gemini 回复中的 # gemini-ax:run 脚本，确认后将在本机 /bin/zsh 执行："
            )
        }

        feedbackCheckbox.title = tr(
            "Automatically send stdout/stderr & exit code back to the originating Gemini session (closed-loop debugging)",
            "执行完成后自动把输出与退出码回送给原 Gemini 会话（闭环迭代排错）"
        )
        if !isCurrentlyExecuting {
            statusLabel.stringValue = tr(
                "Tip: Enable \"⚡ Full Passthrough Mode\" in the menu bar (⌃⇧⌘M) to auto-run high-risk commands without prompts.",
                "提示：也可在菜单栏（⌃⇧⌘M）勾选「⚡ 全放通模式」，后续高危命令将免弹窗直接执行。"
            )
        }
        ignoreButton.title = tr("Ignore", "忽略")
        runOnlyButton.title = tr("Run Without Feedback", "仅执行不回送")
        runPrimaryButton.title = defaultSendFeedback
            ? tr("Run & Send Output", "执行并回送输出")
            : tr("Run Locally", "在本机执行")
        yoloButton?.title = tr("⚡ Enable Full Passthrough & Run", "⚡ 开启全放通并执行")
        rememberButton?.title = tr("Allowlist & Run", "加入白名单并执行")
    }

    func setExecutingState(_ text: String) {
        isCurrentlyExecuting = true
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
        let width: CGFloat = 380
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

private final class FeedbackRecoveryPanel: NSPanel, NSWindowDelegate {
    private let onResend: () -> Void
    private let onCopy: () -> Void
    private let onDismiss: () -> Void
    private let headerLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let dismissButton: ClickThroughButton
    private let copyButton: ClickThroughButton
    private let resendButton: ClickThroughButton

    init(
        recovery: PendingFeedbackRecovery,
        onResend: @escaping () -> Void,
        onCopy: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.onResend = onResend
        self.onCopy = onCopy
        self.onDismiss = onDismiss
        self.dismissButton = ClickThroughButton(title: tr("Close", "关闭"), target: nil, action: nil)
        self.copyButton = ClickThroughButton(title: tr("Copy Output", "复制回执"), target: nil, action: nil)
        self.resendButton = ClickThroughButton(title: tr("Resend to Origin Session", "切回原对话后补发"), target: nil, action: nil)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 390),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        title = tr("Script Feedback Recovery · AutoGemini", "脚本回执防串会话恢复 · AutoGemini")
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        delegate = self

        headerLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        headerLabel.textColor = .systemOrange
        headerLabel.stringValue = recovery.reason

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 596, height: 220))
        textView.autoresizingMask = [.width]
        textView.isEditable = false
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let previewLimit = 8000
        textView.string = recovery.payload.count > previewLimit
            ? String(recovery.payload.prefix(previewLimit)) + tr("\n…(truncated preview; copy or resend uses full output)", "\n…（仅截断预览，复制与补发使用完整内容）")
            : recovery.payload
        scroll.documentView = textView

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = tr(
            "Your clipboard was not modified. Return to the original conversation and click Resend, or copy manually.",
            "未覆盖你的剪贴板。可切回原对话后点击补发，或手动复制回执。"
        )

        dismissButton.target = self
        dismissButton.action = #selector(handleDismiss)
        dismissButton.keyEquivalent = "\u{1b}"

        copyButton.target = self
        copyButton.action = #selector(handleCopy)

        resendButton.target = self
        resendButton.action = #selector(handleResend)
        resendButton.keyEquivalent = "\r"
        resendButton.bezelColor = .controlAccentColor

        let buttonRow = NSStackView(views: [dismissButton, copyButton, resendButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10

        let stack = NSStackView(views: [headerLabel, scroll, statusLabel, buttonRow])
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
                headerLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
                scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
                scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 210),
                statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }
    }

    func setBusyState(_ text: String) {
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = text
        resendButton.isEnabled = false
        copyButton.isEnabled = false
    }

    func setErrorState(_ text: String) {
        statusLabel.textColor = .systemOrange
        statusLabel.stringValue = text
        resendButton.isEnabled = true
        copyButton.isEnabled = true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onDismiss()
        return false
    }

    @objc private func handleDismiss() { onDismiss() }
    @objc private func handleCopy() { onCopy() }
    @objc private func handleResend() { onResend() }
}
