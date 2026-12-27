# AutoGemini

[中文](README.md) | English

A native Swift macOS menu bar automation assistant for **Google Gemini Desktop** (`com.google.GeminiMacOS`) on Apple Silicon Macs—enabling unattended end-to-end workflows with permission card auto-approval, reply-end `Yes / No` auto-clicking, background sidebar round-robin polling, verbatim URL/command echo-back, closed-loop `# gemini-ax:run` local script debugging, and full **English / 中文** UI localization.

> **Current Version**: `v0.4.14` (Build `41`) · macOS 13+ (Apple Silicon)
>
> **Upstream Attribution**: Evolved and extended from [OwenLinZero/GeminiAutoApprove](https://github.com/OwenLinZero/GeminiAutoApprove) under the MIT License.

---

## Key Features

### 1. Native English & Chinese UI Localization (Live Switching)
- Automatically follows your macOS system language on first launch (`English` or `简体中文`), with instant live switching anytime under **Language / 语言** in the menu bar (`Follow System`, `English`, `简体中文`)—updating menu items, review panels, countdown HUDs, toasts, alerts, script feedback headers, and activity logs in real time without restarting.
- Regardless of which UI language you choose for AutoGemini, its Accessibility matchers always recognize **both English and Chinese** Google Gemini Desktop interfaces seamlessly.

### 2. Event-Driven Permission Card Auto-Approval
- Driven by macOS Accessibility (`AXObserver`) notifications with double-read verification before every click.
- Supports English and Chinese 2-button cards (`Allow / Deny / Cancel`, `Continue / Stop`, `允许 / 取消 / 拒绝`, `继续 / 停止`) as well as 3-button MCP authorization cards (strictly clicking **Allow once** / `允许一次` and never permanently allowlisting tools).
- Toggle anytime via the menu bar or `⌃⇧⌘A`, with timed sessions (15m / 1h / 6h / 12h / 24h / Always On) and multi-window concurrency deduplication.

### 3. Automatic Reply-End `↳ Yes / No` Follow-Up Clicking
- Automatically clicks affirmative follow-up chips or inline binary confirmations (`↳ Yes`, `Yes, please`, `Confirm`, `↳ 是`, `确认`, etc.) at the end of Gemini responses, guarded by a configurable per-session streak limit (default 10) and loop protection.

### 4. Multi-Conversation Background Sidebar Polling (Red Flags & Blue Dots)
- Independently toggle background polling for sidebar **Red Flags (`Needs Attention`)** and **Blue Dots (`Unread / Ready`)**.
- Automatically switches to waiting conversations when idle or in the background (zero foreground interruption while you type or click), chains bursts across multiple sessions, and returns to your original conversation once done.

### 5. Verbatim URL / Command Echo-Back
- When Gemini asks you to copy and send back a sub-path URL, passphrase, or two-phase review command (without hovering over the message), automatically extracts the exact payload and sends it back.
- Includes built-in **draft protection**: if your composer already contains unsent text, it copies the payload to your clipboard instead of overwriting your draft.

### 6. `# gemini-ax:run` Local Script Runner & Closed-Loop Debugging
- Detects `# gemini-ax:run` ... `# gemini-ax:end` code blocks across all open Gemini windows using visual-line Y-coordinate reassembly (preserving exact syntax-highlighted lines without clicking code-widget download/save buttons).
- **Automated Debug Loop**: Executes low/medium-risk scripts in `/bin/zsh` and automatically posts `stdout` / `stderr` + exit code back to the originating Gemini session so Gemini can fix failing tests and re-verify autonomously.
- **High-Risk Guardrail & `⚡ Full Passthrough Mode`**: Dangerous patterns (`sudo`, destructive `rm -rf`, `git reset --hard`, `git push --force`, `chmod -R 777`, `curl ... | bash`) trigger a native orange review panel by default. You can also opt into **`⚡ Full Passthrough Mode`** (with configurable or unlimited iteration caps) for trusted sandbox runs.

### 7. Unified Configurable Auto-Action Delay & Countdown HUD
- Configure a global delay (`0s`–`60s`, preset or custom) shared across all automated actions, paired with a non-activating, click-through top-center countdown HUD—ideal for screen recordings, demos, or human-in-the-loop oversight.

---

## Quick Install & Build

**Requirements**: Apple Silicon Mac, macOS 13+, Google Gemini Desktop, and Xcode Command Line Tools (Swift 5.9+).

```bash
git clone https://github.com/Alvin-AIChip/AutoGemini.git
cd AutoGemini
./install_and_start.command
```

You can also double-click **`install_and_start.command`** in Finder to build the Release bundle, sign and install it into `/Applications/AutoGemini.app`, and launch it automatically.

### Granting Accessibility Permission

1. On first launch, macOS displays a system prompt—click **Open System Settings** (or navigate to **System Settings → Privacy & Security → Accessibility**).
2. Enable the toggle next to **AutoGemini** (if not listed, click `+` and add `/Applications/AutoGemini.app`).
3. Press `⌃⇧⌘A` to start monitoring, or `⌃⇧⌘M` to open the control menu at the cursor.

### Build, Test & CLI Language Flag

```bash
swift test
./scripts/build_app.sh
.build/AutoGemini.app/Contents/MacOS/GeminiAutoApprover --check --lang en
```

For read-only observation (no clicks, no replies, no script execution) or forcing a specific UI/log language from the terminal:

```bash
swift run GeminiAutoApprover --dry-run --lang en
```

---

## Security & Privacy

- Runs 100% locally with zero network telemetry.
- Local activity logs are stored at `~/Library/Logs/GeminiAutoApprover/activity.log` (accessible from the menu bar).
- Automated approval and `⚡ Full Passthrough Mode` execute actions without manual confirmation—evaluate risk carefully and disable Full Passthrough Mode when not needed.

## License

Released under the [MIT License](LICENSE).
