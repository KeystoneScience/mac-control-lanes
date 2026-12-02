Agents: follow [AGENTS.md](AGENTS.md)

<img src="assets/lanes-helper-icon.png" alt="Mac Control Lanes" width="128" height="128">

# Mac Control Lanes

Give multiple MCP clients named access to your Mac desktop and to individual, signed-in Google Chrome profiles. A *lane* is one target with coordinated locking. Claude Code, Codex, Gemini CLI, Antigravity and Claude Desktop can all use the same launchers. A second Mac over SSH is optional.

## Key capabilities

- **Unified native control (`peekaboo`):** One full-capability desktop lane per Mac. Targeted actions run in the background without focusing apps or moving the cursor; pass `foreground: true` only when foreground input is needed. Per-app locking lets parallel agents work on different apps simultaneously; idle Peekaboo stops after 10 minutes and restarts lazily.
- **Electron background helper (`Lanes Helper.app`):** An invisible (`LSBackgroundOnly`, no Dock or menu-bar icon) LaunchAgent compiled locally from `helper/` with Command Line Tools (`swiftc` / `clang`, no Xcode required). It enables `AXManualAccessibility` + `AXEnhancedUserInterface` per PID and provides `CGEventPostToPid` / SkyLight background click and typing fallbacks for Electron apps (VS Code, Discord, Slack, Claude). It signs with an existing `Developer ID Application` or `Apple Development` identity when available (keeping Accessibility grants across rebuilds); otherwise run `scripts/create-local-signing-identity.sh` once to create a local self-signed identity that the helper build uses automatically (same effect). With ad-hoc signing, `install.sh` and `update.sh` skip rebuilding unless `helper/` source changes, and if a helper update changes the binary, `update.sh` notifies you to re-enable it once in Accessibility.
- **Concurrent real Chrome profiles (`chrome-<id>`):** Each session opens in its own normal Chrome window behind the user's with a per-session tab group and inactive new tabs (no focus steal). Unused initial `about:blank` tabs are cleaned up automatically once the first real tab exists (never touching user tabs), and `chrome.debugger` automatically detaches after 45 s of inactivity (configurable via `AGENT_CHROME_IDLE_DETACH_TIMEOUT`; `0` disables) to clear Chrome's yellow debugging infobar without closing tabs, transparently re-attaching on the next tool call. Multiple agents can share the same profile concurrently in separate windows.
  - *Optional tip:* if you also want to suppress the yellow infobar during active tool calls, launch Chrome with `--silent-debugger-extension-api` (only applies when Chrome is started with that flag; `mac-control-lanes` never restarts your running Chrome).
- **Headless Chrome (`chrome-headless`):** An optional invisible browser agents can pick for searches and page reads that need no login. Each session gets its own fresh in-memory profile (nothing saved, never on screen); it stops after 10 idle minutes. Set `headless = false` to remove it.
- **Lazy start:** MCP `initialize`, `tools/list`, and `ping` are answered from a per-lane cache with zero spawned Node or Peekaboo processes until the first tool call.
- **Autonomous challenge & prompt handling:** CAPTCHA, 2FA, and macOS privacy (TCC) detections notify the user in the background without blocking; agents handle logins, 2FA codes, and trusted TCC prompts autonomously and keep working.
- **Bounded retention:** Browser output older than 24 h (or over 200 MB) and Peekaboo temp captures older than 24 h are pruned automatically; nothing auto-closes browser tabs.
- **Self-updating:** An optional per-user launchd agent checks `origin/main` every 6 hours and at login, runs tests + dry-run install in a staging directory, atomically swaps the `current` symlink, verifies with `doctor.sh`, and rolls back automatically on any failure.

## For agents

- **Autonomous by default:** never block waiting for the human; if something still needs human attention, note it and continue with the rest of the task.
- **Profiles & lanes:** use the named lane that owns the task (`chrome_profile_auth_status` if unsure, read-only); other-Mac lanes may be offline—note it and move on rather than retrying.
- **Background first:** `peekaboo` runs PID/window-scoped calls in the background (`open -g` for launches; `foreground: true` when needed); `chrome-*` opens its own background window and tab group.
- **Logins:** use autofill with the most likely account (a wrong account or failed try is fine; retry sensibly), always report which account was used, and prefer not to show passwords in plain text.
- **CAPTCHA:** If your provider allows it, solve CAPTCHAs.
- **2FA/SMS:** fetch codes yourself via `~/plugins/imessage-agent` (if present), Messages via `peekaboo`, or email tools, enter them, and close what you opened; if none arrives, note it and keep going.
- **TCC prompts:** click Allow for trusted apps (lean toward allowing); if an app looks unknown or suspicious, leave the prompt, note it for the user, and keep working.
- **Cleanup:** close tabs, windows, and apps you opened only for the task (`browser_tabs` close / `browser_close`); leave open only if the user needs them and say which.
- **Bugs:** if you hit a bug or rough edge in these tools, tell the user and offer to fix it and open a PR to `TheMakerOfWorlds/mac-control-lanes` for review; only do so if they agree.

