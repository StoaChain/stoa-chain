#!/usr/bin/env python3
"""
Homunculus dashboard — a localhost control panel for the StoaChain mocknet.

Shows the real nodes running on this machine, the state of the Homunculus
mocknet, and gives you the buttons that drive `homunculus.sh`: clone the live
chain, start the mocknet from the cloned height, reset it to the snapshot, stop
it.

    python3 dashboard.py                  # http://127.0.0.1:19850
    python3 dashboard.py --port 19850

It is BOUND TO LOOPBACK and has no authentication, because it executes
privileged operations (docker, sudo cp of node databases). Reach it from a
workstation with a tunnel, never by binding it to a public interface:

    ssh -N -L 19850:127.0.0.1:19850 ancientintel

Only a fixed set of `homunculus.sh` subcommands can be invoked; nothing takes a
command string from the request. Stdlib only -- no install step.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import threading
import time
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOM_ROOT = Path(os.environ.get("HOM_ROOT", "/Homunculus"))
HOM_SH = os.environ.get("HOM_SH", str(HOM_ROOT / "bin" / "homunculus.sh"))
JOBS_DIR = HOM_ROOT / "jobs"

# Long-running actions only. Read-only commands are done inline below rather
# than shelled out, so this list is exactly "things that change state".
ALLOWED_ACTIONS = {
    "clone": ["clone"],
    "up": ["up"],
    "reset": ["reset"],
    "down": ["down"],
    "build": ["build"],
    "explorer-up": ["explorer", "up"],
    "explorer-down": ["explorer", "down"],
    "explorer-reset": ["explorer", "reset"],
    # ROLL BACK TO A BLOCK YOU MARKED, which is a different thing from `reset`.
    # `reset` returns to the pristine clone and takes every deployed contract
    # with it; a checkpoint is the chain at a height you chose to keep, so a
    # failed test can be retried without redeploying the rounds under it.
    "checkpoint": ["checkpoint"],
    "rollback": ["rollback"],
}

# Actions that may be given a block height. Nothing else from a request ever
# reaches a command line, and a height must be digits and nothing else.
HEIGHT_ACTIONS = {"explorer-up", "explorer-reset"}
HEIGHT_RE = re.compile(r"^[0-9]{1,12}$")

# Actions that may be given a checkpoint NAME — the second, and only other,
# class of request data that reaches a command line. The pattern is the same
# one `homunculus.sh`'s own `ckpt_ok` enforces, duplicated here ON PURPOSE:
# this process is the network-facing one, and a validator that trusts the
# program it is about to exec is not a validator. Both must pass.
NAME_ACTIONS = {"checkpoint", "rollback"}
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$")

EXPLORER_FRONTEND_PORT = os.environ.get("HOM_EXPLORER_FRONTEND_PORT", "3022")
EXPLORER_BACKEND_PORT = os.environ.get("HOM_EXPLORER_BACKEND_PORT", "3023")
EXPLORER_CONTAINERS = {
    "backend": "explorer_backend_homunculus_dev",
    "frontend": "explorer_frontend_homunculus_dev",
    "postgres": "explorer_postgres_homunculus_dev",
    "redis": "explorer_redis_homunculus_dev",
}

_jobs: dict[str, dict] = {}
_jobs_lock = threading.Lock()


# --------------------------------------------------------------------------- #
# helpers
# --------------------------------------------------------------------------- #

def sh(cmd: list[str], timeout: int = 20) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True,
                              timeout=timeout).stdout.strip()
    except Exception:
        return ""


def env_file() -> dict[str, str]:
    """Read /Homunculus/homunculus.env so the dashboard and the script agree."""
    out: dict[str, str] = {}
    f = HOM_ROOT / "homunculus.env"
    if f.is_file():
        for line in f.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                out[k.strip()] = v.strip()
    return out


def cut(base: str, timeout: float = 6.0) -> dict | None:
    try:
        with urllib.request.urlopen(base.rstrip("/") + "/cut", timeout=timeout) as r:
            return json.loads(r.read().decode())
    except Exception:
        return None


def heights(c: dict | None) -> dict[int, int]:
    if not c:
        return {}
    return {int(k): v["height"] for k, v in c.get("hashes", {}).items()}


def container_rows() -> list[dict]:
    """Every chainweb-ish container on this host, with its service port."""
    fmt = "{{.Names}}\t{{.Image}}\t{{.Status}}"
    raw = sh(["docker", "ps", "-a", "--format", fmt])
    rows = []
    for line in raw.splitlines():
        parts = line.split("\t")
        if len(parts) != 3:
            continue
        name, image, status = parts
        if not re.search(r"stoa|chainweb|kadena|homunculus", f"{name} {image}", re.I):
            continue
        # The explorer's own containers match on "homunculus" but are not
        # chainweb nodes; they have their own panel.
        if name.startswith("explorer_"):
            continue
        envs = sh(["docker", "inspect", name, "--format",
                   "{{range .Config.Env}}{{println .}}{{end}}"])
        ev = dict(l.split("=", 1) for l in envs.splitlines() if "=" in l)
        network = ev.get("CHAINWEB_VERSION", "")
        svc = ev.get("SERVICE_PORT", "")
        # The host port the service API is published on, if any.
        host_port = ""
        for pl in sh(["docker", "port", name]).splitlines():
            m = re.search(r":(\d+)$", pl.strip())
            if m and svc and pl.startswith(svc):
                host_port = m.group(1)
                break
        if not host_port:
            for pl in sh(["docker", "port", name]).splitlines():
                m = re.search(r":(\d+)$", pl.strip())
                if m:
                    host_port = m.group(1)
        rows.append({
            "name": name, "image": image, "status": status,
            "network": network, "port": host_port,
            "mock": name == MOCK_NAME,
        })
    rows.sort(key=lambda r: (not r["mock"], r["name"]))
    return rows



# A container's own CHAINWEB_VERSION is the cheapest answer, but the upstream
# kadena image does not set it, so fall back to asking the node which network
# it serves: the version name is a path segment, and only the right one answers.
CANDIDATE_NETWORKS = ("mainnet01", "testnet04", "stoa", "development",
                      "recap-development")


def probe_heights(rows: list[dict]) -> None:
    """Resolve each row's network (if unknown) and heights, by asking the node."""
    def one(r: dict) -> None:
        r["heights"] = {}
        if "Up" not in r["status"]:
            return
        ports = list(dict.fromkeys(
            re.findall(r":(\d+)$", sh(["docker", "port", r["name"]]), re.M)))
        nets = [r["network"]] if r["network"] else [
            n for n in CANDIDATE_NETWORKS if n != MOCK_NETWORK]
        for p in ports:
            for net in nets:
                h = heights(cut(f"http://127.0.0.1:{p}/chainweb/0.0/{net}",
                                timeout=4.0))
                if h:
                    r["heights"] = h
                    r["network"] = net
                    r["probed_port"] = p
                    return
        # Answered nothing on any port: not a chainweb node (a proxy, say).
        if not r["network"]:
            r["not_a_node"] = True

    ts = [threading.Thread(target=one, args=(r,)) for r in rows]
    for t in ts:
        t.start()
    for t in ts:
        t.join(timeout=12)


