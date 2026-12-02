# Configure native browser lanes

The native host reads `browser-lanes.json` from its private broker state directory on startup. The file must be a regular file owned by the broker user, with mode `0600`, inside the `0700` directory. It is optional: without it desktop use still works and browser sessions return `setup_required`. No profile is inferred from a lane name or from whichever Chrome window is active.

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
