# Contributing to Mac Control Lanes

All changes go through pull requests and are reviewed by a human before merge. Agents never merge PRs.

## Workflow

1. **Branch off `main`:**

   ```sh
   git checkout main
   git pull --ff-only
   git checkout -b fix/short-description
   ```

2. **Make your change and add a test:**
   - Add or update a GUI-free unit test under `tests/` covering the bug or behavior change.
   - Never commit personal data (emails, profile numbers, hostnames, usernames, local paths) or tokens/credentials.

3. **Verify locally:**

   ```sh
   ./python.sh -m unittest discover -s tests -v
   ./python.sh tests/ssh-mcp-client-selftest.py
   ./doctor.sh
   ```

4. **Open a pull request:**

   ```sh
   git push -u origin HEAD
   gh pr create --fill
   ```

5. **Wait for human review:**
   - Wait for CI (`GUI-free tests`) to pass and for a human reviewer to approve and merge.
   - Once merged to `main`, installed Macs pick up the update on their next auto-update run (or immediately via `~/.local/share/mac-control-lanes/current/update.sh`).