def manifest() -> dict:
    """The clone manifest written by `homunculus.sh clone`."""
    f = HOM_ROOT / "manifest.txt"
    out: dict = {"present": False}
    if not f.is_file():
        return out
    txt = f.read_text(encoding="utf-8", errors="replace")
    out["present"] = True
    out["raw"] = txt
    for key in ("cloned_at", "source_node", "backup_id", "mock_network"):
        m = re.search(rf"^{key}\s*:\s*(.+)$", txt, re.M)
        if m:
            out[key] = m.group(1).strip()
    hs = {int(c): int(h) for c, h in re.findall(r"chain (\d+) (\d+)", txt)}
    if hs:
        out["clone_heights"] = hs
        out["clone_min"] = min(hs.values())
    return out


def explorer_state() -> dict:
    """Container states plus the indexer's own view of where it has got to."""
    out: dict = {
        "frontend_url": f"http://127.0.0.1:{EXPLORER_FRONTEND_PORT}",
        "api_url": f"http://127.0.0.1:{EXPLORER_BACKEND_PORT}",
        "containers": {}, "up": False, "sync": None,
    }
    running = set(sh(["docker", "ps", "--format", "{{.Names}}"]).splitlines())
    known = set(sh(["docker", "ps", "-a", "--format", "{{.Names}}"]).splitlines())
    for role, name in EXPLORER_CONTAINERS.items():
        out["containers"][role] = ("running" if name in running
                                   else "stopped" if name in known else "absent")
    out["up"] = out["containers"].get("backend") == "running"
    if not out["up"]:
        return out
    try:
        with urllib.request.urlopen(
                f"{out['api_url']}/api/v1/stats/sync", timeout=6) as r:
            s = json.loads(r.read().decode())
        # NOTE: this API's `blocksBehind` compares a COUNT of indexed blocks to
        # the node's total height. With a start height we deliberately skipped
        # everything below the clone, so that figure is meaningless here and is
        # not surfaced. indexedHeight vs nodeTipHeight is the honest comparison.
        out["sync"] = {k: s.get(k) for k in
                       ("indexedHeight", "nodeTipHeight", "indexedBlocks",
                        "chainCount")}
    except Exception:
        out["sync"] = None          # backend up but not serving yet
    return out


