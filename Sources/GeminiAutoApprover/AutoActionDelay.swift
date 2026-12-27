import AppKit
import Foundation

private final class DelayCancellationBox {
    var isCancelled = false
}

final class DelayedActionHandle {
    fileprivate weak var timer: Timer?
    fileprivate let box: DelayCancellationBox
    fileprivate let token: String
    fileprivate weak var controller: AutoActionDelayController?

    var isCancelled: Bool { box.isCancelled }

    fileprivate init(token: String, box: DelayCancellationBox, controller: AutoActionDelayController) {
        self.token = token
        self.box = box
        self.controller = controller
    }

    func cancel() {
        guard !box.isCancelled else { return }
        box.isCancelled = true
        timer?.invalidate()
        timer = nil
        controller?.cancelCountdown(token: token)
    }
}

final class AutoActionDelayController {
    struct Preset: Equatable {
        let seconds: TimeInterval
        private let enTitle: String
        private let zhTitle: String

        var title: String { tr(enTitle, zhTitle) }

        init(seconds: TimeInterval, enTitle: String, zhTitle: String) {
            self.seconds = seconds
            self.enTitle = enTitle
            self.zhTitle = zhTitle
        }
    }

    static let delayPreferenceKey = "GeminiAutoApprove.unifiedActionDelaySeconds"
    static let showHUDPreferenceKey = "GeminiAutoApprove.showActionDelayCountdownHUD"
    static let maxDelaySeconds: TimeInterval = 60.0

    static let presets: [Preset] = [
        Preset(seconds: 0.0, enTitle: "0s (No Delay · Instant)", zhTitle: "0 秒（无延迟 · 极速响应）"),
        Preset(seconds: 1.0, enTitle: "1s", zhTitle: "1 秒"),
        Preset(seconds: 1.5, enTitle: "1.5s", zhTitle: "1.5 秒"),
        Preset(seconds: 2.0, enTitle: "2s (Fast Demo Pace)", zhTitle: "2 秒（快节奏演示）"),
        Preset(seconds: 3.0, enTitle: "3s (Recommended for Recording)", zhTitle: "3 秒（推荐录屏讲解）"),
        Preset(seconds: 5.0, enTitle: "5s (Voiceover Pace)", zhTitle: "5 秒（从容口播讲解）"),
        Preset(seconds: 8.0, enTitle: "8s", zhTitle: "8 秒"),
        Preset(seconds: 10.0, enTitle: "10s", zhTitle: "10 秒"),
    ]

    private let defaults: UserDefaults?
    private let headlessMode: Bool
    private(set) var delaySeconds: TimeInterval
    private(set) var showCountdownHUD: Bool

    private var hudPanel: ActionDelayCountdownPanel?
    private var hudTimer: Timer?
    private var activeHUDToken: String?
    private var activeHUDDeadline: Date?
    private var activeHUDTotal: TimeInterval = 0
    private var activeHUDTitle: String = ""
    private var activeHUDDetail: String = ""
    private var languageObserver: NSObjectProtocol?

    var onChanged: (() -> Void)?

    init(
        defaults: UserDefaults? = .standard,
        initialDelaySeconds: TimeInterval? = nil,
        headlessMode: Bool = false
    ) {
        self.defaults = defaults
        self.headlessMode = headlessMode
        if let initialDelaySeconds {
            self.delaySeconds = Self.normalizeSeconds(initialDelaySeconds)
        } else if let defaults, defaults.object(forKey: Self.delayPreferenceKey) != nil {
            self.delaySeconds = Self.normalizeSeconds(defaults.double(forKey: Self.delayPreferenceKey))
        } else {
            self.delaySeconds = 0.0
        }

        if let defaults, defaults.object(forKey: Self.showHUDPreferenceKey) != nil {
            self.showCountdownHUD = defaults.bool(forKey: Self.showHUDPreferenceKey)
        } else {
            self.showCountdownHUD = true
        }

        if !headlessMode {
            self.languageObserver = NotificationCenter.default.addObserver(
                forName: L10n.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                if let deadline = self.activeHUDDeadline {
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining > 0.04 {
                        self.renderHUDFrame(remaining: remaining)
                    }
                }
            }
        }
    }

