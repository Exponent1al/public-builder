# public-builder

Builds the owners' private projects on GitHub's hosted runners. Source never lives here and no
build output reaches these logs: each run prints one line (`PASS|FAIL exit=N log=stored`); the
full log, and any outputs, are encrypted to the owners' key and stored in a private R2 bucket.
`scrub-logs` then deletes the run's logs too. Runs are dispatched by allowed owners only
(`vars.PB_ALLOWED_ACTORS`); there are no PR triggers, artifacts or caches.

## One-time setup (owner)
1. `python tools/pb.py keygen` - makes `~/.config/public-builder/log-key.pem` (back it up privately).
2. Create a private R2 bucket and an R2 API token (Object Read & Write, that bucket only), then
   `python tools/pb.py r2-setup` - writes `~/.config/public-builder/r2.json` and the 4 `PB_R2_*` secrets.

## Add a project
1. In the private repo: `.public-builder/config.json` (`alias`, `os`, `gate` = local compile/lint
   commands) and `.public-builder/<macos|linux|windows>.sh` (the build; put shippable files in `$PB_OUT`).
2. For each private repo the build needs: an ed25519 key added as a **read-only** deploy key.
3. Secret `PB_<ALIAS>_SOURCES`: one line per repo, the one to build first:
   `owner/repo <base64 of the private key>`.

## Use
- `python <this repo>/tools/pb.py run [--os macos-15]` from the private checkout: runs the local gate,
  refuses if it fails or HEAD is not pushed, dispatches, waits.
- `python tools/pb.py log <ALIAS> <run_id> [--outputs DIR]` - fetch + decrypt the log (and outputs).