def du(path: Path) -> str:
    if not path.exists():
        return ""
    return (sh(["sudo", "du", "-sh", str(path)], timeout=60).split() or [""])[0]


# --------------------------------------------------------------------------- #
# jobs
# --------------------------------------------------------------------------- #

def start_job(action: str, height: str | None = None,
              name: str | None = None) -> str:
    argv = list(ALLOWED_ACTIONS[action])
    if height and action in HEIGHT_ACTIONS:
        argv.append(height)      # already validated against HEIGHT_RE
    if name and action in NAME_ACTIONS:
        argv.append(name)        # already validated against NAME_RE
    jid = uuid.uuid4().hex[:12]
    JOBS_DIR.mkdir(parents=True, exist_ok=True)
    log = JOBS_DIR / f"{jid}.log"
    with _jobs_lock:
        _jobs[jid] = {"id": jid, "action": action, "state": "running",
                      "started": time.time(), "log": str(log), "rc": None}

    def run() -> None:
        with open(log, "w", encoding="utf-8") as fh:
            fh.write(f"$ homunculus.sh {' '.join(argv)}\n\n")
            fh.flush()
            try:
                p = subprocess.Popen(["bash", HOM_SH, *argv],
                                     stdout=fh, stderr=subprocess.STDOUT)
                rc = p.wait()
            except Exception as e:                      # noqa: BLE001
                fh.write(f"\nfailed to launch: {e}\n")
                rc = 127
        with _jobs_lock:
            _jobs[jid]["state"] = "done" if rc == 0 else "failed"
            _jobs[jid]["rc"] = rc

    threading.Thread(target=run, daemon=True).start()
    return jid


def job_view(jid: str) -> dict:
    with _jobs_lock:
        j = dict(_jobs.get(jid) or {})
    if not j:
        return {"error": "no such job"}
    try:
        txt = Path(j["log"]).read_text(encoding="utf-8", errors="replace")
    except Exception:
        txt = ""
    # strip ANSI so the browser shows plain text
    j["output"] = re.sub(r"\x1b\[[0-9;]*m", "", txt)[-20000:]
    return j


def any_job_running() -> str | None:
    with _jobs_lock:
        for j in _jobs.values():
            if j["state"] == "running":
                return j["id"]
    return None


# --------------------------------------------------------------------------- #
# status
# --------------------------------------------------------------------------- #

def checkpoints() -> list[dict]:
    """Every named checkpoint, newest first — name, height, when, size.

    Read off the directory rather than a registry, so a checkpoint deleted with
    `rm -rf` simply stops being listed. A registry would outlive its directory
    and offer a rollback to something that is not there — the same rot the Pact
    side's `_patronslots.py` was fixed for.
    """
    root = HOM_ROOT / "checkpoints"
    if not root.is_dir():
        return []
    out = []
    for d in sorted(root.iterdir()):
        if not (d / "0").is_dir():
            continue                      # half-written or not a checkpoint
        meta = {}
        f = d / "meta.txt"
        if f.is_file():
            for line in f.read_text().splitlines():
                if "=" in line:
                    k, _, v = line.partition("=")
                    meta[k] = v
        out.append({"name": d.name,
                    "height": meta.get("height", "?"),
                    "taken": meta.get("taken", "?"),
                    "size": du(d)})
    out.sort(key=lambda r: r["taken"], reverse=True)
    return out


