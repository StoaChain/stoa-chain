# Handoff: register the Homunculus dashboard in the LocalHost aggregator

**To:** whoever maintains the **LocalHost aggregator** (`/z/LocalHost`, the `server.mjs` + `registry.json` that render the LocalHost panel).
**From:** StoaChain / `_infra/stoa-chain`.
**Goal:** give Homunculus the next free position — **port 3021** — so the mocknet control panel shows up beside the other projects with a health dot and Start/Stop.

Nothing is needed beyond a registry entry. It is a plain spawned project, not a systemd service, so this is simpler than the OmniRoute case: no unit, no polkit rule, no privileged wiring.

---

## What Homunculus is

The **StoaChain mocknet**. It clones the live chain's database out of a running fleet node, starts a second chainweb node on that clone under a *different network name* with proof-of-work compiled off, and mines it forward on its own. That gives a throwaway copy of mainnet — real accounts, real guards, real rows — to deploy a `coin` upgrade against and watch whether ten chains keep producing blocks.

It exists because `coin.coinbase` runs unattended on every block: if it aborts, block production stops, and a halted chain cannot accept its own repair because a transaction needs a block. StoaChain lost ~16 hours and took a fleet-wide rollback to exactly that on 2026-11-09.

The thing being registered here is its **dashboard** — the control panel that lists the chainweb nodes on the box, shows the mocknet's state against its clone manifest, and drives clone/start/reset/stop.

---

## Registry entry

Paste into `registry.json` under `projects`, after `mvx-nft-tool` (3020):

```json
{
  "key": "homunculus",
  "name": "Homunculus (StoaChain mocknet)",
  "group": "StoaChain",
  "port": 3021,
  "dir": "/home/ancientbox/ClaudeWS/StoaChain/_infra/stoa-chain/docs/stoa/homunculus",
  "type": "unknown",
  "managed": true,
  "autostart": false,
  "dev": "python3 dashboard.py --port 3021",
  "live": "",
  "liveExtra": [],
  "description": "Control panel for the StoaChain mocknet. Lists every chainweb container on this box with its network and live per-chain heights — the four stoa fleet slaves, the Kadena mainnet01 node, and the mocknet itself — then drives the mocknet through four buttons: clone the live chain into a pristine snapshot (via the node's own backup API, source node keeps running), start a node on a working copy of that snapshot, reset to the snapshot, stop. Long actions run as background jobs whose log streams into the page. A container's network comes from its CHAINWEB_VERSION when it sets one; the upstream kadena image does not, so the dashboard asks the node instead — the version name is a URL path segment and only the right one answers /cut. Stdlib-only Python, no install step, no build. The mocknet node it controls serves its own chainweb API on 127.0.0.1:19848 under network name 'homunculus'; that is a docker container, not a registry entry. Loopback-only by design: it runs docker and sudo operations on node databases, so it must never reach the LAN. See docs/stoa/homunculus/README.md in the stoa-chain repo."
}
```

`dir` is absolute on purpose — it sits deep inside the stoa-chain repo rather than at the top of the ClaudeWS project tree, the same reason `curve-search-gui` uses an absolute path.

### And the two explorer positions, 3022 and 3023

The **Homunculus Explorer** is StoaExplorer pointed at the mocknet. It is a docker-compose stack, and the dashboard above starts and stops it — so these two entries exist to give it a place in the panel and to make its ports mirrorable, not because the panel should spawn it. **Set `managed: false` on both**: starting them belongs to the dashboard, which knows the clone height to index from.

