# Mac Control Lanes

Give multiple MCP clients named access to your Mac desktop and to individual, signed-in Google Chrome profiles. A *lane* is one target with coordinated locking. Claude Code, Codex, Gemini CLI, Antigravity and Claude Desktop can all use the same launchers. A second Mac over SSH is optional.

## Key capabilities

- **Unified native control (`peekaboo`):** One full-capability desktop lane per Mac. Targeted actions run in the background without focusing apps or moving the cursor; pass `foreground: true` only when foreground input is needed. Per-app locking lets parallel agents work on different apps simultaneously; idle Peekaboo stops after 10 minutes and restarts lazily.
- **Concurrent real Chrome profiles (`chrome-<id>`):** Each session opens in its own normal Chrome window behind the user's with a per-session tab group and inactive new tabs (no focus steal). Multiple agents can share the same profile concurrently in separate windows.
- **Lazy start:** MCP `initialize`, `tools/list`, and `ping` are answered from a per-lane cache with zero spawned Node or Peekaboo processes until the first tool call.
- **Automatic CAPTCHA/2FA handoff:** Challenges detected on navigate/snapshot send a macOS notification and instruct the agent to wait with `browser_wait_for` (up to 10 min) rather than bypassing them.
- **Bounded retention:** Browser output older than 24 h (or over 200 MB) and Peekaboo temp captures older than 24 h are pruned automatically; nothing auto-closes browser tabs.
- **Self-updating:** An optional per-user launchd agent checks `origin/main` every 6 hours and at login, runs tests + dry-run install in a staging directory, atomically swaps the `current` symlink, verifies with `doctor.sh`, and rolls back automatically on any failure.

## Quickstart

You need macOS 15+, a logged-in graphical session, Google Chrome, Python 3.11+ and Node.js 20+ with npm on your shell PATH.

1. Create your private config once:

   ```sh
   mkdir -p -m 700 ~/.config/mac-control-lanes
   cp -n config.example.toml ~/.config/mac-control-lanes/config.toml
   ```

2. In each Chrome profile you want to share, open `chrome://version` and copy the final directory name from **Profile Path** into a `[profiles.ID]` table in `~/.config/mac-control-lanes/config.toml`.

3. Preview target files, then install:

   ```sh
   ./install.sh --dry-run
   ./install.sh
   ```

   Pass `--no-auto-update` to skip installing the launchd auto-update agent. Installation verifies SHA-256 pins for Peekaboo 4.9.10 (CLI and app), installs SHA-512-locked npm packages with lifecycle scripts disabled, applies the background relay patch, stages the release under `~/.local/share/mac-control-lanes/releases/` with an atomic `current` symlink, backs up every modified client config with mode `0600`, and registers the lanes.

4. Open the installed Peekaboo app and grant **Accessibility** and **Screen & System Audio Recording** in **System Settings → Privacy & Security**, then quit and reopen it:

   ```sh
   open "$HOME/.local/share/mac-control-lanes/peekaboo-4.9.10/Peekaboo.app"
   "$HOME/.local/share/mac-control-lanes/peekaboo-4.9.10/peekaboo" bridge status
   "$HOME/.local/share/mac-control-lanes/peekaboo-4.9.10/peekaboo" permissions status --all-sources
   ```

5. Install the **Playwright Extension** in each configured Chrome profile and pair it via the hidden terminal prompt:

   ```text
   chrome-extension://mmlmfjhmonkocbjadbfplnigmagldckm/status.html
   ```

   ```sh
   "$HOME/.local/share/mac-control-lanes/bin/pair-chrome" main
   ```

6. Run `./doctor.sh`, restart affected clients, and list MCP tools in a fresh session. The example registers `peekaboo` and `chrome-main`.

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