    deinit {
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
        }
    }

    static func normalizeSeconds(_ raw: TimeInterval) -> TimeInterval {
        guard raw.isFinite else { return 0.0 }
        let clamped = min(maxDelaySeconds, max(0.0, raw))
        let rounded = (clamped * 10.0).rounded() / 10.0
        return rounded < 0.05 ? 0.0 : rounded
    }

    static func formatSeconds(_ value: TimeInterval) -> String {
        let normalized = normalizeSeconds(value)
        let tenths = Int((normalized * 10.0).rounded())
        if tenths % 10 == 0 {
            return "\(tenths / 10)"
        }
        return String(format: "%.1f", Double(tenths) / 10.0)
    }

    static func parseCustomInput(_ raw: String) -> TimeInterval? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["seconds", "second", "secs", "sec", "秒钟", "秒", "s"] {
            if cleaned.hasSuffix(suffix) {
                cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        guard !cleaned.isEmpty, let value = Double(cleaned), value.isFinite else {
            return nil
        }
        guard value >= 0.0, value <= maxDelaySeconds else {
            return nil
        }
        return normalizeSeconds(value)
    }

    var isDelayActive: Bool {
        delaySeconds > 0
    }

    var menuSummaryTitle: String {
        if delaySeconds <= 0 {
            return tr(
                "Auto-Action Delay · 0s (Instant)",
                "自动操作统一延迟 · 0 秒（极速无延迟）"
            )
        }
        let sec = Self.formatSeconds(delaySeconds)
        return tr(
            "Auto-Action Delay · \(sec)s (Recording Mode)",
            "自动操作统一延迟 · \(sec) 秒（录屏讲解）"
        )
    }

    var statusBadge: String? {
        guard delaySeconds > 0 else { return nil }
        let sec = Self.formatSeconds(delaySeconds)
        return tr("⏱Delay \(sec)s", "⏱延迟 \(sec)s")
    }

    func matchesPreset(_ presetSeconds: TimeInterval) -> Bool {
        abs(delaySeconds - Self.normalizeSeconds(presetSeconds)) < 0.02
    }

    func isCustomValueSelected() -> Bool {
        !Self.presets.contains(where: { matchesPreset($0.seconds) })
    }

    func setDelaySeconds(_ newValue: TimeInterval) {
        let normalized = Self.normalizeSeconds(newValue)
        let changed = abs(normalized - delaySeconds) >= 0.02
        delaySeconds = normalized
        defaults?.set(normalized, forKey: Self.delayPreferenceKey)
        if normalized <= 0 {
            cancelAllCountdowns()
        }
        if changed, !headlessMode {
            if normalized <= 0 {
                log(tr(
                    "Set unified auto-action delay to 0s (instant response restored)",
                    "已将自动操作统一延迟设为 0 秒（恢复极速无延迟响应）"
                ))
            } else {
                let sec = Self.formatSeconds(normalized)
                log(tr(
                    "Set unified auto-action delay to \(sec)s (screen-recording mode)",
                    "已将所有自动操作统一延迟设为 \(sec) 秒（录屏讲解模式）"
                ))
            }
        }
        onChanged?()
    }

    func toggleShowCountdownHUD() {
        showCountdownHUD.toggle()
        defaults?.set(showCountdownHUD, forKey: Self.showHUDPreferenceKey)
        if !showCountdownHUD {
            cancelAllCountdowns()
        }
        if !headlessMode {
            log(showCountdownHUD
                ? tr("Enabled top countdown HUD during auto-action delay", "已开启自动操作延迟期间的顶部倒计时悬浮提示")
                : tr("Disabled top countdown HUD during auto-action delay", "已关闭自动操作延迟期间的顶部倒计时悬浮提示")
            )
        }
        onChanged?()
    }

    func promptForCustomDelay() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = tr(
            "Set Unified Auto-Action Delay (Recording / Demo)",
            "设置自动操作统一延迟（录屏讲解）"
        )
        alert.informativeText = tr(
            "Enter the wait time in seconds before any automatic action fires (card approval, sidebar red-flag/blue-dot switching, trailing \"Yes\" clicks, URL/command echo-back, and local script execution & feedback). Range: 0–60s (supports one decimal place, e.g. 1.5 or 2.5):",
            "输入所有自动操作（确认卡片点击、侧栏红旗/蓝点切换与切回、末尾「是 / Yes」确认、网址/口令原样回发、本机脚本自动执行与结果回送）触发前的统一等待秒数（0 ~ 60 秒，支持一位小数如 1.5、2.5）："
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: tr("OK", "确定"))
        alert.addButton(withTitle: tr("Cancel", "取消"))

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        input.stringValue = Self.formatSeconds(delaySeconds)
        input.placeholderString = tr("e.g. 3 or 2.5", "例如：3 或 2.5")
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        guard let parsed = Self.parseCustomInput(input.stringValue) else {
            let err = NSAlert()
            err.messageText = tr("Invalid Delay Value", "无效的延迟秒数")
            err.informativeText = tr(
                "Please enter a number between 0 and 60 (for example: 0, 1.5, 3, or 5).",
                "请输入 0 到 60 之间的数字（例如 0、1.5、3、5）。"
            )
            err.alertStyle = .warning
            err.runModal()
            return
        }
        setDelaySeconds(parsed)
    }

    /// Schedules a callback after `max(minimumFloor, delaySeconds)` on `RunLoop.main` (`.common` mode).
    /// Dynamically responds if the user lowers `delaySeconds` (e.g. to 0s) while waiting.
    @discardableResult
    func scheduleDelayedAction(
        token: String,
        minimumFloor: TimeInterval = 0.0,
        actionTitle: String,
        detail: String = "",
        action: @escaping () -> Void
    ) -> DelayedActionHandle? {
        let configured = delaySeconds
        let initialWait = max(minimumFloor, configured)
        guard initialWait > 0.005 else {
            cancelCountdown(token: token)
            action()
            return nil
        }

        let started = Date()
        if configured > 0 {
            beginCountdown(token: token, duration: configured, actionTitle: actionTitle, detail: detail)
        }

        let box = DelayCancellationBox()
        let handle = DelayedActionHandle(token: token, box: box, controller: self)
        let interval = min(0.05, initialWait)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] t in
            guard !box.isCancelled else {
                t.invalidate()
                return
            }
            let currentConfigured = self?.delaySeconds ?? 0
            let effectiveTarget = max(minimumFloor, currentConfigured)
            if Date().timeIntervalSince(started) >= effectiveTarget - 0.005 {
                box.isCancelled = true
                t.invalidate()
                self?.cancelCountdown(token: token)
                action()
            }
        }
        handle.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        return handle
    }

    /// Suspends the current async `@MainActor` task for `delaySeconds` before an automatic action,
    /// updating the countdown HUD and waking early if `delaySeconds` is lowered or the task is cancelled.
    @MainActor
    func waitBeforeAutoAction(
        token: String,
        actionTitle: String,
        detail: String = ""
    ) async -> Bool {
        let configured = delaySeconds
        guard configured > 0.005 else {
            return !Task.isCancelled
        }
        let started = Date()
        beginCountdown(token: token, duration: configured, actionTitle: actionTitle, detail: detail)
        defer { cancelCountdown(token: token) }

        while !Task.isCancelled {
            let effectiveTarget = delaySeconds
            let remaining = effectiveTarget - Date().timeIntervalSince(started)
            if remaining <= 0.01 {
                break
            }
            let step = min(0.1, remaining)
            try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
        }
        return !Task.isCancelled
    }

    func beginCountdown(
        token: String,
        duration: TimeInterval,
        actionTitle: String,
        detail: String = ""
    ) {
        guard !headlessMode, showCountdownHUD, duration > 0.15 else {
            cancelCountdown(token: token)
            return
        }
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.beginCountdown(token: token, duration: duration, actionTitle: actionTitle, detail: detail)
            }
            return
        }

        hudTimer?.invalidate()
        hudTimer = nil

        activeHUDToken = token
        activeHUDTotal = duration
        activeHUDDeadline = Date().addingTimeInterval(duration)
        activeHUDTitle = actionTitle
        activeHUDDetail = detail

        let panel = hudPanel ?? ActionDelayCountdownPanel()
        hudPanel = panel
        renderHUDFrame(remaining: duration)
        panel.showIfNeeded()

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] t in
            guard let self, let deadline = self.activeHUDDeadline else {
                t.invalidate()
                return
            }
            let currentConfigured = self.delaySeconds
            if !self.showCountdownHUD || currentConfigured <= 0 {
                self.cancelAllCountdowns()
                return
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.04 {
                self.cancelAllCountdowns()
                return
            }
            self.renderHUDFrame(remaining: remaining)
        }
        hudTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func cancelCountdown(token: String) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.cancelCountdown(token: token)
            }
            return
        }
        guard activeHUDToken == token else { return }
        cancelAllCountdowns()
    }

    func cancelAllCountdowns() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.cancelAllCountdowns()
            }
            return
        }
        hudTimer?.invalidate()
        hudTimer = nil
        activeHUDToken = nil
        activeHUDDeadline = nil
        hudPanel?.hideAnimated()
    }

    private func renderHUDFrame(remaining: TimeInterval) {
        guard let hudPanel else { return }
        let clamped = max(0.1, remaining)
        let remText = String(format: "%.1f", clamped)
        let title = tr(
            "⏱ In \(remText)s: \(activeHUDTitle)",
            "⏱ \(remText) 秒后\(activeHUDTitle)"
        )
        let totalLabel = Self.formatSeconds(activeHUDTotal)
        let subtitle: String
        if activeHUDDetail.isEmpty {
            subtitle = tr(
                "AutoGemini · Unified Action Delay (\(totalLabel)s)",
                "AutoGemini · 录屏讲解统一延迟（\(totalLabel) 秒）"
            )
        } else {
            subtitle = tr(
                "\(activeHUDDetail) · Unified Delay \(totalLabel)s",
                "\(activeHUDDetail) · 统一延迟 \(totalLabel)s"
            )
        }
        let progress = activeHUDTotal > 0 ? CGFloat(max(0.0, min(1.0, remaining / activeHUDTotal))) : 0
        hudPanel.update(title: title, subtitle: subtitle, remainingRatio: progress)
    }
}

