# pebble-fake

A fast stand-in for the Pebble `pb` CLI, for other projects' tests. Real `pb` is a node script that
costs about a second per call; `pb` here is one stdlib-only Python file (no venv, no dependencies,
about 20 ms a call) that reads and writes `.pebble/issues.jsonl` in the real pb's event format, so
the two work on the same folder interchangeably.

## Covers

`init [--force]`, `create <title> [-t -p -d]`, `update <id> [--status --title --description --priority]`,
`claim`, `close [--reason --comment]`, `comments add [--] <id> <text>`,
`list --flat [--status --all --limit -v]` (including the `_meta` wrapper real pb adds when a list is
cut off), `show`, `ready`. Same JSON on stdout, errors as JSON on stderr with exit 1, implicit init in
the cwd when no `.pebble` exists above it, id prefix from the folder name, partial id matching,
single id per call.

## Does not cover

Everything else: `dep`, `delete`, `reopen`, `search`, `graph`, `history`, parents/epics,
blockers, the tree view of `list` (no `--flat`), `-P`. Unsupported commands or flags, and
unsupported events in an `issues.jsonl`, fail loudly: `pb-fake: unsupported ...` on stderr, exit 2.
It never pretends to succeed. If your tests need more, add it here and extend `test_contract.py`.

## Using it from another project

Point your code at this file instead of `pb`, in test setup only:

- If your code takes a pb path from an env var (magic-todo: `MAGICTODO_PB`), set it to
  `<life>/devtools/pebble-fake/pb`.
- Otherwise put a folder containing a file named `pb` first on `PATH` for the tests:
  `mkdir bin && ln -s <life>/devtools/pebble-fake/pb bin/pb && PATH=$PWD/bin:$PATH pytest`.
- Keep one test that still runs the real `pb` end to end (see magic-todo `tests/test_pebble_real.py`).
  Production code must keep using the real pb.

## Contract check

Runs one long sequence of commands (and error cases) through real pb and this one in temp folders
and requires identical output (ids and timestamps normalised) and identical `issues.jsonl` events,
plus cross-use (each reads what the other wrote). Skips if real pb is not installed
(`REAL_PB=/path/to/pb` to choose one). Takes about 35 s, nearly all of it real pb:

    cd <life>/devtools/pebble-fake && python3 -m pytest -q test_contract.py

Run it after upgrading pb, and after changing the stand-in.
