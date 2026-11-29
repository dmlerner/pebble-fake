#!/usr/bin/env python3
"""pb-fake: a fast, stdlib-only stand-in for the Pebble `pb` CLI, for tests.

Reads and writes .pebble/issues.jsonl in the same event format as the real pb, so the two can
work on the same folder. Real pb is a node script and costs about a second per call; this
costs about 20 ms. Covers: init, create, update, claim, close, list, show, ready, comments add.
Anything else (other subcommands, flags, parents, dependencies, reopen/delete events in the
file) fails loudly with "pb-fake: unsupported ...", exit 2; it never pretends to succeed.
See README.md. Contract check against the real pb: test_contract.py.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import random
import re
import string
import sys
from pathlib import Path

STATUSES = ("open", "in_progress", "blocked", "closed")
KNOWN_CREATE = {"title", "type", "priority", "description"}
KNOWN_UPDATE = {"status", "priority", "title", "description"}


class Fail(Exception):
    def __init__(self, msg, code=1, plain=False):
        super().__init__(msg)
        self.code, self.plain = code, plain


def unsupported(what):
    return Fail(f"pb-fake: unsupported {what} (this is a stand-in; use the real pb)", 2, plain=True)


def now() -> str:
    t = dt.datetime.now(dt.timezone.utc)
    return t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"


def out(obj, pretty=False):
    print(json.dumps(obj, indent=2) if pretty else json.dumps(obj, separators=(",", ":")))


# --- the .pebble folder ------------------------------------------------------------------

def find_pebble(start: Path) -> Path | None:
    for d in (start, *start.parents):
        if (d / ".pebble").is_dir():
            return d / ".pebble"
    return None


def prefix_for(folder: Path) -> str:
    return (re.sub(r"[^A-Za-z0-9]", "", folder.name).upper() + "XXXX")[:4]


def init_dir(folder: Path) -> Path:
    p = folder / ".pebble"
    p.mkdir(exist_ok=True)
    cfg = p / "config.json"
    cfg.write_text(json.dumps({"prefix": prefix_for(folder), "version": "0.1.0",
                               "useMainTreePebble": True}, indent=2) + "\n")
    (p / "issues.jsonl").touch()
    return p


def pebble_dir() -> Path:
    """The nearest .pebble above the cwd; created in the cwd when there is none (as real pb does)."""
    cwd = Path.cwd()
    return find_pebble(cwd) or init_dir(cwd)


def read_events(p: Path) -> list[dict]:
    evs = []
    for n, line in enumerate((p / "issues.jsonl").read_text().splitlines(), 1):
        if line.strip():
            try:
                evs.append(json.loads(line))
            except ValueError:
                raise Fail(f"pb-fake: issues.jsonl line {n} is not JSON", 2, plain=True)
    return evs


def append_event(p: Path, ev: dict) -> None:
    with open(p / "issues.jsonl", "a") as f:
        f.write(json.dumps(ev, separators=(",", ":")) + "\n")


def fold(events: list[dict]) -> dict[str, dict]:
    issues: dict[str, dict] = {}
    for ev in events:
        t, iid, ts, data = ev.get("type"), ev.get("issueId"), ev.get("timestamp"), ev.get("data") or {}
        if t == "create":
            extra = set(data) - KNOWN_CREATE
            if extra:
                raise unsupported(f"create fields {sorted(extra)} in issues.jsonl")
            issues[iid] = {"id": iid, "title": data["title"], "type": data.get("type", "task"),
                           "priority": data.get("priority", 2), "status": "open",
                           **({"description": data["description"]} if "description" in data else {}),
                           "blockedBy": [], "relatedTo": [], "comments": [],
                           "createdAt": ts, "updatedAt": ts, "statusChangedAt": ts}
        elif t in ("update", "comment", "close"):
            i = issues.get(iid)
            if i is None:
                raise Fail(f"pb-fake: event for unknown issue {iid}", 2, plain=True)
            if t == "update":
                extra = set(data) - KNOWN_UPDATE
                if extra:
                    raise unsupported(f"update fields {sorted(extra)} in issues.jsonl")
                i.update(data)
                if "status" in data:
                    i["statusChangedAt"] = ts
            elif t == "comment":
                i["comments"].append({"text": data["text"], "timestamp": data.get("timestamp", ts)})
            else:
                i["status"], i["statusChangedAt"] = "closed", ts
            i["updatedAt"] = ts
        else:
            raise unsupported(f"event type {t!r} in issues.jsonl")
        if iid in issues and ev.get("source"):
            issues[iid]["lastSource"] = ev["source"]
    return issues


def resolve(issues: dict, ident: str) -> str:
    if ident in issues:
        return ident
    hits = [k for k in issues if ident in k]
    if len(hits) == 1:
        return hits[0]
    raise Fail(f"Issue not found: {ident}" if not hits else f"Ambiguous ID: {ident}")


def view(i: dict, verbose=False, show=False) -> dict:
    v = dict(i)
    if verbose or show:
        v["blocking"] = []
    if show:
        v["children"], v["related"] = [], []
    return v


def newest_first(issues: dict) -> list[dict]:
    return sorted(reversed(list(issues.values())), key=lambda i: i["createdAt"], reverse=True)


# --- commands ----------------------------------------------------------------------------

def check_priority(s) -> int:
    try:
        n = int(s)
    except (TypeError, ValueError):
        n = -1
    if not 0 <= n <= 4:
        raise Fail(f"Invalid priority: {s}. Must be 0-4")
    return n


def one(ids: list[str]) -> str:
    if len(ids) != 1:
        raise unsupported("multiple ids")
    return ids[0]


def cmd_init(a):
    folder = Path.cwd()
    if (folder / ".pebble").exists() and not a.force:
        raise Fail("Already initialized")
    p = init_dir(folder)
    out({"initialized": True, "path": str(p), "configPath": str(p / "config.json"),
         "issuesPath": str(p / "issues.jsonl")})


def cmd_create(a):
    p = pebble_dir()
    if a.parent or a.blocked_by or a.blocks:
        raise unsupported("--parent/--blocked-by/--blocks")
    prio = check_priority(a.priority)
    prefix = json.loads((p / "config.json").read_text())["prefix"]
    iid = f"{prefix}-" + "".join(random.choices(string.digits + string.ascii_lowercase, k=6))
    data = {"title": a.title, "type": a.type, "priority": prio}
    if a.description is not None:
        data["description"] = a.description
    append_event(p, {"type": "create", "issueId": iid, "timestamp": now(), "data": data,
                     "source": p.parent.name})
    out({"id": iid, "success": True})


def mutate(a, kind, data, ident, pretty=False, comment=None):
    p = pebble_dir()
    issues = fold(read_events(p))
    iid = resolve(issues, ident)
    if kind == "close" and issues[iid]["status"] == "closed":
        raise Fail(f"Issue is already closed: {iid}")
    ts = now()
    if comment is not None:
        append_event(p, {"type": "comment", "issueId": iid, "timestamp": ts,
                         "data": {"text": comment, "timestamp": ts}, "source": p.parent.name})
    append_event(p, {"type": kind, "issueId": iid, "timestamp": ts, "data": data, "source": p.parent.name})
    return iid


def cmd_update(a):
    if a.parent:
        raise unsupported("--parent")
    data = {}
    if a.status is not None:
        if a.status not in STATUSES:
            raise Fail(f"Invalid status: {a.status}. Must be one of: {', '.join(STATUSES)}")
        data["status"] = a.status
    if a.priority is not None:
        data["priority"] = check_priority(a.priority)
    if a.title is not None:
        data["title"] = a.title
    if a.description is not None:
        data["description"] = a.description
    if not data:
        raise Fail("No changes specified. Use --status, --priority, --title, --description, or --parent")
    out({"id": mutate(a, "update", data, one(a.ids)), "success": True})


def cmd_close(a):
    data = {"reason": a.reason} if a.reason else {}
    out({"id": mutate(a, "close", data, one(a.ids), comment=a.comment), "success": True}, pretty=True)


def cmd_claim(a):
    ident = one(a.ids)
    p = pebble_dir()
    issues = fold(read_events(p))
    iid = resolve(issues, ident)
    if issues[iid]["status"] == "closed":
        raise Fail(f"Cannot claim closed issue: {iid}")
    if issues[iid]["status"] != "in_progress":     # real pb writes nothing for a no-op claim
        mutate(a, "update", {"status": "in_progress"}, iid)
    out({"id": iid, "success": True, "claimedIds": [] if issues[iid]["status"] == "in_progress" else [iid]},
        pretty=True)


def cmd_comments_add(a):
    iid = mutate(a, "comment", {"text": a.text, "timestamp": now()}, a.id)
    out({"id": iid, "success": True})


def cmd_list(a):
    if a.type or a.priority or a.parent:
        raise unsupported("list --type/--priority/--parent")
    if not a.flat:
        raise unsupported("list without --flat (the tree view)")
    rows = newest_first(fold(read_events(pebble_dir())))
    if a.status:
        if a.status not in STATUSES:
            raise Fail(f"Invalid status: {a.status}. Must be one of: {', '.join(STATUSES)}")
        rows = [r for r in rows if r["status"] == a.status]
    total, limit = len(rows), int(a.limit)
    if not a.all and total > limit:     # real pb wraps a truncated list with a _meta block
        out({"_meta": {"total": total, "shown": limit, "limited": True},
             "issues": [view(r, verbose=a.verbose) for r in rows[:limit]]}, pretty=True)
        return
    out([view(r, verbose=a.verbose) for r in rows], pretty=True)


def cmd_show(a):
    issues = fold(read_events(pebble_dir()))
    out(view(issues[resolve(issues, a.id)], show=True), pretty=True)


def cmd_ready(a):
    rows = [r for r in newest_first(fold(read_events(pebble_dir()))) if r["status"] != "closed"]   # no dependencies here, so nothing is blocked-by
    out([view(r) for r in rows], pretty=True)


# --- argument parsing --------------------------------------------------------------------

class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Fail(f"pb-fake: {message} (unsupported or invalid; see README)", 2, plain=True)


def build() -> argparse.ArgumentParser:
    ap = Parser(prog="pb", allow_abbrev=False)
    ap.add_argument("-P", "--pretty", action="store_true")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("-V", "--version", action="version", version="0.0.0-fake")
    sub = ap.add_subparsers(dest="cmd", required=True, parser_class=lambda **k: Parser(allow_abbrev=False, **k))
    s = sub.add_parser("init"); s.add_argument("--force", action="store_true"); s.set_defaults(fn=cmd_init)
    s = sub.add_parser("create"); s.add_argument("title")
    s.add_argument("-t", "--type", default="task"); s.add_argument("-p", "--priority", default="2")
    s.add_argument("-d", "--description")
    s.add_argument("--parent"); s.add_argument("--blocked-by"); s.add_argument("--blocks")
    s.set_defaults(fn=cmd_create)
    s = sub.add_parser("update"); s.add_argument("ids", nargs="+")
    for f in ("status", "priority", "title", "description", "parent"):
        s.add_argument(f"--{f}")
    s.set_defaults(fn=cmd_update)
    s = sub.add_parser("close"); s.add_argument("ids", nargs="+")
    s.add_argument("--reason"); s.add_argument("--comment"); s.set_defaults(fn=cmd_close)
    s = sub.add_parser("claim"); s.add_argument("ids", nargs="+"); s.set_defaults(fn=cmd_claim)
    s = sub.add_parser("list"); s.add_argument("--status"); s.add_argument("-t", "--type")
    s.add_argument("--priority"); s.add_argument("--parent")
    s.add_argument("-v", "--verbose", action="store_true"); s.add_argument("--flat", action="store_true")
    s.add_argument("--limit", default="30"); s.add_argument("--all", action="store_true")
    s.set_defaults(fn=cmd_list)
    s = sub.add_parser("show"); s.add_argument("id"); s.set_defaults(fn=cmd_show)
    s = sub.add_parser("ready"); s.set_defaults(fn=cmd_ready)
    c = sub.add_parser("comments").add_subparsers(dest="sub", required=True,
                                                   parser_class=lambda **k: Parser(allow_abbrev=False, **k))
    s = c.add_parser("add"); s.add_argument("id"); s.add_argument("text"); s.set_defaults(fn=cmd_comments_add)
    return ap


def main(argv=None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    try:
        if argv and argv[0] in ("--help", "-h"):
            print(__doc__)
            return 0
        args = build().parse_args(argv)
        if args.pretty:
            raise unsupported("-P/--pretty")
        args.fn(args)
        return 0
    except Fail as e:
        if e.plain:
            print(str(e), file=sys.stderr)
        else:
            print(json.dumps({"error": str(e)}, separators=(",", ":")), file=sys.stderr)
        return e.code


if __name__ == "__main__":
    sys.exit(main())