```json
{
  "key": "homunculus-explorer",
  "name": "Homunculus Explorer",
  "group": "StoaChain",
  "port": 3022,
  "dir": "/home/ancientbox/ClaudeWS/StoaChain/seers/StoaExplorer",
  "type": "node",
  "managed": false,
  "dev": "",
  "live": "",
  "liveExtra": [],
  "description": "StoaExplorer pointed at the Homunculus mocknet instead of the live chain — same codebase as the real StoaChain explorer, its own database, branded 'Homunculus Explorer' in the header so the two cannot be confused at a glance. Indexes from the mocknet's CLONE HEIGHT rather than genesis (SYNC_START_HEIGHT), so it fills in seconds instead of backfilling 816k blocks x 10 chains. Started and stopped from the Homunculus dashboard on 3021, which passes the height from the clone manifest; do not spawn it from here, it would not know the height. Docker stack: explorer_{backend,frontend,postgres,redis}_homunculus_dev, compose project homunculus-explorer."
},
{
  "key": "homunculus-explorer-api",
  "name": "Homunculus Explorer API",
  "group": "StoaChain",
  "port": 3023,
  "dir": "/home/ancientbox/ClaudeWS/StoaChain/seers/StoaExplorer",
  "type": "node",
  "managed": false,
  "dev": "",
  "live": "",
  "liveExtra": [],
  "description": "Backend for the Homunculus Explorer. Registered because the frontend calls it FROM THE BROWSER (VITE_API_URL), so it has to be reachable wherever the UI is — including through the tunnel. Health at /health, indexer state at /api/v1/stats/sync. Not spawned from here; the Homunculus dashboard owns its lifecycle."
}
```

A note on what 3023's `/api/v1/stats/sync` reports: with a start height the explorer deliberately holds none of the blocks below the clone, so a naive "blocks behind" would read in the millions. That is fixed on our side — the denominator now excludes the skipped blocks — but if you ever surface those figures elsewhere, compare **indexed height against node tip**, never a block count against a height.

`autostart` is `false` because the panel carries buttons that clone databases and discard chains. It is harmless until clicked (everything on load is read-only), so flip it to `true` if you would rather always have the fleet view available — your call, not a constraint from our side.

---

## Status and health

The aggregator's `probePort` TCP check is sufficient. If you want a dot that means *serving* rather than merely *listening*, there is a health endpoint:

```
GET http://127.0.0.1:3021/health
→ {"status":"ok","network":"homunculus","mocknet":"running"}
```

`mocknet` is `running` | `stopped` | `absent`. Note the distinction: the dashboard being up says nothing about the mocknet node being up, which is exactly why the field is there — a green dot on this entry means the panel is serving, not that a mocknet exists.

Start/Stop/Restart need no special handling: it is an ordinary spawned process on its port, so the existing spawn/kill path works unchanged.

---

## Ports it relates to, which are NOT registry entries

| Port | What | Managed by |
|---|---|---|
| `19848` | the mocknet chainweb node's service API, network `homunculus` | docker (`homunculus-node`), started by the dashboard |
| `18485`–`18488` | the four live stoa fleet slaves | docker, long-running |
| `31848` | the Kadena `mainnet01` node | docker, long-running |

Only **3021** belongs in the registry. The rest are containers the dashboard reports on; do not add them as projects or the panel will try to spawn them.

---

## Currently running

Already up on 3021 on the box, started by hand pending this registration:

```
cd /home/ancientbox/ClaudeWS/StoaChain/_infra/stoa-chain/docs/stoa/homunculus
python3 dashboard.py --port 3021
```

Once the aggregator owns it, kill the hand-started one first — find it by listener rather than by name, because a `pkill -f` pattern matches the shell carrying the pattern:

```bash
kill "$(ss -ltnpH 'sport = :3021' | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)"
```

---

## Test checklist

- [ ] Homunculus appears in the LocalHost panel under **StoaChain** with a green dot when up.
- [ ] The page lists the four `stoa-node-slave-00x` containers with live heights, `kadena-ce-node` as `mainnet01`, and `kadena-gzip-proxy` as *not a node*.
- [ ] **Stop** → dot goes grey, `:3021` stops answering. The mocknet node keeps running — stopping the panel does not stop the chain.
- [ ] **Start** → dot green within ~2 s, `/health` returns `status: ok`.
- [ ] Reachable from Windows only through the tunnel (`ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -N -L 3021:127.0.0.1:3021 ancientintel`) — it must not answer on the LAN.
      If that `ssh` **times out** rather than connecting, the box's WAN
      address moved on an ISP reconnect and `bytales.duckdns.org` is up to
      five minutes stale — not a dashboard fault. On the same LAN go direct:
      `-p 22222 ancientbox@192.168.178.22`.
