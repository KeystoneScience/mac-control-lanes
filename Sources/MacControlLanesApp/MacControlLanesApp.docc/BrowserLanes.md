# Configure native browser lanes

The native host reads `browser-lanes.json` from its private broker state directory on startup. The file must be a regular file owned by the broker user, with mode `0600`, inside the `0700` directory. It is optional: without it desktop use and explicitly configured staging workers still work; unconfigured browser sessions return `setup_required`. No profile is inferred from a lane name or from whichever Chrome window is active.

```json
{
  "profiles": {
    "work": {
      "root": "/absolute/path/to/a/dedicated/chrome-user-data-directory",
      "directory": "Default",
      "label": "Work",
      "explicitDefault": true
    }
  },
  "defaultProfile": "work",
  "workers": { "qa": { "width": 1440, "height": 900 } },
  "defaultWorker": "qa"
}
```

`chrome-work` and `profile:work` select the `work` entry. `chrome` and browser tools on `unified` require `defaultProfile`. `explicitDefault` requires independent live proof of the single Default profile and its browser context. A profile beneath a multi-profile root requires `attestedTargetID` and `approvedURL` from a trusted profile-specific share instead; an MCP-supplied target or URL is not a binding. Omit both forms of evidence to configure metadata-only access. Offline auth status examines configured profiles without connecting to Chrome.

`worker:qa` and `chrome-headless-qa` use only an isolated, supervised worker; `chrome-headless` requires `defaultWorker`. Workers launch lazily on a browser call, not at broker startup, during catalog discovery, or during the self-test. A missing or ambiguous binding never falls back to a personal browser or local desktop.

For staging, set `MCL_HEADLESS_WORKER=qa` in the **host broker's** environment before starting it. This opts into a single named private worker, without importing personal profiles. An explicit registry viewport or default wins. This native host does not parse the compatibility launcher's `config.toml`. `MCL_STATE_DIR` selects the broker's private state and socket directory; set it for both host and CLI when overriding the default.

To authorize the default `lanesctl` client, choose **Pair Local CLI (lanesctl)…** in the host menu and confirm. The broker writes `clients/lanesctl.token` (0600) inside `MCL_CONFIG_DIR` or `~/.config/mac-control-lanes`. Both processes must use the same config directory. Leave `MCL_CLIENT_ID` and `MCL_TOKEN_FILE` unset unless using a separately paired client. Pairing again invalidates the old token and its sessions; **Revoke All Paired Clients** disables the token even if someone retained the file. The socket never enrolls a caller automatically. This is a per-user credential, not isolation from other software running as your user.