def status() -> dict:
    cfg = env_file()
    rows = container_rows()
    probe_heights(rows)
    mock = next((r for r in rows if r["mock"]), None)
    man = manifest()

    mock_heights = (mock or {}).get("heights", {})
    progress = None
    if mock_heights and man.get("clone_heights"):
        mined = sum(max(0, mock_heights.get(c, 0) - h)
                    for c, h in man["clone_heights"].items())
        progress = {"blocks_mined_since_clone": mined,
                    "min_height": min(mock_heights.values()),
                    "max_height": max(mock_heights.values())}

    image = sh(["docker", "image", "inspect", MOCK_IMAGE,
                "--format", "{{.Created}}"])
    return {
        "now": time.time(),
        "network": MOCK_NETWORK,
        "mock_url": f"http://127.0.0.1:{MOCK_PORT}",
        "pact_base": f"http://127.0.0.1:{MOCK_PORT}/chainweb/0.0/{MOCK_NETWORK}",
        "image": {"name": MOCK_IMAGE, "created": image, "present": bool(image)},
        "snapshot": {"present": (HOM_ROOT / "snapshot" / "0").is_dir(),
                     "size": du(HOM_ROOT / "snapshot")},
        "run": {"present": (HOM_ROOT / "run" / "0").is_dir()},
        "checkpoints": checkpoints(),
        "manifest": man,
        "nodes": rows,
        "mock": mock,
        "progress": progress,
        "explorer": explorer_state(),
        "busy": any_job_running(),
        "source": {"container": cfg.get("SRC_CONTAINER", ""),
                   "network": cfg.get("SRC_NETWORK", "stoa")},
    }


# --------------------------------------------------------------------------- #
# http
# --------------------------------------------------------------------------- #

class Handler(BaseHTTPRequestHandler):
    server_version = "homunculus-dashboard"

    def log_message(self, fmt, *a):   # quieter
        if "/api/" not in (self.path or ""):
            super().log_message(fmt, *a)

    def _send(self, code: int, body: bytes, ctype: str) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _json(self, obj, code: int = 200) -> None:
        self._send(code, json.dumps(obj, default=str).encode(),
                   "application/json; charset=utf-8")

    def do_GET(self) -> None:                                    # noqa: N802
        p = (self.path or "/").split("?")[0]
        if p == "/":
            self._send(200, PAGE.encode(), "text/html; charset=utf-8")
        elif p in ("/health", "/api/health"):
            # The LocalHost aggregator only TCP-probes the port, but "listening"
            # is weaker than "serving": answer with the one fact that makes the
            # dot meaningful -- whether the mocknet node is actually up.
            m = next((r for r in container_rows() if r["name"] == MOCK_NAME), None)
            self._json({
                "status": "ok",
                "network": MOCK_NETWORK,
                "mocknet": "running" if (m and m["status"].startswith("Up"))
                           else ("stopped" if m else "absent"),
            })
        elif p == "/api/status":
            self._json(status())
        elif p.startswith("/api/job/"):
            self._json(job_view(p.rsplit("/", 1)[-1]))
        else:
            self._json({"error": "not found"}, 404)

    def do_POST(self) -> None:                                   # noqa: N802
        p = (self.path or "/").split("?")[0]
        if not p.startswith("/api/action/"):
            return self._json({"error": "not found"}, 404)
        action = p.rsplit("/", 1)[-1]
        if action not in ALLOWED_ACTIONS:
            return self._json({"error": f"unknown action {action!r}"}, 400)
        height = None
        name = None
        try:
            n = int(self.headers.get("Content-Length") or 0)
            if n:
                body = json.loads(self.rfile.read(n).decode() or "{}")
                raw = str(body.get("height") or "").strip()
                if raw:
                    if not HEIGHT_RE.match(raw):
                        return self._json({"error": "height must be digits"}, 400)
                    height = raw
                rawn = str(body.get("name") or "").strip()
                if rawn:
                    if not NAME_RE.match(rawn):
                        return self._json(
                            {"error": "name: letters, digits, . _ - only (max 40)"}, 400)
                    name = rawn
        except Exception:
            return self._json({"error": "bad request body"}, 400)
        # ROLLBACK WITHOUT A NAME IS REFUSED RATHER THAN DEFAULTED. There is no
        # sensible default: "the most recent" is a guess about intent, and the
        # operation discards blocks.
        if action == "rollback" and not name:
            return self._json({"error": "rollback needs a checkpoint name"}, 400)
        busy = any_job_running()
        if busy:
            return self._json({"error": "another job is running",
                               "job": busy}, 409)
        self._json({"job": start_job(action, height, name)})


