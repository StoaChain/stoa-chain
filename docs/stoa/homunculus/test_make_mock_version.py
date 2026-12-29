#!/usr/bin/env python3
"""
Tests for make-mock-version.py, against THIS tree's real Stoa.hs and
Miner/Config.hs plus variants derived from them (an RC-style file with a real
height and a gas rule keyed to it, a 3.2.1-style file with a `_ ->` wildcard).

    python3 docs/stoa/homunculus/test_make_mock_version.py        # from the repo root
    python3 -m unittest -v docs/stoa/homunculus/test_make_mock_version.py

No toolchain, no network, no box: seconds. Each case runs the script exactly as
homunculus.sh does, as a subprocess, on a temporary copy.

If `git` and the tag v3.2.1-stoa.4 are available, the real 3.2.1 file is tested
too (skipped otherwise).
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "make-mock-version.py"
REPO = HERE.parents[2]
STOA_HS = REPO / "src" / "Chainweb" / "Version" / "Stoa.hs"
MINER_CONFIG = REPO / "src" / "Chainweb" / "Miner" / "Config.hs"

CLONE = 867_937


def read(p: Path) -> str:
    return p.read_bytes().decode("utf-8").replace("\r\n", "\n")


def fork_line(text: str, ctor: str) -> str:
    for line in text.split("\n"):
        if re.match(rf"^\s*{ctor}\s*->", line):
            return line.strip()
    raise AssertionError(f"no fork line for {ctor}")


def height_line(text: str, ctor: str) -> str:
    """The line that holds ctor's height: the fork line itself, or the
    top-level binding it names (`ForkAtBlockHeight stoaAuditFixHeight`)."""
    line = fork_line(text, ctor)
    m = re.search(r"ForkAtBlockHeight\s+([a-z][A-Za-z0-9_']*)\s*\)$", line)
    if not m:
        return line
    for l in text.split("\n"):
        if re.match(rf"^{m.group(1)}\s*=", l):
            return l.strip()
    raise AssertionError(f"no binding for {m.group(1)}")


def code_lines(text: str) -> list[str]:
    return [l for l in text.split("\n") if not l.lstrip().startswith("--")]


def fork_table(text: str) -> dict[str, str]:
    """ctor -> rule, for the explicit entries (comments skipped)."""
    out, inside = {}, False
    for line in text.split("\n"):
        if "_versionForks = tabulateHashMap" in line:
            inside = True
            continue
        if inside:
            if re.match(r"^\s*,\s*_version", line):
                break
            m = re.match(r"^\s*([A-Z][A-Za-z0-9_']*|_)\s*->\s*(.+?)\s*$", line)
            if m and not line.lstrip().startswith("--"):
                out[m.group(1)] = m.group(2)
    return out


def rc_style(text: str, height: str = "880_000") -> str:
    """The release candidate: the hole filled with a real height, plus a gas
    rule keyed to the same literal (so the mock must move both)."""
    text = text.replace("BlockHeight _H_AUDIT", f"BlockHeight {height}")
    gas_anchor = "    , _versionInitialGasModel = AllChains $\n"
    assert gas_anchor in text
    return text.replace(
        gas_anchor,
        gas_anchor + f"        (ForkAtBlockHeight (BlockHeight {height}), post32GasModel) `Above`\n")


def wildcard_style(text: str) -> str:
    """A 3.2.1-shaped table: the at-genesis entries and the newer forks
    replaced by a `_ -> AllChains ForkAtGenesis` wildcard (and no typed hole
    left anywhere, as in 3.2.1)."""
    text = text.replace("BlockHeight _H_AUDIT", "BlockHeight 900_000")
    out, inside, emitted = [], False, False
    for line in text.split("\n"):
        if "_versionForks = tabulateHashMap" in line:
            inside = True
        elif inside and re.match(r"^\s*,\s*_version", line):
            out.append("        _ -> AllChains ForkAtGenesis")
            inside, emitted = False, True
        elif inside and re.match(r"^\s*[A-Z][A-Za-z0-9_']*\s*->", line) and \
                not re.match(r"^\s*(Chainweb32|StoaMinGasPrice)\s*->", line):
            continue
        out.append(line)
    assert emitted
    return "\n".join(out)


class MockTransform(unittest.TestCase):

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="mmv-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def stage(self, text: str, name: str = "Stoa.hs", crlf: bool = False) -> Path:
        p = self.tmp / name
        p.write_bytes((text.replace("\n", "\r\n") if crlf else text).encode("utf-8"))
        return p

    def run_mmv(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, "-I", str(SCRIPT), *args],
                              capture_output=True, text=True)

    def assert_refused(self, r: subprocess.CompletedProcess[str], needle: str) -> None:
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("REFUSING TO WRITE", r.stderr)
        self.assertIn(needle, r.stderr)

    def assert_mock_identity(self, out: str) -> None:
        self.assertIn("    { _versionCode = ChainwebVersionCode 0x0000_000A", out)
        self.assertIn('_versionName = ChainwebVersionName "homunculus"', out)
        self.assertIn("_disablePow = True", out)
        self.assertIn('unsafeHostAddressFromText "homunculus.invalid:1789"', out)
        self.assertNotIn('"stoa"', out)
        self.assertNotIn("stoachain.com", out)

    # --- this tree (3.3.0: exhaustive table, typed-hole height) --------------

    def test_tree_has_the_hole(self) -> None:
        # since T3 the hole sits in a binding the fork line names
        # (`stoaAuditFixHeight`, shared with the verifier-set rule)
        self.assertIn("BlockHeight _H_AUDIT", height_line(read(STOA_HS), "StoaAuditFix"))

    def test_hole_without_fork_is_refused(self) -> None:
        p = self.stage(read(STOA_HS))
        before = p.read_bytes()
        r = self.run_mmv("--file", str(p))
        self.assert_refused(r, "typed hole (_H_AUDIT)")
        self.assertEqual(p.read_bytes(), before, "a refused run must not write")

    def test_fork_override_on_this_tree(self) -> None:
        src = read(STOA_HS)
        p = self.stage(src)
        rec = self.tmp / "rec.json"
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE), "--record", str(rec))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        out = read(p)
        self.assert_mock_identity(out)
        self.assertIn("BlockHeight 867_997", height_line(out, "StoaAuditFix"))
        self.assertEqual([l for l in code_lines(out) if "_H_AUDIT" in l], [])
        before, after = fork_table(src), fork_table(out)
        self.assertEqual(set(before), set(after))
        for ctor in before:
            if ctor != "StoaAuditFix" or "BlockHeight" not in before[ctor]:
                self.assertEqual(before[ctor], after[ctor], ctor)
        self.assertNotIn("_", after)  # still exhaustive: no wildcard appeared
        j = json.loads(rec.read_text())
        self.assertEqual(j["fork_overrides"]["StoaAuditFix"]["to"], CLONE + 60)
        self.assertEqual(j["fork_overrides"]["StoaAuditFix"]["from"], "_H_AUDIT")
        self.assertEqual(j["latest_behavior_height"], CLONE + 61)
        self.assertIn("nodeLatestBehaviorHeight will read 867998", r.stdout)
        if "ForkAtBlockHeight stoaAuditFixHeight" in fork_line(src, "StoaAuditFix"):
            # the verifier-set rule names the same binding: it moves with the fork
            self.assertEqual(j["fork_overrides"]["StoaAuditFix"]["binding"], "stoaAuditFixHeight")
            self.assertTrue(j["fork_overrides"]["StoaAuditFix"]["moves_with_it"])
            self.assertIn("these uses move with it", r.stdout)
            self.assertIn("(ForkAtBlockHeight stoaAuditFixHeight, Set.fromList", r.stdout)

    def test_absolute_height(self) -> None:
        p = self.stage(read(STOA_HS))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=868_100",
                         "--clone-height", str(CLONE))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("BlockHeight 868_100", height_line(read(p), "StoaAuditFix"))

    def test_check_does_not_write(self) -> None:
        p = self.stage(read(STOA_HS))
        before = p.read_bytes()
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE), "--check")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(p.read_bytes(), before)

    def test_crlf_is_preserved(self) -> None:
        p = self.stage(read(STOA_HS), crlf=True)
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        raw = p.read_bytes().decode()
        self.assertNotIn("\n", raw.replace("\r\n", ""), "a bare LF crept into a CRLF file")
        self.assert_mock_identity(raw.replace("\r\n", "\n"))

    def test_fork_needs_clone_height(self) -> None:
        p = self.stage(read(STOA_HS))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=868000")
        self.assert_refused(r, "--clone-height")

    def test_fork_at_or_below_clone_is_refused(self) -> None:
        for h in (CLONE, CLONE - 1):
            p = self.stage(read(STOA_HS))
            r = self.run_mmv("--file", str(p), "--fork", f"StoaAuditFix={h}",
                             "--clone-height", str(CLONE))
            self.assert_refused(r, "is not above the clone height")

    def test_past_fork_cannot_move(self) -> None:
        for ctor in ("Chainweb32", "StoaMinGasPrice"):
            p = self.stage(read(STOA_HS))
            r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                             "--fork", f"{ctor}=+70", "--clone-height", str(CLONE))
            self.assert_refused(r, "already active in the cloned history")

    def test_never_and_genesis_cannot_move(self) -> None:
        for ctor, rule in (("Pact6Fork", "ForkNever"), ("SlowEpoch", "ForkAtGenesis")):
            p = self.stage(read(STOA_HS))
            r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                             "--fork", f"{ctor}=+70", "--clone-height", str(CLONE))
            self.assert_refused(r, rule)

    def test_unknown_fork_is_refused(self) -> None:
        p = self.stage(read(STOA_HS))
        r = self.run_mmv("--file", str(p), "--fork", "NoSuchFork=+60",
                         "--clone-height", str(CLONE))
        self.assert_refused(r, "NoSuchFork is not in the fork table")

    def test_bad_spec_is_refused(self) -> None:
        p = self.stage(read(STOA_HS))
        for spec in ("StoaAuditFix", "StoaAuditFix=-5", "stoaAuditFix=+5", "StoaAuditFix=+0"):
            r = self.run_mmv("--file", str(p), "--fork", spec, "--clone-height", str(CLONE))
            self.assertEqual(r.returncode, 2, spec)

    def test_network_name_rules(self) -> None:
        p = self.stage(read(STOA_HS))
        for bad in ("stoa", "Homunculus", "x"):
            r = self.run_mmv("--file", str(p), "--network", bad, "--fork", "StoaAuditFix=+60",
                             "--clone-height", str(CLONE))
            self.assertEqual(r.returncode, 2, bad)

    def test_already_mocked_file_is_refused(self) -> None:
        p = self.stage(read(STOA_HS))
        args = ("--file", str(p), "--fork", "StoaAuditFix=+60", "--clone-height", str(CLONE))
        self.assertEqual(self.run_mmv(*args).returncode, 0)
        self.assert_refused(self.run_mmv(*args), "not the real stoa version")

    # --- the release candidate: a real height, and a rule keyed to it --------

    def test_rc_height_and_tied_gas_rule_move_together(self) -> None:
        p = self.stage(rc_style(read(STOA_HS)))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+150",
                         "--clone-height", str(CLONE))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        out = read(p)
        self.assertNotIn("880_000", out)
        self.assertIn("(ForkAtBlockHeight (BlockHeight 868_087), post32GasModel) `Above`", out)
        self.assertIn("BlockHeight 868_087", height_line(out, "StoaAuditFix"))
        self.assertIn("2 line(s)", r.stdout)
        # the other gas boundary (516,500) did not move
        self.assertIn("(ForkAtBlockHeight (BlockHeight 516_500), post32GasModel)", out)

    def test_rc_height_spelling_does_not_matter(self) -> None:
        p = self.stage(rc_style(read(STOA_HS), height="880000"))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+150",
                         "--clone-height", str(CLONE))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("880000", read(p))

    def test_rc_height_already_reached_is_refused(self) -> None:
        # a clone taken AFTER the real activation height: the fork is history now
        p = self.stage(rc_style(read(STOA_HS)))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", "880_500".replace("_", ""))
        self.assert_refused(r, "already active in the cloned history")

    def test_shared_height_is_refused(self) -> None:
        p = self.stage(read(STOA_HS).replace("BlockHeight _H_AUDIT", "BlockHeight 600_000"))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=700000",
                         "--clone-height", "550000")
        self.assert_refused(r, "shared with StoaMinGasPrice")

    def test_comments_are_left_alone(self) -> None:
        p = self.stage(rc_style(read(STOA_HS)).replace(
            "        StoaAuditFix -> AllChains",
            "        -- was BlockHeight 880_000 in the draft\n        StoaAuditFix -> AllChains"))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+150",
                         "--clone-height", str(CLONE))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("-- was BlockHeight 880_000 in the draft", read(p))

    # --- the height in the fork line vs in a named binding --------------------

    def test_direct_hole_shape_still_works(self) -> None:
        # the pre-T3 shape: the hole written in the fork line itself
        src = read(STOA_HS).replace("StoaAuditFix -> AllChains (ForkAtBlockHeight stoaAuditFixHeight)",
                                    "StoaAuditFix -> AllChains (ForkAtBlockHeight $ BlockHeight _H_AUDIT)")
        self.assertIn("$ BlockHeight _H_AUDIT)", fork_line(src, "StoaAuditFix"))
        p = self.stage(src)
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(fork_line(read(p), "StoaAuditFix"),
                         "StoaAuditFix -> AllChains (ForkAtBlockHeight $ BlockHeight 867_997)")
        self.assertEqual([l for l in code_lines(read(p)) if "_H_AUDIT" in l], [])

    def test_binding_named_by_two_forks_is_refused(self) -> None:
        src = read(STOA_HS)
        if "ForkAtBlockHeight stoaAuditFixHeight" not in fork_line(src, "StoaAuditFix"):
            self.skipTest("this tree writes the height in the fork line")
        src = src.replace("StoaMinGasPrice -> AllChains (ForkAtBlockHeight $ BlockHeight 600_000)",
                          "StoaMinGasPrice -> AllChains (ForkAtBlockHeight stoaAuditFixHeight)")
        p = self.stage(src)
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE))
        self.assert_refused(r, "also named by StoaMinGasPrice")

    def test_binding_that_is_not_a_plain_height_is_refused(self) -> None:
        src = read(STOA_HS)
        if "stoaAuditFixHeight = BlockHeight _H_AUDIT" not in src:
            self.skipTest("this tree has no stoaAuditFixHeight binding")
        p = self.stage(src.replace("stoaAuditFixHeight = BlockHeight _H_AUDIT",
                                   "stoaAuditFixHeight = succ (BlockHeight 900_000)"))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE))
        self.assert_refused(r, "is bound to `succ (BlockHeight 900_000)`")

    # --- 3.2.1 shape: a `_ ->` wildcard -------------------------------------

    def test_wildcard_table_without_fork(self) -> None:
        src = wildcard_style(read(STOA_HS))
        self.assertIn("_ -> AllChains ForkAtGenesis", src)
        p = self.stage(src)
        r = self.run_mmv("--file", str(p))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assert_mock_identity(read(p))
        self.assertIn("wildcard", r.stdout)
        self.assertEqual(fork_table(src), fork_table(read(p)))

    def test_wildcard_defaulted_fork_cannot_move(self) -> None:
        p = self.stage(wildcard_style(read(STOA_HS)))
        r = self.run_mmv("--file", str(p), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE))
        self.assert_refused(r, "defaulted by the")

    def test_real_321_file_if_available(self) -> None:
        git = shutil.which("git")
        if not git:
            self.skipTest("git not available")
        r = subprocess.run([git, "-C", str(REPO), "show",
                            "v3.2.1-stoa.4:src/Chainweb/Version/Stoa.hs"],
                           capture_output=True)
        if r.returncode != 0:
            self.skipTest("tag v3.2.1-stoa.4 not available")
        p = self.stage(r.stdout.decode().replace("\r\n", "\n"))
        res = self.run_mmv("--file", str(p))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assert_mock_identity(read(p))
        # 600,000 (StoaMinGasPrice) is the highest fork there
        self.assertIn("nodeLatestBehaviorHeight will read 600001", res.stdout)

    # --- the miner count ----------------------------------------------------

    def test_miner_config(self) -> None:
        stoa = self.stage(read(STOA_HS))
        mc = self.stage(read(MINER_CONFIG), name="Config.hs")
        r = self.run_mmv("--file", str(stoa), "--fork", "StoaAuditFix=+60",
                         "--clone-height", str(CLONE), "--miner-config", str(mc))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("_nodeTestMiners = MinerCount 1\n", read(mc))
        self.assertNotIn("MinerCount 10", read(mc))


if __name__ == "__main__":
    unittest.main(verbosity=2)
