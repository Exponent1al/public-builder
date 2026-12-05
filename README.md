# public-builder

Builds the owners' private projects on GitHub's hosted runners. Source never lives here and no
build output reaches these logs: each run prints one line (PASS/FAIL + exit code); the full log
is encrypted to the owners' key and stored privately. Runs are owner-dispatched only.
