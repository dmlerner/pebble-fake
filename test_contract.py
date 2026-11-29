"""Contract check: run the same commands through the real pb and pb-fake, each in its own temp
folder, and require identical output (ids and timestamps normalised) and identical
.pebble/issues.jsonl events. Skips when the real pb is not installed.

    python3 -m pytest test_contract.py      (from this folder; any python with pytest)

REAL_PB=/path/to/pb picks a different real pb. Cross-use is checked too: events written by one
are read back by the other.
"""
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

FAKE = str(Path(__file__).resolve().parent / "pb")
REAL = os.environ.get("REAL_PB") or shutil.which("pb") or next(
    iter(sorted((Path.home() / ".nvm/versions/node").glob("v*/bin/pb"))[::-1]), None)

pytestmark = pytest.mark.skipif(not REAL or not Path(REAL).exists(), reason="real pb is not installed")

TS = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z")


def run(exe, cwd, *args):
    env = {**os.environ, "PATH": f"{Path(exe).parent}:{os.environ['PATH']}"}
    p = subprocess.run([exe, *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=60)
    def parse(text):
        try:
            return json.loads(text) if text.strip() else None
        except ValueError:
            return text
    # Success is JSON on stdout, errors are JSON on stderr: both are part of the contract.
    return p.returncode, parse(p.stdout) if p.returncode == 0 else parse(p.stderr)


def norm(x, ids):
    """Ids -> i0, i1 ... in order of first appearance; timestamps -> <ts>; ids' prefix dropped."""
    s = json.dumps(x, sort_keys=True)
    for m in re.findall(r"[A-Z0-9]{4}-[0-9a-z]{6}", s):
        ids.setdefault(m, f"i{len(ids)}")
    for k, v in ids.items():
        s = s.replace(k, v)
    s = TS.sub("<ts>", s)
    return json.loads(s)


def script(exe, cwd):
    """The sequence; returns every command's (exit code, output)."""
    res = []
    r = lambda *a: res.append((a, run(exe, cwd, *a))) or res[-1][1]
    r("list", "--all", "--flat")                                  # implicit init, empty
    a = r("create", "Ask Alex: tea?", "--description", "Recommended default: tea.", "--priority", "1")[1]["id"]
    b = r("create", "Build it")[1]["id"]
    c = r("create", "Half done", "-d", "x")[1]["id"]
    d = r("create", "Finished")[1]["id"]
    r("claim", c)
    r("claim", c)
    r("update", a, "--status", "blocked")
    r("update", b, "--title", "Build the thing", "--description", "Read **plan**.", "--priority", "0")
    r("comments", "add", "--", a, "-- looks odd")
    r("close", d, "--comment", "all done")
    r("close", d, "--reason", "r")
    r("claim", d)                                                  # error: closed
    r("update", a)                                                 # error: nothing to change
    r("update", a, "--status", "bogus")                            # error
    r("update", a, "--priority", "9")                              # error
    r("show", "NOPE-zzzzzz")                                       # error
    r("show", a)
    r("show", c)
    for st in ("open", "in_progress", "blocked", "closed"):
        r("list", "--status", st, "--all", "--flat", "-v")
    r("list", "--all", "--flat")
    r("list", "--flat", "--limit", "2")
    r("ready")
    r("update", d, "--status", "open")                             # reopens
    r("show", d)
    return res


def events(cwd):
    out = []
    for line in (cwd / ".pebble/issues.jsonl").read_text().splitlines():
        e = json.loads(line)
        e["data"].pop("timestamp", None)
        e.pop("timestamp")
        out.append(e)
    return out


def test_same_output_and_same_file(tmp_path):
    outs, evs = [], []
    for name, exe in (("real", REAL), ("fake", FAKE)):
        d = tmp_path / name / "proj"
        d.mkdir(parents=True)
        outs.append(script(exe, d))
        evs.append(events(d))
        cfg = json.loads((d / ".pebble/config.json").read_text())
        assert cfg == {"prefix": "PROJ", "version": cfg["version"], "useMainTreePebble": True}
    ids_r, ids_f = {}, {}
    for (args, (rc_r, o_r)), (_, (rc_f, o_f)) in zip(*outs):
        assert rc_r == rc_f, f"pb {' '.join(args)}: exit {rc_r} vs {rc_f}: {o_r} / {o_f}"
        assert norm(o_r, ids_r) == norm(o_f, ids_f), f"pb {' '.join(args)}"
    assert norm(evs[0], ids_r) == norm(evs[1], ids_f)


def test_each_reads_what_the_other_wrote(tmp_path):
    """Create with one, change with the other: both views of the folder agree."""
    d = tmp_path / "proj"
    d.mkdir()
    a = run(FAKE, d, "create", "Made by fake", "-d", "d")[1]["id"]
    run(REAL, d, "comments", "add", "--", a, "from real")
    run(FAKE, d, "update", a, "--status", "blocked")
    b = run(REAL, d, "create", "Made by real")[1]["id"]
    run(FAKE, d, "claim", b)
    for args in (("list", "--all", "--flat", "-v"), ("show", a), ("show", b)):
        rc_r, o_r = run(REAL, d, *args)
        rc_f, o_f = run(FAKE, d, *args)
        assert rc_r == rc_f == 0 and o_r == o_f, args


def test_unsupported_things_fail_loudly(tmp_path):
    d = tmp_path / "proj"
    d.mkdir()
    for args in (("dep", "add", "a", "b"), ("create", "x", "--parent", "P-1"), ("list", "--all"),
                 ("create", "x", "--nonsense"), ("graph",)):
        p = subprocess.run([FAKE, *args], cwd=d, capture_output=True, text=True)
        assert p.returncode != 0 and "pb-fake" in p.stderr, args
