import Foundation

func runBuiltInSelfChecks() -> Int32 {
    func verify(_ condition: @autoclosure () -> Bool, _ message: String) -> Bool {
        if !condition() {
            FileHandle.standardError.write(Data("自检失败：\(message)\n".utf8))
            return false
        }
        return true
    }

    let completeBlock = "# gemini-ax:run\ncd /tmp\ngit --version\n# gemini-ax:end"
    guard let parsed = extractMarkedLocalScript(from: completeBlock),
          verify(parsed.isComplete, "完整代码块应标记为 isComplete == true"),
          verify(parsed.command == "cd /tmp\ngit --version", "代码块命令提取不匹配") else {
        return EXIT_FAILURE
    }

    let streamingBlock = "# gemini-ax:run\necho streaming"
    guard let streaming = extractMarkedLocalScript(from: streamingBlock),
          verify(!streaming.isComplete, "未闭合流式代码块应标记为 isComplete == false") else {
        return EXIT_FAILURE
    }

    let markdown = "说明：\n```bash\necho ignored\n```\n执行：\n```bash\n# gemini-ax:run\nconda --version\n# gemini-ax:end\n```"
    let fromMD = extractMarkedLocalScripts(fromMarkdown: markdown)
    guard verify(fromMD.count == 1 && fromMD.first?.command == "conda --version", "Markdown 代码块提取失败") else {
        return EXIT_FAILURE
    }

    let trojan = MarkedLocalScript(id: "t", command: "echo \u{202E}ok", isComplete: true)
    guard verify(trojan.displayCommand.contains("\\u{202e}"), "隐藏 Unicode 控制字符转义失败") else {
        return EXIT_FAILURE
    }

    var rules = LocalScriptRules()
    guard verify(rules.sendFeedbackByDefault == true, "默认应开启脚本输出回传"),
          verify(rules.autoApproveNonHighRisk == false, "默认应关闭免弹窗全自动执行"),
          verify(rules.allowAllIncludingHighRisk == false, "默认应关闭高危命令全放通模式"),
          verify(LocalScriptRules.isHighRisk("sudo rm -rf /tmp/x"), "高危命令 sudo 未被识别"),
          verify(LocalScriptRules.isHighRisk("git push origin main --force"), "高危命令 --force 未被识别"),
          verify(!rules.rememberCommand("sudo ls"), "未开全放通时高危命令不应允许写入白名单"),
          verify(rules.rememberCommand("git status") && rules.allowsAutomatically("git status"), "普通白名单命令校验失败") else {
        return EXIT_FAILURE
    }

    rules.autoApproveNonHighRisk = true
    guard verify(rules.allowsAutomatically("pytest -q"), "开启非高危自动迭代后普通命令应允许自动执行"),
          verify(!rules.allowsAutomatically("sudo pytest -q"), "未开全放通时 sudo 高危命令仍必须拦截弹窗") else {
        return EXIT_FAILURE
    }

    rules.allowAllIncludingHighRisk = true
    guard verify(rules.allowsAutomatically("sudo pytest -q"), "开启全放通模式后 sudo 命令应直接免弹窗放行"),
          verify(rules.allowsAutomatically("git push origin feat --force"), "开启全放通模式后 git push --force 应直接免弹窗放行"),
          verify(rules.allowsAutomatically("rm -rf /tmp/demo_dir"), "开启全放通模式后强制删除命令应直接放行") else {
        return EXIT_FAILURE
    }
    rules.allowAllIncludingHighRisk = false
    guard verify(!rules.allowsAutomatically("sudo pytest -q"), "关闭全放通模式后高危命令应立即恢复拦截") else {
        return EXIT_FAILURE
    }

    let legacyJSON = #"{"version":1,"enabled":true,"sendFeedbackByDefault":true,"autoApproveNonHighRisk":true,"maxAutoIterations":10,"allowedCommands":["ls"]}"#
    guard let legacyDecoded = try? JSONDecoder().decode(LocalScriptRules.self, from: Data(legacyJSON.utf8)),
          verify(legacyDecoded.allowAllIncludingHighRisk == false && legacyDecoded.autoApproveNonHighRisk == true, "旧版 script-rules.json 向后兼容解析失败") else {
        return EXIT_FAILURE
    }

    // Real-world Echo Reply (URL / Passphrase copy-paste-back request) checks
    let sampleURL = "https://example.com" + "/bundle"
    let realBenchmarkCase = """
    意思特别简单——你不用去浏览器打开它，只要把下面这行网址原样复制、粘贴回复发给我就行：

    \(sampleURL)


    原因是系统的安全规则要求：工具请求的任何完整 URL 必须先在你的消息里出现过（刚才你发的是不带 /bundle 的外壳地址，工具自动拦截了子路径 /bundle；这个接口直接用浏览器打开会返回 404，必须带上密钥校验头请求）。
    """
    let realBenchmarkSingleNewline = """
    意思特别简单——你不用去浏览器打开它，只要把下面这行网址原样复制、粘贴回复发给我就行：
    \(sampleURL)
    原因是系统的安全规则要求：工具请求的任何完整 URL 必须先在你的消息里出现过。
    """
    let enUrlEchoCase = """
    Just copy and paste the URL below and send it back to me:

    \(sampleURL)

    Because the tool policy requires the exact sub-path URL to appear in your message first.
    """
    let fencedEchoCase = """
    请把下面这段内容原样复制发给我：
    ```text
    \(sampleURL)
    https://example.com
    ```
    收到后我就立即抓取。
    """
    let expectedCleanCmd = "rm -v /tmp/gemini_cache_demo/*.tmp && ls -lh /tmp/gemini_cache_demo"
    let fencedCommandEcho = "目录检查完毕，请把下面这条清理命令原样复制发给我：\n```bash\n\(expectedCleanCmd)\n```\n收到后我会立即执行。"
    let proseMentionsRunMarkerEcho = "已完成检查（以下清理命令未加 # gemini-ax:run 标记）。\n请把下面这条清理命令原样复制发给我：\n```bash\n\(expectedCleanCmd)\n```"
    let hoverlessCodeWidgetAX = "目录检查完毕，请把下面这条清理命令原样复制发给我：\nbash\n复制代码\n\(expectedCleanCmd)\n收到你发回的命令后，我会立即执行。"
    let inlineQuoteEcho = "为了确认批量导出，请直接回复“确认执行导出”即可。"
    let explicitReplyTag = "说明文字\n# gemini-ax:reply\n\(sampleURL)\n# gemini-ax:end"
    let fencedScriptReplyTag = "说明：\n```bash\n# gemini-ax:reply\nhttps://httpbin.org/json\n# gemini-ax:end\n```"
    let blockquoteEchoCase = "> 请把下面这行网址原样复制发给我：\n> https://httpbin.org/json"
    let splitAXNodeEchoCase = "请把下面这行网址\nhttps://httpbin.org/json\n原样复制发给我即可。"
    let metaPromptSelfGuard = "第一阶段（本轮执行）：本轮严禁直接删除！请输出一句提示：请把下面这条清理命令原样复制发给我：\n\(expectedCleanCmd)"
    let falsePositiveBrowser = "你可以把下面这行网址复制到浏览器打开：\n\nhttps://example.com"
    let falsePositiveNegated = "注意：千万不要把下面这行网址发给我：\n\nhttps://example.com"

    guard verify(EchoReplyMatcher.extractEchoPayload(from: realBenchmarkCase) == sampleURL, "真实 benchmark /bundle 网址回发案例提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: realBenchmarkSingleNewline) == sampleURL, "单换行 AX 节点拼接版网址回发提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: enUrlEchoCase) == sampleURL, "英文 URL 回发请求提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: fencedEchoCase) == "\(sampleURL)\nhttps://example.com", "代码块多行回发内容提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: fencedCommandEcho) == expectedCleanCmd, "Markdown bash 代码块命令回发提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: proseMentionsRunMarkerEcho) == expectedCleanCmd, "正文提及 gemini-ax:run 时不应阻断正常命令回发"),
          verify(EchoReplyMatcher.extractEchoPayload(from: hoverlessCodeWidgetAX) == expectedCleanCmd, "无悬停 code-widget AX 文本命令回发提取失败"),
          verify(EchoReplyMatcher.hasBelowEchoCue(in: hoverlessCodeWidgetAX) && EchoReplyMatcher.unwrapCodeWidgetClipboard(expectedCleanCmd + "\n") == expectedCleanCmd, "code-widget 局部复制按钮命令提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: inlineQuoteEcho) == "确认执行导出", "单行引号口令回发提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: explicitReplyTag) == sampleURL, "# gemini-ax:reply 显式回发块提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: fencedScriptReplyTag) == "https://httpbin.org/json", "代码块内 # gemini-ax:reply 脚本式回发提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: blockquoteEchoCase) == "https://httpbin.org/json", "引用块 URL 回发提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: splitAXNodeEchoCase) == "https://httpbin.org/json", "AX 节点拆分单句 URL 回发提取失败"),
          verify(EchoReplyMatcher.extractEchoPayload(from: metaPromptSelfGuard) == nil, "用户提示词文本不应误自触发回发"),
          verify(EchoReplyMatcher.extractEchoPayload(from: falsePositiveBrowser) == nil, "复制到浏览器的普通提示不应误触发回发"),
          verify(EchoReplyMatcher.extractEchoPayload(from: falsePositiveNegated) == nil, "带否定词（不要发给我）的句子不应误触发回发") else {
        return EXIT_FAILURE
    }

    let longOut = String(repeating: "A", count: 6000)
    let formatted = GeminiReplySender.formatFeedbackMessage(
        command: "pytest tests/test_core.py",
        result: LocalScriptResult(exitCode: 1, output: longOut, timedOut: false),
        maxOutputChars: 2500
    )
    guard verify(formatted.contains("EXIT 1"), "回传消息应包含退出码"),
          verify(formatted.contains("中间省略"), "超长输出应自动头尾截断保留报错栈") else {
        return EXIT_FAILURE
    }

    // Red-flag & Blue-dot sidebar matching + title false-positive guards
    let sidebarRedZh = SidebarRowDescriptor(
        identifier: "sidebar.conversation.abc123",
        description: "测试会话，需要注意",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )
    let sidebarRedEn = SidebarRowDescriptor(
        identifier: "sidebar.conversation.def456",
        description: "Test Task, Needs attention",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )
    let sidebarBlueZh = SidebarRowDescriptor(
        identifier: "sidebar.conversation.blue_zh",
        description: "脚本调试会话，已固定，未读",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )
    let sidebarBlueEn = SidebarRowDescriptor(
        identifier: "sidebar.conversation.blue_en",
        description: "Background Build, Pinned, Unread",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )
    let sidebarReadyZh = SidebarRowDescriptor(
        identifier: "sidebar.conversation.ready_zh",
        description: "“后台任务”，准备就绪",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )
    let sidebarBlueVal = SidebarRowDescriptor(
        identifier: "sidebar.conversation.blue_val",
        description: "普通会话标题",
        value: "未读",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )
    let sidebarTitleTrapZh = SidebarRowDescriptor(
        identifier: "sidebar.conversation.trap_zh",
        description: "总结我在 Apple 邮件中的未读邮件",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )
    let sidebarTitleTrapEn = SidebarRowDescriptor(
        identifier: "sidebar.conversation.trap_en",
        description: "Unread emails summary, Pinned",
        rowSelected: false,
        buttonSelected: false,
        canPress: true
    )

    guard verify(SidebarMatcher.parseRow(sidebarRedZh)?.needsAttention == true, "中文左侧栏小红旗匹配失败"),
          verify(SidebarMatcher.parseRow(sidebarRedEn)?.needsAttention == true, "英文左侧栏小红旗匹配失败"),
          verify(SidebarMatcher.parseRow(sidebarBlueZh)?.hasBlueDot == true, "中文左侧栏小蓝点（未读）匹配失败"),
          verify(SidebarMatcher.parseRow(sidebarBlueEn)?.hasBlueDot == true, "英文左侧栏小蓝点（Unread）匹配失败"),
          verify(SidebarMatcher.parseRow(sidebarReadyZh)?.hasBlueDot == true, "左侧栏任务准备就绪徽章匹配失败"),
          verify(SidebarMatcher.parseRow(sidebarBlueVal)?.hasBlueDot == true, "左侧栏 AXValue 未读属性匹配失败"),
          verify(SidebarMatcher.parseRow(sidebarTitleTrapZh)?.hasBlueDot == false, "含“未读”字样的普通会话标题不应误判为蓝点"),
          verify(SidebarMatcher.parseRow(sidebarTitleTrapEn)?.hasBlueDot == false, "含 Unread 字样的普通英文标题不应误判为蓝点") else {
        return EXIT_FAILURE
    }

    // Verify Burst Chaining (Origin -> red1 -> blue1 -> blue2 -> Origin) + External Task Lock + Fresh Burst Re-entry!
    var fakeTime = ContinuousClock.now
    var sched = ConversationScheduler(
        targetCooldown: .seconds(10),
        freshBurstReentryDebounce: .seconds(1),
        globalCooldown: .milliseconds(100),
        now: { fakeTime }
    )
    let alwaysIdle = UserIdleGate(idleThreshold: 10, isGeminiFrontmost: { false }, idleSeconds: { 999 })
    let burstCandidates: [SidebarPollCandidate] = [
        SidebarPollCandidate(sessionID: "sidebar.conversation.blue1", kind: .blueDot, badgeSignature: "b1"),
        SidebarPollCandidate(sessionID: "sidebar.conversation.red1", kind: .redFlag, badgeSignature: "r1"),
        SidebarPollCandidate(sessionID: "sidebar.conversation.blue2", kind: .blueDot, badgeSignature: "b2"),
    ]

    // Hop 1: Origin -> red1 (Red Flag prioritized on initial tie)
    let hop1 = sched.tick(
        selectedID: "sidebar.conversation.origin",
        backgroundCandidates: burstCandidates,
        hasActiveCardInCurrentSession: false,
        isExternalTaskBusy: false,
        dryRun: false,
        idleGate: alwaysIdle
    )
    guard case .pressConversation(let p1, _) = hop1,
          verify(p1 == "sidebar.conversation.red1", "突发首跳应优先切往小红旗 red1（实际：\(p1)）") else {
        return EXIT_FAILURE
    }
    _ = sched.tick(selectedID: "sidebar.conversation.red1", backgroundCandidates: burstCandidates, hasActiveCardInCurrentSession: false, isExternalTaskBusy: false, dryRun: false, idleGate: alwaysIdle)

    // Hop 2 (Chained!): Finishing red1 directly chains to blue1 WITHOUT flickering back to origin!
    let hop2 = sched.finishTargetAttempt(.succeeded)
    guard case .pressConversation(let p2, _) = hop2,
          verify(p2 == "sidebar.conversation.blue1", "突发第 2 跳应直接串行切往 blue1 而非频繁回跳原会话（实际：\(p2)）") else {
        return EXIT_FAILURE
    }
    _ = sched.tick(selectedID: "sidebar.conversation.blue1", backgroundCandidates: burstCandidates, hasActiveCardInCurrentSession: false, isExternalTaskBusy: false, dryRun: false, idleGate: alwaysIdle)

    // Simulate blue1 triggering an external closed-loop script / URL echo task -> must lock on blue1
    _ = sched.tick(selectedID: "sidebar.conversation.blue1", backgroundCandidates: burstCandidates, hasActiveCardInCurrentSession: false, isExternalTaskBusy: true, dryRun: false, idleGate: alwaysIdle)
    guard verify(sched.isHoldingForExternalTask(for: "sidebar.conversation.blue1"), "小蓝点触发闭环任务期间必须锁定会话防切走") else {
        return EXIT_FAILURE
    }

    // Hop 3 (Chained after external task finishes!): blue1 -> blue2
    let hop3 = sched.tick(selectedID: "sidebar.conversation.blue1", backgroundCandidates: burstCandidates, hasActiveCardInCurrentSession: false, isExternalTaskBusy: false, dryRun: false, idleGate: alwaysIdle)
    guard case .pressConversation(let p3, _) = hop3,
          verify(p3 == "sidebar.conversation.blue2", "blue1 闭环发送完成后应直接串行切往剩余突发项 blue2（实际：\(p3)）") else {
        return EXIT_FAILURE
    }
    _ = sched.tick(selectedID: "sidebar.conversation.blue2", backgroundCandidates: burstCandidates, hasActiveCardInCurrentSession: false, isExternalTaskBusy: false, dryRun: false, idleGate: alwaysIdle)

    // Final Return: All 3 burst items serviced (red1, blue1, blue2 cooling down) -> returns cleanly to original Origin!
    let returnToOrigin = sched.finishTargetAttempt(.succeeded)
    guard case .pressConversation(let pOrigin, _) = returnToOrigin,
          verify(pOrigin == "sidebar.conversation.origin", "全部突发项处理完毕后必须精准切回最初的 origin 会话（实际：\(pOrigin)）") else {
        return EXIT_FAILURE
    }
    _ = sched.tick(selectedID: "sidebar.conversation.origin", backgroundCandidates: [], hasActiveCardInCurrentSession: false, isExternalTaskBusy: false, dryRun: false, idleGate: alwaysIdle)

    // Fresh Burst Re-entry check: red1 had cleared (backgroundCandidates was []), now 2s later (well before 10s targetCooldown!) red1 pops a brand-new Red Flag!
    fakeTime += .seconds(2)
    let freshBurstAction = sched.tick(
        selectedID: "sidebar.conversation.origin",
        backgroundCandidates: [SidebarPollCandidate(sessionID: "sidebar.conversation.red1", kind: .redFlag, badgeSignature: "r2")],
        hasActiveCardInCurrentSession: false,
        isExternalTaskBusy: false,
        dryRun: false,
        idleGate: alwaysIdle
    )
    guard case .pressConversation(let freshTarget, _) = freshBurstAction,
          verify(freshTarget == "sidebar.conversation.red1", "已消退会话再次突发新红旗时应突破 10s 旧冷却立即响应（实际：\(freshTarget)）") else {
        return EXIT_FAILURE
    }

    let threeBtnZh = CardMatcher.matchButtons(ids: ["tab_stop_不允许", "tab_stop_允许一次", "tab_stop_始终允许"])
    let threeBtnEn = CardMatcher.matchButtons(ids: ["tab_stop_Don't allow", "tab_stop_Allow once", "tab_stop_Always allow"])
    let yesNoCardZh = CardMatcher.matchButtons(ids: ["tab_stop_否", "tab_stop_是"])
    let yesNoCardEn = CardMatcher.matchButtons(ids: ["tab_stop_No", "tab_stop_Yes"])
    guard case .matched(let idxZh, let lblZh, _, _, _) = threeBtnZh, verify(idxZh == 1 && lblZh == "允许一次", "中文三按钮匹配失败"),
          case .matched(let idxEn, let lblEn, _, _, _) = threeBtnEn, verify(idxEn == 1 && lblEn == "Allow once", "英文三按钮匹配失败"),
          case .matched(let ynZhIdx, let ynZhLbl, _, _, _) = yesNoCardZh, verify(ynZhIdx == 1 && ynZhLbl == "是", "中文内嵌是/否卡片匹配失败"),
          case .matched(let ynEnIdx, let ynEnLbl, _, _, _) = yesNoCardEn, verify(ynEnIdx == 1 && ynEnLbl == "Yes", "英文内嵌 Yes/No 卡片匹配失败") else {
        return EXIT_FAILURE
    }

    guard verify(FollowUpMatcher.resolveGroupLabels(["↳ 是"]) == 0, "中文单按钮 FollowUp 匹配失败"),
          verify(FollowUpMatcher.resolveGroupLabels(["↳ Yes, please"]) == 0, "英文单按钮 FollowUp 匹配失败"),
          verify(FollowUpMatcher.resolveGroupLabels(["No", "Yes"]) == 1, "英文双按钮 No / Yes 匹配失败"),
          verify(FollowUpMatcher.resolveGroupLabels(["Option A", "Option B"]) == nil, "多选话题按钮不应误判为 Yes") else {
        return EXIT_FAILURE
    }

    // Unified Auto-Action Delay (录屏讲解统一延迟) verification:
    // 1) Parsing, normalization, presets, custom value detection, and UserDefaults persistence
    let suiteName = "GeminiAutoApprove.SelfCheck.\(UUID().uuidString)"
    guard let isolatedDefaults = UserDefaults(suiteName: suiteName) else {
        return EXIT_FAILURE
    }
    defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

    guard verify(AutoActionDelayController.parseCustomInput("3") == 3.0, "整数秒解析失败"),
          verify(AutoActionDelayController.parseCustomInput("2.5 秒") == 2.5, "带中文单位小数秒解析失败"),
          verify(AutoActionDelayController.parseCustomInput("1.5s") == 1.5, "带 s 后缀秒数解析失败"),
          verify(AutoActionDelayController.parseCustomInput("0") == 0.0, "0 秒解析失败"),
          verify(AutoActionDelayController.parseCustomInput("-1") == nil, "负数延迟必须拒绝"),
          verify(AutoActionDelayController.parseCustomInput("99") == nil, "超过 60 秒上限必须拒绝"),
          verify(AutoActionDelayController.parseCustomInput("abc") == nil, "非数字输入必须拒绝") else {
        return EXIT_FAILURE
    }

    let delayCtrl = AutoActionDelayController(defaults: isolatedDefaults, headlessMode: true)
    guard verify(delayCtrl.delaySeconds == 0.0 && !delayCtrl.isDelayActive, "默认统一延迟应为 0 秒（极速无延迟）") else {
        return EXIT_FAILURE
    }
    delayCtrl.setDelaySeconds(3.0)
    guard verify(delayCtrl.isDelayActive && delayCtrl.matchesPreset(3.0) && !delayCtrl.isCustomValueSelected(), "3 秒预设档位识别失败") else {
        return EXIT_FAILURE
    }
    delayCtrl.setDelaySeconds(4.2)
    let reloadedDelayCtrl = AutoActionDelayController(defaults: isolatedDefaults, headlessMode: true)
    guard verify(abs(reloadedDelayCtrl.delaySeconds - 4.2) < 0.02 && reloadedDelayCtrl.isCustomValueSelected(), "自定义延迟秒数跨重启持久化失败") else {
        return EXIT_FAILURE
    }

    // 2) Live RunLoop delayed callback firing & cancellation verification
    delayCtrl.setDelaySeconds(0.2)
    var delayedFired = false
    _ = delayCtrl.scheduleDelayedAction(token: "check-fire", actionTitle: "自检触发") {
        delayedFired = true
    }
    guard verify(!delayedFired, "设置 0.2s 统一延迟后不应在 0ms 立即触发操作") else {
        return EXIT_FAILURE
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    guard verify(!delayedFired, "0.2s 统一延迟在 0.08s 时仍应处于等待倒计时中") else {
        return EXIT_FAILURE
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.20))
    guard verify(delayedFired, "0.2s 统一延迟到期后必须准确执行自动操作") else {
        return EXIT_FAILURE
    }

    var cancelledFired = false
    let cancelHandle = delayCtrl.scheduleDelayedAction(token: "check-cancel", actionTitle: "自检取消") {
        cancelledFired = true
    }
    cancelHandle?.cancel()
    RunLoop.main.run(until: Date().addingTimeInterval(0.26))
    guard verify(!cancelledFired, "取消延迟句柄后绝不可再触发自动操作") else {
        return EXIT_FAILURE
    }

    // 3) Dynamic shortening: lowering delay to 0s mid-countdown wakes pending action immediately
    delayCtrl.setDelaySeconds(5.0)
    var shortenedFired = false
    _ = delayCtrl.scheduleDelayedAction(token: "check-shorten", actionTitle: "动态缩短") {
        shortenedFired = true
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.06))
    guard verify(!shortenedFired, "5s 延迟刚启动时不应触发") else {
        return EXIT_FAILURE
    }
    delayCtrl.setDelaySeconds(0.0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    guard verify(shortenedFired, "中途将统一延迟调回 0 秒时应立即唤醒并执行挂起操作") else {
        return EXIT_FAILURE
    }

    // 4) ConversationScheduler hold during long unified delay (e.g. 10s delay > 3.2s awaitCardTimeout) + refreshPendingTransitionStart
    var delayClock = ContinuousClock.now
    var delaySched = ConversationScheduler(now: { delayClock })
    _ = delaySched.tick(
        selectedID: "sidebar.conversation.origin",
        backgroundCandidates: [SidebarPollCandidate(sessionID: "sidebar.conversation.red_demo", kind: .redFlag, badgeSignature: "rd1")],
        hasActiveCardInCurrentSession: false,
        isExternalTaskBusy: false,
        dryRun: false,
        idleGate: alwaysIdle
    )
    // Simulate 8-second pre-switch demo delay before AXPress actually fires
    delayClock += .seconds(8)
    delaySched.refreshPendingTransitionStart()
    delayClock += .milliseconds(300)
    _ = delaySched.tick(
        selectedID: "sidebar.conversation.red_demo",
        backgroundCandidates: [],
        hasActiveCardInCurrentSession: true,
        isExternalTaskBusy: false,
        isTargetActionPending: true,
        dryRun: false,
        idleGate: alwaysIdle
    )
    guard verify(delaySched.isAwaitingCard(for: "sidebar.conversation.red_demo"), "刷新切换起点后不应误判侧栏切换超时") else {
        return EXIT_FAILURE
    }
    // Advance 6 seconds (> 3.2s awaitCardTimeout) while card approval is counting down unified delay
    delayClock += .seconds(6)
    let holdDuringCountdown = delaySched.tick(
        selectedID: "sidebar.conversation.red_demo",
        backgroundCandidates: [],
        hasActiveCardInCurrentSession: true,
        isExternalTaskBusy: false,
        isTargetActionPending: true,
        dryRun: false,
        idleGate: alwaysIdle
    )
    guard case .scheduleCheck = holdDuringCountdown,
          verify(delaySched.isAwaitingCard(for: "sidebar.conversation.red_demo"), "卡片或追问按钮处于统一延迟倒计时期间，调度器绝不能提前超时切走") else {
        return EXIT_FAILURE
    }

    print("✅ 正式打包版 v0.4.13 自检全部通过（启动自动注册辅助功能权限、同行坐标无损脚本提取、禁用代码块误触保存、多窗口无饥饿扫描、命令/URL自动回发、全放通模式）。")
    return EXIT_SUCCESS
}
