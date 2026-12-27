# Project check

Run `bash tests/run.sh` from the repository root. Tests must use a private
temporary folder here, clean it up and contact only the loopback stand-in.

Keep one executable Python file, standard library only, Python 3.9 or newer.
Derive help, environment names and User-Agent from `NAME`. Keep personal
details, private addresses and machine paths out of this public project.
Avoid dashes as punctuation. Leave publication to the owner.

Options override the environment. Require a model. Read keys only from a
file or the environment. Never print them or pass them on command lines.
Use direct requests without proxies or redirects. Require HTTPS for keys
except on `127.0.0.1`, `localhost` and `::1`. Help and estimates work offline.

Keep the project read-only. Disable Git hooks, filters and file monitoring.
Preserve file exclusions, part sizing, code echo, retries and time limits.
Check at most four packets of 6,000 characters each. Require an exact
substring of at least 12 characters on one line in the part. Ask for one
decision on verified notes and print at most three findings.

Preserve terminal control filtering, output wording and JSON coverage.
Keep progress and plain errors on stderr. Exit 0 for complete, 3 for
incomplete, 2 for usage and 1 when the check cannot run.