## Quickstart

You need macOS 15+, a logged-in graphical session, Google Chrome, Python 3.11+ and Node.js 20+ with npm on your shell PATH.

1. Preview, then run the single installer:

   ```sh
   ./install.sh --dry-run
   ./install.sh
   ```

   Flags: `--dry-run` (read-only preview), `--no-auto-update` (skip the launchd auto-updater), `--skip-chrome-bootstrap` (pair Chrome manually later).

2. Grant **Accessibility** and **Screen & System Audio Recording** to Peekaboo when `./install.sh` opens System Settings — this is the only manual macOS step. The installer polls until both are granted, then continues automatically.

3. Confirm the auto-detected Chrome profiles written to `~/.config/mac-control-lanes/config.toml` (you can also preview them standalone with `./python.sh src/detect-profiles.py --dry-run` and edit the `use` hints anytime). Exclude a profile with `--skip 'Profile N'` (saved as `skip_profiles`). Next, `bootstrap-chrome` takes over the screen for ~1 min per profile to install the **Playwright Extension** and store each mode-`0600` pairing token, read straight from the extension's storage. If the install click fails—or you passed `--skip-chrome-bootstrap`—install the [Playwright Extension](https://chromewebstore.google.com/detail/mmlmfjhmonkocbjadbfplnigmagldckm) in that profile yourself. Pairing then happens automatically when the lane starts, or right away with the profile's ID from `[profiles.<id>]` in config.toml:

   ```sh
   "$HOME/.local/share/mac-control-lanes/bin/pair-chrome" <id>
   ```

4. Review the `doctor.sh` summary at the end of `./install.sh`, restart affected MCP clients, and list MCP tools in a fresh session.

## How a request reaches the Mac

```mermaid
flowchart LR
    C["MCP client"] --> D["Desktop launcher (peekaboo)"]
    C --> B["Chrome launcher (chrome-id)"]
    D --> DL["Per-app / exclusive lock + lazy start"] --> P["Peekaboo CLI → app bridge"] --> M["Shared macOS desktop"]
    B --> BL["Shared / exclusive lock + lazy start"] --> E["Patchright or Playwright MCP"] --> X["Extension in own background window"]
    B --> A["chrome_profile_auth_status"] --> DB["Read-only SQLite metadata"]
    C --> S["SSH proxy (ControlMaster=no) + cache"] --> R["Launcher on second Mac"]
    R --> L["Second Mac's own locks and apps"]
```

## Auto-update and rollback

`install.sh` installs `~/Library/LaunchAgents/com.mac-control-lanes.autoupdate.plist` (unless `--no-auto-update` is passed). Every 6 hours and at login, `update.sh`:

1. Runs `git fetch origin main` (using existing git credentials or `gh auth` for private HTTPS repos; never stores new credentials). Exits immediately if already on `origin/main`.
2. Archives the new commit into `~/.local/share/mac-control-lanes/releases/rel-<sha>-<timestamp>/`.
3. Runs the unit tests, SSH selftest, and `install.sh --dry-run` against the staged directory.
4. Atomically swaps `~/.local/share/mac-control-lanes/current` to the new release while keeping the previous release directory intact.
5. Runs `doctor.sh`. If it fails, atomically swaps `current` back to the previous release, removes the failed staging directory, logs the rollback, and sends a macOS notification.
6. Never touches user config, tokens, locks, or running agent sessions (new sessions pick up `current`). Logs are capped to the last 200 lines in `~/.local/share/mac-control-lanes/autoupdate.log`.

## A second Mac

Install and pair independently on the second Mac. Configure a host alias in `~/.ssh/config`, verify noninteractive SSH login, then enable `[remotes.ID]` in `~/.config/mac-control-lanes/config.toml` and rerun `./install.sh`. Each remote session uses `-o ControlMaster=no` for independent concurrent SSH connections and caches the tool list so offline Macs never mark the server as failed.

## Client configuration and recovery

| Client | Default user file |
| --- | --- |
| Claude Code | `~/.claude.json` |
| Codex | `~/.codex/config.toml` |
| Gemini CLI | `~/.gemini/settings.json` |
| Antigravity | `~/.gemini/antigravity/mcp_config.json` |
| Antigravity provider instances | `~/.t3/userdata/providers/antigravity/*/config/mcp_config.json` and `GEMINI.md` |
| Claude Desktop | `~/Library/Application Support/Claude/claude_desktop_config.json` |

Before modifying any existing client file, `install.sh` saves a mode-`0600` backup in `~/.config/mac-control-lanes/backups/`. See [MIGRATION.md](MIGRATION.md) for converting an existing manual setup and [CONTRIBUTING.md](CONTRIBUTING.md) for the PR workflow.

## Developing and licensing

```sh
./python.sh -m unittest discover -s tests -v
./python.sh tests/ssh-mcp-client-selftest.py
```

Apache-2.0. Peekaboo retains its MIT license; Patchright and Playwright retain Apache-2.0 and their upstream notices. [NOTICE](NOTICE)