private final class ActionDelayCountdownPanel: NSPanel {
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")
    private let progressTrack = NSView()
    private let progressFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?
    private let panelWidth: CGFloat = 430
    private let panelHeight: CGFloat = 72
    private var isShowing = false

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor

        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: "timer", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 21, weight: .semibold)
            iconView.image = img.withSymbolConfiguration(config)
        }
        iconView.contentTintColor = .systemOrange
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        titleField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail

        subtitleField.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.lineBreakMode = .byTruncatingTail

        progressTrack.wantsLayer = true
        progressTrack.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
        progressTrack.layer?.cornerRadius = 2
        progressTrack.translatesAutoresizingMaskIntoConstraints = false

        progressFill.wantsLayer = true
        progressFill.layer?.backgroundColor = NSColor.systemOrange.cgColor
        progressFill.layer?.cornerRadius = 2
        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.addSubview(progressFill)

        let trackWidth: CGFloat = panelWidth - 70
        let widthConstraint = progressFill.widthAnchor.constraint(equalToConstant: trackWidth)
        self.fillWidthConstraint = widthConstraint

        NSLayoutConstraint.activate([
            progressTrack.heightAnchor.constraint(equalToConstant: 4),
            progressTrack.widthAnchor.constraint(equalToConstant: trackWidth),
            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
            widthConstraint,
        ])

        let textStack = NSStackView(views: [titleField, subtitleField, progressTrack])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 4

        let row = NSStackView(views: [iconView, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: effect.topAnchor, constant: 11),
            row.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -11),
        ])
        contentView = effect
    }

    func update(title: String, subtitle: String, remainingRatio: CGFloat) {
        titleField.stringValue = title
        subtitleField.stringValue = subtitle
        let fullWidth = panelWidth - 70
        fillWidthConstraint?.constant = max(4, fullWidth * remainingRatio)
    }

    func showIfNeeded() {
        positionAtTopCenter()
        guard !isShowing else { return }
        isShowing = true
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            animator().alphaValue = 1
        }
    }

    func hideAnimated() {
        guard isShowing else {
            orderOut(nil)
            return
        }
        isShowing = false
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, !self.isShowing else { return }
            self.orderOut(nil)
        })
    }

    private func positionAtTopCenter() {
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let origin = NSPoint(
                x: visible.midX - frame.width / 2,
                y: visible.maxY - frame.height - 12
            )
            setFrameOrigin(origin)
        }
    }
}
