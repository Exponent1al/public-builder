# public-builder

Builds the owners' private projects on GitHub's hosted runners (macOS, Linux, Windows, x64 and ARM). Source never
lives here and no build output reaches these logs: each run prints one line (`PASS|FAIL exit=N log=stored t=Ns`), the
full log and any outputs are sealed to the owners' key and stored privately, and `scrub-logs` then deletes the run's
log. Runs are dispatched by allowed owners only (`vars.PB_ALLOWED_ACTORS`); there are no PR triggers, artifacts or
caches. The store is reached through GitHub OIDC with a role that can only write; there is no stored storage key.
A dispatch with `release` on hands the project's recipe `PB_RELEASE=1`: it builds what ships, at its shipping profile,
instead of its faster CI build. A dispatch with a `mode` (a-z, 0-9, `-`) hands the recipe `PB_MODE=<mode>`: a
project's own extra job, such as a long test, chosen by the recipe; the run's title ends in the mode. Without one the
recipe runs its default build, exactly as before.

The owner side is MicroHydra's `microci` plugin (`ci_run`, `ci_smoke`, `ci_status`, `ci_log`).
