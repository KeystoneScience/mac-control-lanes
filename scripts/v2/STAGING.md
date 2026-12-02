# Live staging verification

Run `scripts/v2/live-staging-test.sh` after building on macOS. Pass a marked
build directory as a positional argument (default: `out/dev`). It checks the
bundle signatures and manifest before executing binaries. The summary separates
PASS, SKIP and FAIL; any FAIL exits nonzero. No release keys are needed.

- **Native:** runs the packaged executable self-tests and `lanesctl doctor
  --json` in disposable state. A missing running broker or optional Chrome
  extension is an expected doctor warning. The VM helper checks the live VZ
  capability flag; this does not create or boot a guest.
- **Chrome:** automatically runs with the installed Google Chrome 158+;
  `--chrome` makes a missing installation a failure and `--no-chrome` disables
  it. A private headless process uses a new profile and a CDP pipe (no discovery,
  listening debugger, or personal tabs). The check queries the real full AX tree,
  types a name, checks a box, clicks Save and validates the loopback server's
  POST. This is a direct CDP transport test, not broker browser-lane coverage.
- **Desktop:** `--desktop` opts in to a temporary accessory broker and background
  TextEdit window. The client/socket and pairing files belong to this run;
  broker filesystem writes are confined to the temporary directory. `status`
  checks the broker's passive grants. Missing grants, non-active session, or
  an existing TextEdit process cause SKIP before opening a document. This check
  never requests TCC, launches System Settings, sends Apple Events, or uses the
  clipboard or foreground input. Only the uniquely marked scratch editor is
  edited and closed through MCP. If identity, autosave, or closure cannot be
  proven, the script reports FAIL, retains the scratch path for inspection, and
  does not issue a global close or quit.
