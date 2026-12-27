# AutoGemini

中文 | [English](README.en.md)

面向 Apple 芯片 Mac 的原生 Swift 菜单栏自动化助手，为 **Google Gemini Desktop**（`com.google.GeminiMacOS`）提供无人值守全自动闭环能力：自动审批待确认授权卡片、自动点击末尾「↳ 是 / Yes-No」追问确认、后台多会话红旗/蓝点轮询、安全策略拦截网址/命令自动原样回发、`# gemini-ax:run` 本机脚本闭环自动调试，以及原生 **English / 简体中文** 双语界面实时切换。

> **当前版本**：`v0.4.14`（Build `41`）· 支持 macOS 13+（Apple Silicon）
>
> **致谢**：本项目基于 [OwenLinZero/GeminiAutoApprove](https://github.com/OwenLinZero/GeminiAutoApprove)（MIT License）持续演进与扩展。

---

## 核心功能

### 1. 原生 English / 中文双语界面实时切换
- 首次启动自动跟随 macOS 系统语言（`English` 或 `简体中文`），也可随时在菜单栏 **「界面语言 / Language」** 中一键切换 `跟随系统`、`English` 或 `简体中文`——菜单项、脚本审核弹窗、顶部倒计时 HUD、右上角 Toast 通知、脚本回传头与运行日志即时切换生效，无需重启应用。
- 无论插件界面选择英文还是中文，底层无障碍匹配引擎均**同时兼容中英文版** Google Gemini Desktop 客户端。

### 2. 待确认授权卡片自动审批
- 基于 macOS Accessibility API（`AXObserver`）事件驱动，支持中英文双按钮卡片（`允许 / 取消 / 拒绝`、`Allow / Deny / Cancel`、`继续 / 停止`、`Continue / Stop`）以及中英文三按钮 MCP 授权卡片（严格仅点单次「允许一次 / `Allow once`」，绝不自动永久加白）。
- 点击前执行卡片正文、问句、控件类型与按钮标识二次校验，并内置冷却、去重与多窗口并发防冲突保护。
- 通过菜单栏或全局快捷键 `⌃⇧⌘A` 一键启停，支持 15 分钟 / 1 小时 / 6 小时 / 12 小时 / 24 小时 / 一直开启，到期自动暂停。

### 3. 自动点击末尾「↳ 是 / Yes-No」追问确认
- 当 Gemini 在回复末尾弹出建议气泡或二选一确认（如 `↳ 是`、`Yes`、`确认`）时自动点击推进流程，支持单轮连续点击上限（默认 10 次）与防死循环保护。

### 4. 多对话并发 · 左侧栏「小红旗 / 小蓝点」后台轮询
- 支持分别开关轮询左侧栏 **「小红旗（需要注意）」** 与 **「小蓝点（未读 / 准备就绪）」**，在键鼠空闲或后台无打扰条件下自动切过去完成审批/追问，连续突发任务自动串行收尾，全部完成后自动切回你原本正在看的会话。
- 前台键鼠操作时零打扰，支持自定义空闲触发阈值，异常会话采用指数退避不阻塞其他任务。

### 5. 安全策略拦截网址 / 命令「原样复制自动回发」
- 当 Gemini 因安全策略或两阶段复核流程要求你把某条 URL、口令或清理命令原样复制发回给它时，自动提取载荷并注入输入框发送（免鼠标悬停，内置草稿保护：若输入框已有未发送草稿，仅复制到剪贴板绝不覆盖）。

### 6. `# gemini-ax:run` 本机脚本接管与闭环自动调试
- 识别 Gemini 回复中以 `# gemini-ax:run` 开头、`# gemini-ax:end` 结尾的代码块（采用屏幕视觉同行坐标无损拼接，完美兼容语法高亮拆分，不触碰代码块下载按钮）。
- **低/中风险脚本自动闭环**：可开启自动放行并把 `/bin/zsh` 的 `stdout` / `stderr` 与退出码自动回传给原 Gemini 会话，实现「写代码 → 跑测试 → 自动回传报错 → 修 Bug → 复测通过」无人值守闭环。
- **高危命令安全拦截 & `⚡ 全放通模式`**：对 `sudo`、危险 `rm -rf`、`git reset --hard`、`git push --force`、`chmod -R 777`、`curl ... | bash` 等高危命令默认弹出橙色原生审核窗口；也可按需在菜单栏或弹窗中开启 **「⚡ 全放通模式（含高风险，慎用）」** 实现高危直通，支持配置连续自动轮数上限（5 / 10 / 25 / 50 / 不限）。

### 7. 全自动操作统一可调延迟 & 顶部倒计时 HUD
- 所有自动操作共享统一的「自动操作延迟」（`0s`–`60s`，支持预设与自定义秒数），触发前在屏幕顶部居中显示不抢焦、鼠标穿透的倒计时 HUD，非常适合录屏演示或在动作执行前留出人工观察窗口。

---

## 快速安装与构建

环境要求：Apple 芯片 Mac、macOS 13+、已安装 Gemini Desktop 及 Xcode Command Line Tools（Swift 5.9+）。

```bash
git clone https://github.com/Alvin-AIChip/AutoGemini.git
cd AutoGemini
./install_and_start.command
```

或直接在 Finder 中双击仓库根目录下的 **`install_and_start.command`**，脚本会自动编译 Release 包、签名安装到 `/Applications/AutoGemini.app` 并启动。

### 首次授予辅助功能权限

1. 应用首次启动时会自动弹出 macOS 系统提示，点击 **「打开系统设置」**（或手动进入 **系统设置 → 隐私与安全性 → 辅助功能**）。
2. 将列表中的 **AutoGemini** 开关打开（如列表未出现，点击左下角 `+` 添加 `/Applications/AutoGemini.app`）。
3. 授权生效后，按 `⌃⇧⌘A` 开启监听，按 `⌃⇧⌘M` 在光标处呼出完整控制菜单。

### 仅编译、自检与命令行语言切换

```bash
swift test
./scripts/build_app.sh
.build/AutoGemini.app/Contents/MacOS/GeminiAutoApprover --check --lang en
.build/AutoGemini.app/Contents/MacOS/GeminiAutoApprover --check --lang zh
```

如需只读观察模式或从终端指定语言（`--lang en|zh|system`）：

```bash
swift run GeminiAutoApprover --dry-run --lang en
```

---

## 安全与隐私说明

- 应用纯本地运行，不联网、不收集遥测数据。
- 本地运行日志默认保存在 `~/Library/Logs/GeminiAutoApprover/activity.log`，可在菜单栏点击「打开审批活动日志 / Open Approval Activity Log」查看。
- 开启自动审批或 `⚡ 全放通模式` 后，工具会按规则自动执行待确认操作或本机命令，请结合自身工作环境评估风险，演示或批处理结束后建议及时关闭全放通模式。

## 许可证

本项目基于 [MIT License](LICENSE) 开源。
