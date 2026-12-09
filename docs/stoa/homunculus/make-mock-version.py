#!/usr/bin/env python3
"""
Turn `src/Chainweb/Version/Stoa.hs` into the Homunculus mocknet version.

WHY THIS EDITS `stoa` IN PLACE INSTEAD OF ADDING A NEW VERSION MODULE
---------------------------------------------------------------------
`Chainweb.Version.Registry.lookupVersionByCode` short-circuits:

    | code == _versionCode mainnet   = mainnet
    | code == _versionCode testnet04 = testnet04
    | code == _versionCode stoa      = stoa      <-- hardcoded, bypasses the registry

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
the work solved -- mean 30 s per chain at the default `MinerCount 10`, i.e.
mainnet's own cadence.

THREE INDEPENDENT ISOLATION BARRIERS, as a result
-------------------------------------------------
 1. version NAME differs -> the P2P/service API path is
    /chainweb/0.0/homunculus/... so a real node 404s every request, AND
    `preInsertSingle` (Chainweb.hs:306) rejects any foreign-networkId
    transaction at /send and at mempool gossip.
 2. PoW is off  -> blocks mined here are INVALID on mainnet. Even a leaked
    block cannot be accepted by the real network.
 3. the binary cannot run mainnet at all -> `findKnownVersion "stoa"` fails
    because no version is named "stoa" any more, so the node refuses to start.
    A Homunculus image deployed to a fleet host dies immediately instead of
    diverging silently.

Checked 2026-12-09: nothing in src/, node/ or cwtools/ branches on the literal
string "stoa". The only comparisons are value-level (`v == stoa`), which survive
a rename because they compare the same Haskell value -- including
`Compaction.hs:675`, which keeps Stoa's 1000-block compaction margin.
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import re
import sys
from pathlib import Path

# The version code must survive untouched. This is the load-bearing invariant:
# it is what keeps the cloned database's block headers valid.
VERSION_CODE_LINE = "    { _versionCode = ChainwebVersionCode 0x0000_000A"

# Every changed line must contain one of these. Anything else means the file
# drifted and this script is editing something it does not understand.
ALLOWED_CHANGE_MARKERS = (
    "_versionName",
    "_disablePow",
    "_versionBootstraps",
    "unsafeHostAddressFromText",
)

# The bootstrap list's own brackets also move. Allowed only when the line is
# nothing but a bracket -- a list delimiter and nothing else.
ALLOWED_BARE_LINES = ("[", "]")


def line_is_expected(body: str) -> bool:
    stripped = body.strip()
    if not stripped:
        return True
    if stripped in ALLOWED_BARE_LINES:
        return True
    return any(m in body for m in ALLOWED_CHANGE_MARKERS)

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


def fail(msg: str) -> None:
    print("REFUSING TO WRITE: " + msg, file=sys.stderr)
    raise SystemExit(2)


def sub_once(pattern: re.Pattern[str], repl: str, text: str, what: str) -> str:
    out, n = pattern.subn(repl, text)
    if n != 1:
        fail(f"expected exactly 1 match for {what}, found {n}")
    return out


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

    original = path.read_text(encoding="utf-8")

    if VERSION_CODE_LINE not in original:
        fail("could not find the version-code line verbatim:\n"
             f"  {VERSION_CODE_LINE!r}\n"
             "Stoa.hs has drifted; re-read it before trusting this script.")
    if '_versionName = ChainwebVersionName "stoa"' not in original:
        fail("this file is not the real stoa version (name is already changed?)")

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
            if not line_is_expected(body):
                fail("an unexpected line changed -- refusing to write:\n  " + line)
            changed.append(line)

    forks_before = re.findall(r"ForkAtBlockHeight \$ BlockHeight [0-9_]+", original)
    forks_after = re.findall(r"ForkAtBlockHeight \$ BlockHeight [0-9_]+", patched)
    if forks_before != forks_after:
        fail("fork heights changed -- the mocknet must run the SAME consensus rules")

    print(f"file      : {path}")
    print(f"network   : stoa -> {args.network}")
    print("disablePow: False -> True")
    print(f"bootstraps: -> {args.network}.invalid:1789 (RFC 2606, never resolves)")
    print(f"code      : 0x0000_000A UNCHANGED  (cloned headers stay valid)")
    print(f"forks     : {len(forks_after)} explicit fork height(s), unchanged")
    print(f"sha256    : {hashlib.sha256(patched.encode()).hexdigest()[:16]} (patched)")
    print(f"changed   : {len(changed)} diff line(s)")
    for line in changed:
        print("    " + line)

    if args.check:
        print("\n--check given: nothing written.")
        return 0

    path.write_text(patched, encoding="utf-8")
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
# key for it. Checked 2026-12-09.
MINER_COUNT_RE = re.compile(
    r"^(?P<pre>\s*,\s*_nodeTestMiners\s*=\s*MinerCount\s+)10(?P<post>\s*)$",
    re.MULTILINE,
)


def patch_miner_count(path: Path) -> None:
    if not path.is_file():
        fail(f"no such file: {path}")
    original = path.read_text(encoding="utf-8")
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
    path.write_text(patched, encoding="utf-8")
    print(f"\nfile      : {path}")
    print("testMiners: MinerCount 10 -> 1  "
          "(30 s/chain, mainnet cadence; was ~5 min/chain)")
    for line in changed:
        print("    " + line)
    print("written.")


if __name__ == "__main__":
    raise SystemExit(main())