PAGE = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Homunculus</title>
<style>
  :root{
    --bg:#0e1116; --panel:#161b22; --line:#2a313c; --fg:#e6edf3;
    --dim:#8b949e; --ok:#3fb950; --warn:#d29922; --bad:#f85149;
    --accent:#58a6ff; --mono:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;
  }
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--fg);
       font:14px/1.5 ui-sans-serif,system-ui,-apple-system,sans-serif}
  header{padding:18px 20px;border-bottom:1px solid var(--line);
         display:flex;align-items:baseline;gap:14px;flex-wrap:wrap}
  h1{margin:0;font-size:18px;letter-spacing:.3px}
  .sub{color:var(--dim);font:12px var(--mono)}
  main{padding:20px;display:grid;gap:18px;max-width:1180px}
  .panel{background:var(--panel);border:1px solid var(--line);border-radius:8px;
         padding:16px 18px}
  .panel h2{margin:0 0 12px;font-size:13px;text-transform:uppercase;
            letter-spacing:.09em;color:var(--dim);font-weight:600}
  table{width:100%;border-collapse:collapse;font:13px var(--mono)}
  th{text-align:left;color:var(--dim);font-weight:500;padding:5px 10px 5px 0;
     border-bottom:1px solid var(--line);font-size:11px;text-transform:uppercase;
     letter-spacing:.06em}
  td{padding:6px 10px 6px 0;border-bottom:1px solid #1d2229;vertical-align:top}
  tr:last-child td{border-bottom:0}
  .mockrow td{background:#11213a}
  .pill{display:inline-block;padding:1px 7px;border-radius:999px;font-size:11px;
        border:1px solid var(--line)}
  .ok{color:var(--ok);border-color:#1f4a2a}
  .warn{color:var(--warn);border-color:#4a3c13}
  .bad{color:var(--bad);border-color:#5c2220}
  .dim{color:var(--dim)}
  .num{font-variant-numeric:tabular-nums}
  .chains{display:flex;gap:6px;flex-wrap:wrap;margin-top:4px}
  .chain{font:11px var(--mono);background:#0e1420;border:1px solid var(--line);
         border-radius:4px;padding:2px 6px}
  .chain b{color:var(--accent);font-weight:600}
  .actions{display:flex;gap:10px;flex-wrap:wrap;align-items:center}
  button{font:13px/1 inherit;padding:9px 14px;border-radius:6px;cursor:pointer;
         border:1px solid var(--line);background:#21262d;color:var(--fg)}
  button:hover:not(:disabled){border-color:#3d4450;background:#283039}
  button:disabled{opacity:.45;cursor:not-allowed}
  button.primary{background:#1f6feb;border-color:#1f6feb;color:#fff;font-weight:600}
  button.primary:hover:not(:disabled){background:#2b7bf5}
  button.danger{color:var(--bad)}
  pre{margin:12px 0 0;background:#0a0d12;border:1px solid var(--line);
      border-radius:6px;padding:12px;font:12px/1.45 var(--mono);
      max-height:340px;overflow:auto;white-space:pre-wrap;color:#c9d1d9}
  .kv{display:grid;grid-template-columns:auto 1fr;gap:4px 16px;
      font:12px var(--mono)}
  .kv dt{color:var(--dim)}
  .kv dd{margin:0}
  .note{color:var(--dim);font-size:12px;margin-top:10px}
  code{font:12px var(--mono);color:var(--accent)}
</style></head><body>
<header>
  <h1>Homunculus</h1>
  <span class="sub" id="hdr">connecting…</span>
</header>
<main>
  <section class="panel">
    <h2>Nodes on this machine</h2>
    <table id="nodes"><thead><tr>
      <th>container</th><th>network</th><th>status</th><th>port</th>
      <th>heights</th></tr></thead><tbody></tbody></table>
    <div class="note">The mocknet row is highlighted. Heights come from each
      node's own <code>/cut</code>, so a figure here means that node answered.</div>
  </section>

  <section class="panel">
    <h2>Mocknet</h2>
    <dl class="kv" id="mockkv"></dl>
    <div class="chains" id="mockchains"></div>
  </section>

  <section class="panel">
    <h2>Actions</h2>
    <div class="actions">
      <button class="primary" data-a="clone" id="b-clone">Clone live → snapshot</button>
      <button data-a="up"    id="b-up">Start mocknet</button>
      <button data-a="reset" id="b-reset">Reset to snapshot</button>
      <button data-a="down"  id="b-down" class="danger">Stop</button>
      <span class="dim" id="busy"></span>
    </div>
    <div class="note">
      <b>Clone</b> takes a live backup through the node's own backup API — the
      source node keeps running — then copies it to a pristine snapshot.
      <b>Start</b> makes a working copy of that snapshot and runs the mocknet on
      it, so <b>Reset</b> rewinds to the cloned height without cloning again.
    </div>
    <pre id="log" hidden></pre>
  </section>

  <section class="panel">
    <h2>Homunculus Explorer</h2>
    <dl class="kv" id="expkv"></dl>
    <div class="chains" id="expsvc"></div>
    <div class="actions" style="margin-top:14px">
      <label class="dim" style="font:12px var(--mono)">index from
        <input id="exph" inputmode="numeric" pattern="[0-9]*" size="9"
               style="font:12px var(--mono);background:#0a0d12;color:var(--fg);
                      border:1px solid var(--line);border-radius:5px;
                      padding:7px 8px;width:100px;margin-left:6px">
      </label>
      <button class="primary" data-a="explorer-up"  id="b-explorer-up">Start explorer</button>
      <button data-a="explorer-reset" id="b-explorer-reset">Re-index from height</button>
      <button data-a="explorer-down"  id="b-explorer-down" class="danger">Stop explorer</button>
    </div>
    <div class="note">
      The height defaults to the <b>clone height</b>, which is what you want:
      the mocknet's inherited history is the live chain's, already indexed by
      the real explorer. <b>Re-index</b> discards the explorer's database and
      starts again from the height in the box — a start height only applies to
      a chain with no rows, so re-indexing lower or higher means starting over.
      It does not touch the mocknet chain.
    </div>
  </section>

  <section>
    <h2>Checkpoints</h2>
    <div class="actions">
      <input id="ckptname" placeholder="name (default: the block height)" style="min-width:16rem">
      <button class="primary" data-a="checkpoint" id="b-checkpoint">Checkpoint this chain</button>
    </div>
    <div id="ckpts" class="dim">&#8230;</div>
    <div class="note">
      A checkpoint is the chain <b>at a height you marked</b>, and rolling back to
      one is how you retry a test without redeploying what is under it.
      <b>Reset</b> above is a different thing: it returns to the pristine clone and
      discards every contract deployed since.
      <br><br>
      Taking one and rolling back both <b>stop the node</b> for the length of a
      copy (about 7&nbsp;GB), then start it again. Rolling back discards every
      block mined since the checkpoint &mdash; the chain re-mines forward from it,
      so the request keys of the discarded blocks are gone for good &mdash; and
      re-indexes the explorer, which would otherwise be describing blocks that no
      longer exist.
      <br><br>
      This is a restore, not a rewind: Chainweb has no operator-facing &ldquo;rewind
      to height&rdquo;, so you can only return to a block you marked in advance.
    </div>
  </section>
</main>
<script>
const $ = s => document.querySelector(s);
let pollJob = null;

function pill(txt, cls){ return `<span class="pill ${cls||''}">${txt}</span>`; }

function renderNodes(s){
  const tb = $('#nodes tbody');
  tb.innerHTML = (s.nodes||[]).map(n=>{
    const up = /^Up/.test(n.status);
    const hs = n.heights||{};
    const ks = Object.keys(hs).map(Number).sort((a,b)=>a-b);
    const span = ks.length
      ? (()=>{const v=ks.map(k=>hs[k]);const lo=Math.min(...v),hi=Math.max(...v);
              return lo===hi?`${lo}`:`${lo}–${hi}`;})()
      : '<span class="dim">—</span>';
    return `<tr class="${n.mock?'mockrow':''}">
      <td>${n.name}</td>
      <td>${n.network || (n.not_a_node
            ? '<span class="dim">not a node</span>'
            : '<span class="dim">?</span>')}</td>
      <td>${pill(up?'up':'down', up?'ok':'bad')} <span class="dim">${n.status}</span></td>
      <td class="num">${n.port||'<span class="dim">—</span>'}</td>
      <td class="num">${span}</td></tr>`;
  }).join('') || '<tr><td colspan="5" class="dim">no containers found</td></tr>';
}

function renderMock(s){
  const m = s.mock, man = s.manifest||{}, pr = s.progress;
  const up = m && /^Up/.test(m.status);
  const rows = [
    ['network', s.network],
    ['node url', `<code>${s.mock_url}</code>`],
    ['state', up ? pill('running','ok')
                 : (m ? pill(m.status,'warn') : pill('not started','warn'))],
    ['image', s.image.present ? `present <span class="dim">(${s.image.created})</span>`
                              : pill('MISSING — run build','bad')],
    ['snapshot', s.snapshot.present
        ? `present <span class="dim">${s.snapshot.size||''}</span>`
        : pill('none — run clone','warn')],
  ];
  if (man.present){
    rows.push(['cloned at', `<span class="dim">${man.cloned_at||'?'}</span>`]);
    rows.push(['cloned from', `${man.source_node||'?'} <span class="dim">(${man.backup_id||''})</span>`]);
    if (man.clone_min!=null) rows.push(['clone height', `<span class="num">${man.clone_min}</span>`]);
  }
  if (pr) rows.push(['mined since clone',
      `<span class="num">${pr.blocks_mined_since_clone}</span> blocks
       <span class="dim">(now ${pr.min_height}–${pr.max_height})</span>`]);
  $('#mockkv').innerHTML = rows.map(([k,v])=>`<dt>${k}</dt><dd>${v}</dd>`).join('');

  const hs = (m&&m.heights)||{}, cl = man.clone_heights||{};
  $('#mockchains').innerHTML = Object.keys(hs).map(Number).sort((a,b)=>a-b)
    .map(c=>{const d = cl[c]!=null ? hs[c]-cl[c] : null;
      return `<span class="chain">${c}: <b>${hs[c]}</b>${
        d!=null?` <span class="dim">+${d}</span>`:''}</span>`;}).join('');
}

function renderExplorer(s){
  const e = s.explorer||{}, c = e.containers||{}, sy = e.sync;
  const dot = v => v==='running' ? pill(v,'ok')
                 : v==='stopped' ? pill(v,'warn') : pill(v||'absent','bad');
  const rows = [
    ['state', e.up ? pill('running','ok') : pill('not running','warn')],
    ['ui', `<a href="${e.frontend_url}" target="_blank" style="color:var(--accent)">${e.frontend_url}</a>`],
    ['api', `<code>${e.api_url}</code>`],
  ];
  if (sy){
    rows.push(['indexed height', `<span class="num">${sy.indexedHeight}</span>`]);
    rows.push(['node tip', `<span class="num">${sy.nodeTipHeight}</span>`]);
    rows.push(['indexed blocks', `<span class="num">${sy.indexedBlocks}</span>
        <span class="dim">across ${sy.chainCount} chains</span>`]);
  } else if (e.up){
    rows.push(['sync', '<span class="dim">backend up, API not answering yet</span>']);
  }
  $('#expkv').innerHTML = rows.map(([k,v])=>`<dt>${k}</dt><dd>${v}</dd>`).join('');
  $('#expsvc').innerHTML = Object.keys(c).map(k=>
      `<span class="chain">${k}: ${dot(c[k])}</span>`).join('');

  // Default the height box to the clone height, but never fight the user.
  const box = $('#exph');
  if (!box.value && s.manifest && s.manifest.clone_min!=null)
    box.value = s.manifest.clone_min;
}

function setBusy(s){
  const busy = !!s.busy || !!pollJob;
  ['clone','up','reset','down',
   'explorer-up','explorer-reset','explorer-down'].forEach(a=>{
     const b = $('#b-'+a); if (b) b.disabled = busy;
   });
  $('#b-up').disabled = busy || !s.snapshot.present || !s.image.present;
  $('#b-reset').disabled = busy || !s.snapshot.present || !s.image.present;
  // The explorer reaches the node over the mocknet's own docker network, so
  // it cannot start before the node has created it.
  const noMock = !s.mock || !/^Up/.test(s.mock.status);
  $('#b-explorer-up').disabled = busy || noMock;
  $('#b-explorer-reset').disabled = busy || noMock;
  $('#busy').textContent = busy ? 'a job is running…' : '';
}

async function refresh(){
  try{
    const s = await (await fetch('/api/status')).json();
    $('#hdr').textContent =
      `${s.source.container||'?'} → ${s.network} · ${new Date().toLocaleTimeString()}`;
    renderNodes(s); renderMock(s); renderExplorer(s); renderCkpts(s.checkpoints); setBusy(s);
    if (s.busy && !pollJob) watch(s.busy);
  }catch(e){ $('#hdr').textContent = 'dashboard unreachable'; }
}

async function watch(jid){
  pollJob = jid;
  $('#log').hidden = false;
  const tick = async () => {
    const j = await (await fetch('/api/job/'+jid)).json();
    $('#log').textContent = j.output || '';
    $('#log').scrollTop = $('#log').scrollHeight;
    if (j.state === 'running'){ setTimeout(tick, 1200); }
    else {
      pollJob = null;
      $('#log').textContent += `\n[${j.state}${j.rc!=null?' rc='+j.rc:''}]`;
      refresh();
    }
  };
  tick();
}

function renderCkpts(list){
  const el = $('#ckpts');
  if (!list || !list.length){
    el.innerHTML = '<span class="dim">none yet \u2014 take one before a test run</span>';
    return;
  }
  el.innerHTML = list.map(c =>
    `<div class="row">
       <span class="pill">block ${c.height}</span>
       <b>${esc(c.name)}</b>
       <span class="dim">${esc(c.taken)} \u00b7 ${esc(c.size||'?')}</span>
       <button data-roll="${esc(c.name)}">Roll back to this</button>
     </div>`).join('');
  el.querySelectorAll('button[data-roll]').forEach(b=>{
    b.addEventListener('click', ()=> rollback(b.dataset.roll));
  });
}

/* ESCAPED BECAUSE IT IS INTERPOLATED INTO HTML. The name is operator-supplied
   and server-validated, so nothing dangerous can reach here today — escaping
   anyway costs nothing and does not depend on a validator two processes away
   staying exactly as strict as it is now. */
function esc(t){ return String(t==null?'':t).replace(/[&<>"']/g,
  c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }

async function rollback(name){
  if (!confirm('Roll back to "'+name+'"?\n\nEvery block mined since is discarded and '
             + 'the chain re-mines forward from it. The explorer is re-indexed.')) return;
  const r = await fetch('/api/action/rollback', {
    method:'POST', headers:{'Content-Type':'application/json'},
    body: JSON.stringify({name})});
  const j = await r.json();
  if (j.job) watch(j.job); else alert(j.error||'failed');
  refresh();
}

document.querySelectorAll('button[data-a]').forEach(b=>{
  b.addEventListener('click', async ()=>{
    const a = b.dataset.a;
    const CONFIRM = {
      'clone': 'Take a fresh backup of the live node and replace the snapshot?',
      'reset': 'Discard the mocknet chain and rewind to the cloned height?',
      'down':  'Stop the mocknet node?',
      'explorer-reset': 'Discard the explorer database and re-index from scratch?',
      'explorer-down':  'Stop the explorer? (its database is kept)',
    };
    if (CONFIRM[a] && !confirm(CONFIRM[a])) return;

    let body = {};
    if (a==='checkpoint'){
      const n = ($('#ckptname').value||'').trim();
      if (n && !/^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$/.test(n)){
        alert('name: letters, digits, . _ - only (max 40)'); return; }
      if (n) body.name = n;
    }
    if (a==='explorer-up' || a==='explorer-reset'){
      const h = ($('#exph').value||'').trim();
      if (h && !/^[0-9]{1,12}$/.test(h)){ alert('height must be digits'); return; }
      if (h) body.height = h;
    }
    const r = await fetch('/api/action/'+a, {
      method:'POST',
      headers:{'Content-Type':'application/json'},
      body: JSON.stringify(body)});
    const j = await r.json();
    if (j.job) watch(j.job); else alert(j.error||'failed');
    refresh();
  });
});

refresh(); setInterval(()=>{ if(!pollJob) refresh(); }, 5000);
</script></body></html>
"""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__ or "")
    ap.add_argument("--port", type=int, default=19850)
    ap.add_argument("--bind", default="127.0.0.1",
                    help="loopback by default; this panel has no auth")
    args = ap.parse_args()

    global MOCK_NAME, MOCK_IMAGE, MOCK_NETWORK, MOCK_PORT
    cfg = env_file()
    MOCK_NAME = cfg.get("HOM_CONTAINER", "homunculus-node")
    MOCK_IMAGE = cfg.get("HOM_IMAGE", "stoa-node-homunculus:local")
    MOCK_NETWORK = cfg.get("HOM_NETWORK", "homunculus")
    MOCK_PORT = cfg.get("HOM_SERVICE_PORT", "19848")

    if args.bind != "127.0.0.1":
        print(f"WARNING: binding {args.bind} exposes an unauthenticated panel "
              f"that can clone databases and start containers.")
    srv = ThreadingHTTPServer((args.bind, args.port), Handler)
    print(f"Homunculus dashboard on http://{args.bind}:{args.port}")
    print(f"  mocknet   {MOCK_NETWORK} via {MOCK_NAME} on :{MOCK_PORT}")
    print(f"  driving   {HOM_SH}")
    print(f"  tunnel    ssh -N -L {args.port}:127.0.0.1:{args.port} ancientintel")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


MOCK_NAME = "homunculus-node"
MOCK_IMAGE = "stoa-node-homunculus:local"
MOCK_NETWORK = "homunculus"
MOCK_PORT = "19848"

if __name__ == "__main__":
    raise SystemExit(main())
