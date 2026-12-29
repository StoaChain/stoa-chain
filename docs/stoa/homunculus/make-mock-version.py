#!/usr/bin/env python3
"""
Turn `src/Chainweb/Version/Stoa.hs` into the Homunculus mocknet version.

WHY THIS EDITS `stoa` IN PLACE INSTEAD OF ADDING A NEW VERSION MODULE
---------------------------------------------------------------------
`Chainweb.Version.Registry.lookupVersionByCode` short-circuits:

    | code == _versionCode stoa = stoa      <-- hardcoded, bypasses the registry

and `ChainwebVersionCode` is part of every block header's Merkle log
(`BlockHeader/Internal.hs`, `toLog`), so it determines the block hash.

That pins us between two walls:

  * a NEW version code  -> every header in the cloned database becomes invalid,
                           and genesis no longer matches. The clone is unusable.
  * a NEW version module with the SAME code -> the short-circuit above still
                           returns the real `stoa`, so `_disablePow` is read off
                           the real version and PoW stays ON.

`prop_block_pow` resolves the version from the *header*
(`b ^. chainwebVersion . versionCheats . disablePow`), which is exactly why the
`--disable-pow` CLI flag is inert on stoa. The cheat has to be compiled into the
value that code 0x0000_000A resolves to -- i.e. into `stoa` itself.

So: same code, different name, PoW off. The code keeps the cloned database
valid; the name is the isolation; the cheat makes mining possible at all.

WHY PoW MUST GO OFF (measured, not assumed)
-------------------------------------------
Chain 0 at height 816,351 carries a target requiring ~5.07e15 hashes per block
-- about 5e10x genesis difficulty. A 16-core CPU at a generous 100 MH/s needs
~1.6 YEARS per block, on one of ten chains, and difficulty only readjusts after
120 blocks have been mined at that difficulty. "Clone the live chain and CPU-mine
it" cannot work with PoW on. With `_disablePow = True` the node uses
`Chainweb.Miner.Miners.localTest`, which sleeps a geometric delay and declares
the work solved.

THREE INDEPENDENT ISOLATION BARRIERS, as a result
-------------------------------------------------
 1. version NAME differs -> the P2P/service API path is
    /chainweb/0.0/homunculus/... so a real node 404s every request, AND
    `preInsertSingle` rejects any foreign-networkId transaction at /send and at
    mempool gossip.
 2. PoW is off  -> blocks mined here are INVALID on mainnet. Even a leaked
    block cannot be accepted by the real network.
 3. the binary cannot run mainnet at all -> `findKnownVersion "stoa"` fails
    because no version is named "stoa" any more, so the node refuses to start.
    A Homunculus image deployed to a fleet host dies immediately instead of
    diverging silently.

Checked 2026-12-09 (3.2.1) and again 2026-12-29 (the 3.3.0 tree): nothing in
src/, node/ or cwtools/ branches on the literal string "stoa". The only
comparisons are value-level (`v == stoa`), which survive a rename because they
compare the same Haskell value -- including `Compaction.hs`, which keeps Stoa's
1000-block compaction margin.

ONE OPTIONAL, DELIBERATE CONSENSUS DEVIATION: --fork CTOR=HEIGHT
----------------------------------------------------------------
Everything above keeps the mock on EXACTLY mainnet's consensus rules. A fork
that is still in the future, though, cannot be exercised on a clone at all if
the mock carries mainnet's height: the clone would have to mine tens of
thousands of blocks first. `--fork CTOR=HEIGHT` moves ONE such future fork to a
low test height just above the clone tip, so that both sides of it are
reachable in one session:

    H_test = H_clone + M        (M ~ 100-200 blocks per chain)

  * H_test > H_clone, so the whole cloned history stays below the fork and
    replays byte-identically;
  * blocks mined at or above H_test run the new rules.

The override is refused unless it is provably safe for the clone:

  * `--clone-height` (the clone's highest block on any chain) is mandatory;
  * the new height must be ABOVE the clone height;
  * the fork's CURRENT height must also be above the clone height, or still be
    a typed hole: a fork already active in the cloned history can never move,
    because moving it rewrites that history;
  * only explicit `ForkAtBlockHeight` entries (or a typed-hole height) can be
    moved -- never `ForkAtGenesis`, `ForkNever`, or a fork that is only
    defaulted by a `_ ->` wildcard;
  * the height may be written in the fork line (`ForkAtBlockHeight $
    BlockHeight 880_000`) or in a top-level binding of this file that the fork
    line names (`ForkAtBlockHeight stoaAuditFixHeight` with
    `stoaAuditFixHeight = BlockHeight _H_AUDIT`, the 3.3.0 shape since the
    verifier rule shares the height). The binding is what moves, so every use
    of the name moves with it; those uses are listed in the output. A binding
    that two forks name is refused as ambiguous;
  * every code occurrence of the fork's height token moves with it (the fork
    line and, for example, a gas-model rule keyed to the same literal height),
    so one height still drives the whole bundle. A numeric height that another
    fork shares is refused as ambiguous.

The result is printed line by line, and `--record` writes it as JSON for the
clone manifest: the mock's one deliberate deviation must be written down, not
remembered.
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path

# The version code must survive untouched. This is the load-bearing invariant:
# it is what keeps the cloned database's block headers valid.
VERSION_CODE_LINE = "    { _versionCode = ChainwebVersionCode 0x0000_000A"

# Every changed line must contain one of these (or be a fork-override line, see
# `rewrite_fork_heights`). Anything else means the file drifted and this script
# is editing something it does not understand.
ALLOWED_CHANGE_MARKERS = (
    "_versionName",
    "_disablePow",
    "_versionBootstraps",
    "unsafeHostAddressFromText",
)

# The bootstrap list's own brackets also move. Allowed only when the line is
# nothing but a bracket -- a list delimiter and nothing else.
ALLOWED_BARE_LINES = ("[", "]")

NAME_RE = re.compile(
    r'^(?P<pre>\s*,\s*_versionName\s*=\s*ChainwebVersionName\s*")stoa(?P<post>"\s*)$',
    re.MULTILINE,
)

POW_RE = re.compile(
    r"^(?P<pre>\s*\{\s*_disablePow\s*=\s*)False(?P<post>\s*)$",
    re.MULTILINE,
)

# Matches the whole bootstrap list, however many entries it has.
BOOTSTRAPS_RE = re.compile(
    r"^(?P<indent>[ \t]*),\s*_versionBootstraps\s*=\s*domainAddr2PeerInfo\s*\n"
    r"(?:[ \t]*[\[,]\s*unsafeHostAddressFromText\s*\"[^\"]+\"\s*\n)+"
    r"[ \t]*\]\s*$",
    re.MULTILINE,
)

# --- the fork table ---------------------------------------------------------

FORK_TABLE_START_RE = re.compile(r"_versionForks\s*=\s*tabulateHashMap\s*\$\s*\\case\s*$")
# The table ends at the next record field of the ChainwebVersion value.
RECORD_FIELD_RE = re.compile(r"^\s*,\s*_version[A-Za-z]+\s*=")
ALT_RE = re.compile(r"^\s*(?P<ctor>[A-Z][A-Za-z0-9_']*|_)\s*->\s*(?P<rule>.+?)\s*$")
# A height token: a numeric literal (NumericUnderscores allowed) or a typed hole.
HEIGHT_TOKEN = r"(?P<tok>[0-9][0-9_]*|_[A-Za-z][A-Za-z0-9_']*)"
HEIGHT_RULE_RE = re.compile(
    r"^AllChains\s*\(\s*ForkAtBlockHeight\s*(?:\$\s*|\(\s*)BlockHeight\s+"
    + HEIGHT_TOKEN + r"\s*\)?\s*\)$"
)
# A fork line that names a top-level binding: `AllChains (ForkAtBlockHeight h)`.
NAMED_RULE_RE = re.compile(
    r"^AllChains\s*\(\s*ForkAtBlockHeight\s+(?P<name>[a-z][A-Za-z0-9_']*)\s*\)$"
)
# Any `BlockHeight <tok>` in code, wherever it is (fork table, gas model, ...).
BLOCKHEIGHT_RE = re.compile(r"\bBlockHeight\s+" + HEIGHT_TOKEN + r"(?![0-9A-Za-z_'])")
HOLE_RE = re.compile(r"^_[A-Za-z]")


def fail(msg: str) -> None:
    print("REFUSING TO WRITE: " + msg, file=sys.stderr)
    raise SystemExit(2)


def sub_once(pattern: re.Pattern[str], repl: str, text: str, what: str) -> str:
    out, n = pattern.subn(repl, text)
    if n != 1:
        fail(f"expected exactly 1 match for {what}, found {n}")
    return out


def is_comment(line: str) -> bool:
    return line.lstrip().startswith("--")


def tok_value(tok: str) -> int | None:
    """Numeric value of a height token, or None for a typed hole."""
    if HOLE_RE.match(tok):
        return None
    return int(tok.replace("_", ""))


@dataclass
class ForkEntry:
    ctor: str
    rule: str
    lineno: int                 # 0-based line of the alternative
    kind: str                   # genesis | never | height | hole | other
    tok: str | None = None      # the height token as written, for height/hole
    name: str | None = None     # the top-level binding the fork line names, if any
    binding_lineno: int | None = None   # 0-based line of `name = BlockHeight tok`
    why: str | None = None      # why a named entry could not be resolved

    @property
    def height_lineno(self) -> int:
        """The line that holds the height token."""
        return self.binding_lineno if self.binding_lineno is not None else self.lineno

    @property
    def height(self) -> int | None:
        return tok_value(self.tok) if self.kind == "height" and self.tok else None


@dataclass
class ForkTable:
    entries: dict[str, ForkEntry]
    wildcard: str | None        # the `_ ->` rule, if any

    def describe(self) -> list[str]:
        out = []
        for e in self.entries.values():
            if e.kind in ("height", "hole"):
                out.append(f"{e.ctor} = {e.tok}" + (f" (via {e.name})" if e.name else ""))
        return out


def classify(rule: str) -> tuple[str, str | None, str | None]:
    """(kind, height token, binding name). A named rule comes back as kind
    "named" and is resolved against the file by `parse_fork_table`."""
    r = rule.strip()
    if r == "AllChains ForkAtGenesis":
        return "genesis", None, None
    if r == "AllChains ForkNever":
        return "never", None, None
    m = HEIGHT_RULE_RE.match(r)
    if m:
        tok = m.group("tok")
        return ("hole" if HOLE_RE.match(tok) else "height"), tok, None
    m = NAMED_RULE_RE.match(r)
    if m:
        return "named", None, m.group("name")
    return "other", None, None


def resolve_binding(lines: list[str], e: ForkEntry) -> None:
    """Resolve a named fork line against its top-level binding, in place."""
    assert e.name is not None
    rhs_re = re.compile(rf"^{re.escape(e.name)}\s*=\s*(?P<rhs>.*?)\s*$")
    height_re = re.compile(rf"^BlockHeight\s+{HEIGHT_TOKEN}$")
    hits = [(i, m.group("rhs")) for i, line in enumerate(lines)
            if (m := rhs_re.match(line))]
    e.kind, e.tok = "other", None
    if len(hits) != 1:
        e.why = (f"`{e.name}` has {len(hits)} top-level bindings in this file "
                 f"(expected exactly one `{e.name} = BlockHeight <height>`)")
        return
    i, rhs = hits[0]
    m = height_re.match(rhs)
    if not m:
        e.why = (f"`{e.name}` is bound to `{rhs}` (line {i + 1}); only "
                 f"`{e.name} = BlockHeight <literal or typed hole>` can be retargeted")
        return
    e.tok, e.binding_lineno = m.group("tok"), i
    e.kind = "hole" if HOLE_RE.match(e.tok) else "height"


def binding_uses(lines: list[str], e: ForkEntry) -> list[tuple[int, str]]:
    """Code lines, other than the fork line, the binding and its signature,
    that use a named height: they move with the fork."""
    if e.name is None:
        return []
    use_re = re.compile(rf"(?<![A-Za-z0-9_']){re.escape(e.name)}(?![A-Za-z0-9_'])")
    sig_re = re.compile(rf"^{re.escape(e.name)}\s*::")
    return [(i, line) for i, line in enumerate(lines)
            if i not in (e.lineno, e.binding_lineno) and not is_comment(line)
            and not sig_re.match(line) and use_re.search(line)]


def parse_fork_table(text: str) -> ForkTable:
    lines = text.split("\n")
    start = None
    for i, line in enumerate(lines):
        if FORK_TABLE_START_RE.search(line):
            if start is not None:
                fail("found two `_versionForks = tabulateHashMap $ \\case` tables")
            start = i
    if start is None:
        fail("could not find `_versionForks = tabulateHashMap $ \\case` -- "
             "Stoa.hs has drifted; re-read it before trusting this script")
    entries: dict[str, ForkEntry] = {}
    wildcard = None
    last: ForkEntry | None = None
    for i in range(start + 1, len(lines)):
        line = lines[i]
        if RECORD_FIELD_RE.match(line):
            break
        if not line.strip() or is_comment(line):
            continue
        m = ALT_RE.match(line)
        if m:
            ctor, rule = m.group("ctor"), m.group("rule")
            if ctor == "_":
                wildcard = rule
                last = None
                continue
            if ctor in entries:
                fail(f"fork {ctor} is listed twice in the fork table")
            kind, tok, name = classify(rule)
            last = entries[ctor] = ForkEntry(ctor, rule, i, kind, tok, name)
        elif last is not None:
            # continuation of a multi-line rule; such a rule is never movable
            last.rule += " " + line.strip()
            last.kind, last.tok, last.name = "other", None, None
        else:
            fail(f"cannot parse fork-table line {i + 1}: {line.strip()!r}")
    if not entries and wildcard is None:
        fail("the fork table is empty")
    for e in entries.values():
        if e.kind == "named":
            resolve_binding(lines, e)
    return ForkTable(entries, wildcard)


def format_height(h: int, underscores: bool) -> str:
    return f"{h:_}" if underscores else str(h)


@dataclass
class Override:
    ctor: str
    old_tok: str
    new: int
    new_tok: str
    rewritten: list[tuple[int, str, str]]   # (lineno, before, after)
    binding: str | None = None              # the named height that moved, if any
    follows: list[tuple[int, str]] | None = None   # code lines using that name


def parse_fork_args(specs: list[str], clone_height: int | None) -> dict[str, int]:
    out: dict[str, int] = {}
    for spec in specs:
        m = re.fullmatch(r"([A-Z][A-Za-z0-9_']*)=(\+?)([0-9][0-9_]*)", spec)
        if not m:
            fail(f"--fork {spec!r}: expected CTOR=HEIGHT or CTOR=+MARGIN")
        ctor, rel, num = m.group(1), m.group(2), int(m.group(3).replace("_", ""))
        if ctor in out:
            fail(f"--fork {ctor} given twice")
        if rel:
            if clone_height is None:
                fail(f"--fork {spec}: a +MARGIN needs --clone-height")
            if num < 1:
                fail(f"--fork {spec}: the margin must be at least 1 block")
            out[ctor] = clone_height + num
        else:
            out[ctor] = num
    return out


def rewrite_fork_heights(text: str, wanted: dict[str, int],
                         clone_height: int | None, underscores: bool) -> tuple[str, list[Override]]:
    if not wanted:
        return text, []
    if clone_height is None:
        fail("--fork needs --clone-height: the override is only safe relative to "
             "the clone it will run on")

    # Parsed from THIS text, so every line number below is a line of it.
    table = parse_fork_table(text)
    heights_by_ctor = {c: e.height for c, e in table.entries.items() if e.height is not None}
    lines = text.split("\n")
    overrides: list[Override] = []
    for ctor, new in wanted.items():
        e = table.entries.get(ctor)
        if e is None:
            if table.wildcard is not None:
                fail(f"{ctor} is not listed explicitly; it is defaulted by the "
                     f"`_ -> {table.wildcard}` wildcard. List it explicitly with a "
                     f"block height before overriding it.")
            fail(f"{ctor} is not in the fork table")
        if e.kind not in ("height", "hole"):
            fail(f"{ctor} is `{e.rule}`; only a ForkAtBlockHeight entry or a typed-hole "
                 f"height can be retargeted" + (f" ({e.why})" if e.why else ""))
        if e.name is not None:
            twins = [c for c, x in table.entries.items() if c != ctor and x.name == e.name]
            if twins:
                fail(f"{ctor}'s height binding `{e.name}` is also named by "
                     f"{', '.join(twins)}: moving it would move those forks too")
        if new <= clone_height:
            fail(f"{ctor}={new} is not above the clone height {clone_height}: the "
                 f"cloned history would cross the fork and stop replaying")
        if e.kind == "height":
            cur = e.height
            assert cur is not None
            if cur <= clone_height:
                fail(f"{ctor} is at {cur}, at or below the clone height {clone_height}: it "
                     f"is already active in the cloned history and can never be moved")
            shared = [c for c, h in heights_by_ctor.items() if c != ctor and h == cur]
            if shared:
                fail(f"{ctor}'s height {cur} is shared with {', '.join(shared)}: cannot "
                     f"tell which `BlockHeight {e.tok}` belongs to which fork")
        new_tok = format_height(new, underscores)
        rewritten: list[tuple[int, str, str]] = []
        for i, line in enumerate(lines):
            if is_comment(line):
                continue

            def repl(m: re.Match[str]) -> str:
                tok = m.group("tok")
                same = (tok == e.tok) if e.kind == "hole" else (tok_value(tok) == e.height)
                return m.group(0).replace(tok, new_tok, 1) if same else m.group(0)

            new_line = BLOCKHEIGHT_RE.sub(repl, line)
            if new_line != line:
                rewritten.append((i, line, new_line))
                lines[i] = new_line
        if not any(i == e.height_lineno for i, _, _ in rewritten):
            fail(f"the line holding {ctor}'s height (line {e.height_lineno + 1}) was not "
                 f"rewritten -- refusing")
        overrides.append(Override(ctor, e.tok or "", new, new_tok, rewritten,
                                  e.name, binding_uses(lines, e)))
    return "\n".join(lines), overrides


def line_is_expected(body: str, overrides: list[Override]) -> bool:
    stripped = body.strip()
    if not stripped:
        return True
    if stripped in ALLOWED_BARE_LINES:
        return True
    if any(m in body for m in ALLOWED_CHANGE_MARKERS):
        return True
    for o in overrides:
        if any(body in (before, after) for _, before, after in o.rewritten):
            return True
    return False


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__ or "",
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--file", required=True,
                    help="path to src/Chainweb/Version/Stoa.hs in the BUILD TREE "
                         "(never the real checkout)")
    ap.add_argument("--network", default="homunculus",
                    help="mocknet version name (default: homunculus)")
    ap.add_argument("--miner-config",
                    help="path to src/Chainweb/Miner/Config.hs in the BUILD TREE; "
                         "sets the test miner count to 1 so the mocknet runs at "
                         "mainnet's block cadence")
    ap.add_argument("--fork", action="append", default=[], metavar="CTOR=HEIGHT",
                    help="retarget a FUTURE fork to HEIGHT (or +MARGIN above "
                         "--clone-height) in the mock; repeatable. Refused for any "
                         "fork already active in the cloned history.")
    ap.add_argument("--clone-height", type=int,
                    help="the clone's highest block height on any chain; mandatory "
                         "with --fork")
    ap.add_argument("--record",
                    help="write a JSON record of every change to this file (for the "
                         "clone manifest)")
    ap.add_argument("--check", action="store_true",
                    help="report what would change and exit without writing")
    args = ap.parse_args()

    # A mock network name has to be a clean URL path segment and a clean Pact
    # networkId; it must also never be "stoa".
    if not re.fullmatch(r"[a-z][a-z0-9-]{2,31}", args.network):
        fail(f"network name {args.network!r} must match [a-z][a-z0-9-]{{2,31}}")
    if args.network == "stoa":
        fail("the mock network must not be named 'stoa' -- the rename IS the isolation")

    path = Path(args.file)
    if not path.is_file():
        fail(f"no such file: {path}")

    raw = path.read_bytes().decode("utf-8")
    crlf = "\r\n" in raw
    original = raw.replace("\r\n", "\n")

    if VERSION_CODE_LINE not in original:
        fail("could not find the version-code line verbatim:\n"
             f"  {VERSION_CODE_LINE!r}\n"
             "Stoa.hs has drifted; re-read it before trusting this script.")
    if '_versionName = ChainwebVersionName "stoa"' not in original:
        fail("this file is not the real stoa version (name is already changed?)")

    table_before = parse_fork_table(original)
    wanted = parse_fork_args(args.fork, args.clone_height)
    underscores = "NumericUnderscores" in original

    patched = original
    patched = sub_once(NAME_RE, rf'\g<pre>{args.network}\g<post>', patched,
                       "_versionName")
    patched = sub_once(POW_RE, r"\g<pre>True\g<post>", patched, "_disablePow")
    # RFC 2606 reserves .invalid: guaranteed never to resolve. Keeping one entry
    # (rather than an empty list) keeps `domainAddr2PeerInfo` and
    # `unsafeHostAddressFromText` used, so -Wall -Werror still passes.
    patched = sub_once(
        BOOTSTRAPS_RE,
        "\\g<indent>, _versionBootstraps = domainAddr2PeerInfo\n"
        "\\g<indent>    [ unsafeHostAddressFromText \"" + args.network + ".invalid:1789\" ]",
        patched,
        "_versionBootstraps",
    )
    patched, overrides = rewrite_fork_heights(patched, wanted, args.clone_height,
                                              underscores)

    # --- the guards -------------------------------------------------------
    if VERSION_CODE_LINE not in patched:
        fail("the version code line did not survive -- the cloned database would break")
    if f'ChainwebVersionName "{args.network}"' not in patched:
        fail("rename did not take")
    if "_disablePow = True" not in patched:
        fail("PoW cheat did not take -- the node could never mine a block")
    if '"stoa"' in patched:
        fail("the string \"stoa\" still appears; a Homunculus binary must not "
             "be able to run the real network")
    holes = sorted({m.group("tok") for line in patched.split("\n") if not is_comment(line)
                    for m in BLOCKHEIGHT_RE.finditer(line) if HOLE_RE.match(m.group("tok"))})
    if holes:
        fail(f"a fork height is still a typed hole ({', '.join(holes)}), so the "
             f"build cannot compile. Give the mock its test height: "
             f"--fork <Ctor>=+<margin> --clone-height <H_clone>")

    # The fork table must be the same table, except exactly the overrides.
    table_after = parse_fork_table(patched)
    if set(table_after.entries) != set(table_before.entries) or \
            table_after.wildcard != table_before.wildcard:
        fail("the set of forks changed -- the mocknet must run the SAME consensus rules")
    for ctor, before in table_before.entries.items():
        after = table_after.entries[ctor]
        if ctor in wanted:
            if after.kind != "height" or after.height != wanted[ctor]:
                fail(f"{ctor} did not end up at {wanted[ctor]} ({after.rule})")
        elif (after.kind, after.tok, after.rule) != (before.kind, before.tok, before.rule):
            fail(f"fork {ctor} changed ({before.rule} -> {after.rule}) -- the mocknet "
                 f"must run the SAME consensus rules")

    # Every differing line must be one we meant to touch. This is the same
    # discipline as _coindeploy.py --mock: enumerate every difference rather
    # than trust the edit.
    changed: list[str] = []
    for line in difflib.unified_diff(original.splitlines(), patched.splitlines(),
                                     lineterm="", n=0):
        if line.startswith(("---", "+++", "@@")):
            continue
        if line.startswith(("-", "+")):
            body = line[1:]
            if not line_is_expected(body, overrides):
                fail("an unexpected line changed -- refusing to write:\n  " + line)
            changed.append(line)

    fork_heights = [e.height for e in table_after.entries.values() if e.height is not None]
    latest = (max(fork_heights) + 1) if fork_heights else 1
    out_text = patched.replace("\n", "\r\n") if crlf else patched
    digest = hashlib.sha256(out_text.encode()).hexdigest()

    print(f"file      : {path}")
    print(f"network   : stoa -> {args.network}")
    print("disablePow: False -> True")
    print(f"bootstraps: -> {args.network}.invalid:1789 (RFC 2606, never resolves)")
    print("code      : 0x0000_000A UNCHANGED  (cloned headers stay valid)")
    print(f"fork table: {len(table_after.entries)} explicit entries"
          + (f" + wildcard `_ -> {table_after.wildcard}`" if table_after.wildcard else
             " (exhaustive, no wildcard)"))
    if overrides:
        print(f"OVERRIDES : the mock's deliberate consensus deviation "
              f"(clone height {args.clone_height}):")
        for o in overrides:
            print(f"    {o.ctor}: {o.old_tok} -> {o.new_tok}  "
                  f"(clone height + {o.new - (args.clone_height or 0)}; "
                  f"{len(o.rewritten)} line(s))")
            for i, _, after in o.rewritten:
                print(f"        line {i + 1}: {after.strip()}")
            if o.binding:
                print(f"        (the fork line names `{o.binding}`; these uses move with it:)")
                for i, line in o.follows or []:
                    print(f"        line {i + 1}: {line.strip()}")
    else:
        print("forks     : every height unchanged (no --fork given)")
    print(f"latest    : nodeLatestBehaviorHeight will read {latest} "
          f"(highest fork height + 1)")
    print(f"sha256    : {digest[:16]} (patched)")
    print(f"changed   : {len(changed)} diff line(s)")
    for line in changed:
        print("    " + line)

    record = {
        "file": str(path),
        "network": args.network,
        "version_code": "0x0000_000A",
        "clone_height": args.clone_height,
        "fork_overrides": {o.ctor: {"from": o.old_tok, "to": o.new,
                                    "margin": o.new - (args.clone_height or 0),
                                    "lines": [i + 1 for i, _, _ in o.rewritten],
                                    "binding": o.binding,
                                    "moves_with_it": [i + 1 for i, _ in (o.follows or [])]}
                           for o in overrides},
        "latest_behavior_height": latest,
        "sha256": digest,
        "written": not args.check,
    }
    if args.record:
        Path(args.record).write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")

    if args.check:
        print("\n--check given: nothing written.")
        return 0

    path.write_bytes(out_text.encode("utf-8"))
    print("\nwritten.")

    if args.miner_config:
        patch_miner_count(Path(args.miner_config))
    return 0


# `Chainweb.Miner.Miners.localTest` picks its delay as
#     t = graphOrder / (minerCount * meanBlockTime * 1e6)
# and sleeps a geometric variate with mean 1/t, i.e.
#     minerCount * meanBlockTime / graphOrder  seconds  PER BLOCK, NETWORK-WIDE.
# With the compiled default MinerCount 10 on the Petersen graph that is
# 10 * 30 / 10 = 30 s between blocks across all ten chains, so each individual
# chain only moves every ~5 minutes. MinerCount 1 gives 1 * 30 / 10 = 3 s
# network-wide, i.e. every chain every 30 s -- mainnet's own cadence, which is
# the thing a liveness observation is supposed to be measuring.
#
# It has to be patched because `_nodeTestMiners` appears in NEITHER the
# FromJSON instance nor pNodeMiningConfig: there is no flag and no config-file
# key for it. Checked 2026-12-09, and again on the 3.3.0 tree 2026-12-29.
MINER_COUNT_RE = re.compile(
    r"^(?P<pre>\s*,\s*_nodeTestMiners\s*=\s*MinerCount\s+)10(?P<post>\s*)$",
    re.MULTILINE,
)


def patch_miner_count(path: Path) -> None:
    if not path.is_file():
        fail(f"no such file: {path}")
    raw = path.read_bytes().decode("utf-8")
    crlf = "\r\n" in raw
    original = raw.replace("\r\n", "\n")
    patched, n = MINER_COUNT_RE.subn(r"\g<pre>1\g<post>", original)
    if n != 1:
        fail(f"expected exactly 1 `_nodeTestMiners = MinerCount 10`, found {n} "
             f"in {path}")
    # Nothing else in this file may move.
    changed = [l for l in difflib.unified_diff(
                   original.splitlines(), patched.splitlines(), lineterm="", n=0)
               if l.startswith(("-", "+")) and not l.startswith(("---", "+++"))]
    if len(changed) != 2 or not all("_nodeTestMiners" in l for l in changed):
        fail("unexpected change in the miner config:\n  " + "\n  ".join(changed))
    path.write_bytes((patched.replace("\n", "\r\n") if crlf else patched).encode("utf-8"))
    print(f"\nfile      : {path}")
    print("testMiners: MinerCount 10 -> 1  "
          "(30 s/chain, mainnet cadence; was ~5 min/chain)")
    for line in changed:
        print("    " + line)
    print("written.")


if __name__ == "__main__":
    raise SystemExit(main())
