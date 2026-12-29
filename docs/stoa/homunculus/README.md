# Homunculus — the StoaChain mocknet

Clone the live chain's **database** into an isolated single node that mines on
CPU, deploy a `coin` round against it, and watch whether ten chains keep moving.

This is the node half of the tier of testing described in
`OuroborosNetwork/_onchain/Ouronet/OuronetInformational/HOW-MOCKNET-TESTING-WORKS.md`.
That document says *why*; this one says *how*, and records the facts about
chainweb that constrain it.

> **Why it exists.** `coin.coinbase` is the only code in the system that runs
> unattended on every block, called by the miner rather than a user. If it
> aborts, block production stops — and a halted chain cannot accept its own
> repair, because a transaction needs a block. StoaChain paid for that once:
> 2026-11-09, ~16 hours, a fleet-wide rollback, over one added schema column
> read on the coinbase path. A REPL cannot catch it, because a REPL has no
> block production to stop.

---

## 1. Quick start

Everything runs on **AncientIntel**, where the fleet nodes and the Docker build
cache already live.

```bash
ssh ancientintel
/Homunculus/bin/homunculus.sh doctor     # preflight — source node, disk, ports
/Homunculus/bin/homunculus.sh all        # the button: clone -> build -> up -> watch
```

| command | what it does |
|---|---|
| `doctor` | source node reachable, backup API on, disk, ports, image, snapshot |
| `clone` | live backup → pristine snapshot. **The live node stays up.** `--from DIR` copies another instance's snapshot |
| `hclone` | the clone's tip height H_clone, read from the snapshot itself (`--margin M` prints H_test) |
| `build` | patch the version module, build the mocknet image (`HOM_FORKS` = an optional test fork height, §3) |
| `up` | working copy from the snapshot, start the node, wait for the API |
| `restart` | recreate the container from current config, **keeping the chain** |
| `status` | per-chain heights, one sample |
| `watch` | **two** samples → liveness verdict. This is the real check. |
| `logs --bad` | grep the node log for the known halt signatures |
| `reset` | restore the working copy from the snapshot and restart |
| `down` / `nuke` | stop / stop and delete the working copy (snapshot kept) |

> **`up` is not a restart.** It does `rm -rf $RUN` and re-copies the snapshot,
> so it discards every block mined and every contract deployed since the clone.
> To change a setting — a mining key, a gas limit, a log level — edit
> `homunculus.env` and run **`restart`**, which replaces the container (docker
> cannot change a running container's environment) and leaves the working copy
> alone. `up` now refuses outright when a working copy exists; `up --fresh` or
> `reset` is the deliberate way to start over.
>
> This cost a near-miss on 2026-12-10: the mining key had to change 40 blocks
> before Unity genesis with `Deploy/PureV69` already deployed, and `up` would
> have rolled the chain back to the clone height and taken the deployment with
> it.

### Changing the miner mid-chain

The miner is per-block payload data — `minerData` in the payload the node
builds — so changing it is not retroactive and needs no fork. Blocks already
mined keep paying the old account; everything after the restart pays the new
one. Verify against the payload rather than a balance, and **sample near the
tip**:

```bash
B=http://127.0.0.1:19848/chainweb/0.0/homunculus
TIP=$(curl -s $B/cut | python3 -c 'import sys,json;print(json.load(sys.stdin)["hashes"]["0"]["height"])')
curl -s "$B/chain/0/header?minheight=$((TIP-3))&limit=4"      -H 'Accept: application/json;blockheader-encoding=object'
# then GET $B/chain/0/payload/<payloadHash> and base64url-decode minerData
```

`?limit=N` with no bounds returns heights `0..N-1`, which on a clone is
*mainnet's* ancient history — that is how the miner was first misread as the
wallet key, which had mined StoaChain's early blocks years ago.

`reset` is the one worth knowing: the snapshot is kept pristine, so a failed
deploy test rewinds to the clone in the time it takes to copy 6.5 GB. Re-running
a round is cheap; that is deliberate.

Config lives in `/Homunculus/homunculus.env`.

---

## 2. What gets cloned, and what does not

Only the database: `0/rocksDb` (block headers, payloads, cuts) and `0/sqlite`
(Pact state, ten chains). Nothing else — no TLS identity, no peer database, no
config.

`clone` uses the node's own backup API, which is **already enabled** on the
fleet slaves (`ENABLE_BACKUP_API=true`), so taking a clone needs no production
change and no downtime:

```
POST /chainweb/0.0/stoa/make-backup?backupPact
```

- `?backupPact` is **mandatory**. Without it only RocksDB is checkpointed and
  the clone has no Pact state at all — the one thing the exercise is about.
- RocksDB is captured with a **checkpoint** (hardlinks immutable SSTs, so it is
  fast and nearly free in space); each chain's SQLite is captured with
  `VACUUM main INTO`.
- `clone` then makes a real **copy** and deletes the intermediate backup. The
  copy breaks the hardlinks, so nothing the mocknet does can reach the live
  database, and the snapshot survives as a reset point.

Two upstream quirks the tool works around, both verified 2026-12-09:

- `check-backup` answers **500 "Something went wrong"** for a backup that does
  not exist, not 404 — the handler calls `throwM` on a `ServerError` inside
  `liftIO` instead of `throwError` in `Handler`. The tool reads the
  `status` file directly instead of trusting the endpoint.
- A **failed** backup writes `backup-failed` to `<backup>/0/status`, while a
  successful one writes `backup-done` to `<backup>/status` — different paths. A
  failed backup therefore leaves `<backup>/status` at `backup-in-progress`
  forever, so the tool watches both and times out regardless.

**Housekeeping, noticed in passing:** `/StoaNode-slave-002/data/backups` holds
**37 backups, 173 GiB**, the newest from 2026-11-14. Something was taking them
twice a day and stopped. They are nobody's reset point and they are not pruned.

---

## 3. The version module is patched, and it has to be

`make-mock-version.py` makes exactly three changes to
`src/Chainweb/Version/Stoa.hs` in a staged build tree, and refuses to write if
anything else would change:

| | from | to |
|---|---|---|
| `_versionName` | `"stoa"` | `"homunculus"` |
| `_disablePow` | `False` | `True` |
| `_versionBootstraps` | node1, node2 | `homunculus.invalid:1789` |
| **`_versionCode`** | `0x0000_000A` | **unchanged** |

Every other field — fork heights, gas model, graph, block delay, genesis,
verifier plugins — is asserted identical. The mocknet runs the **same consensus
rules**; only the name, the miner and the peer list differ. (Plus one optional,
written-down exception: a test fork height, next section.)

It works on both shapes of the fork table: the 3.2.1 line's `_ -> AllChains
ForkAtGenesis` wildcard and the 3.3.0 line's exhaustive table (no wildcard,
every constructor listed). The whole table is parsed before and after, and
every entry must come out identical. `test_make_mock_version.py` (seconds, no
toolchain) runs the transform against this tree's real `Stoa.hs`, an RC-shaped
variant and a 3.2.1-shaped one, plus every refusal case:

```bash
python3 docs/stoa/homunculus/test_make_mock_version.py
```

### A test fork height — the mock's one deliberate deviation

A fork that is still **in the future** cannot be exercised on a clone if the
mock carries mainnet's height: the clone would have to mine tens of thousands
of blocks to get there. So a mock may move ONE such future fork down to a test
height just above the clone tip:

```
H_test = H_clone + M        # M ~ 100-200 blocks per chain, ~1-2 h at mainnet cadence
```

The whole cloned history stays below the fork (it replays unchanged), and blocks
mined from `H_test` on run the new rules, so both sides of the fork are
reachable in one session. Same binary, same state, only the height differs.

```bash
HOM_FORKS="StoaAuditFix=+150" homunculus.sh build      # after `clone`: M is relative to it
```

`make-mock-version.py --fork CTOR=HEIGHT --clone-height H_clone` refuses:

- a height at or below the clone tip, and any fork whose CURRENT height is at
  or below it — a fork already active in the cloned history can never move;
- `ForkAtGenesis`, `ForkNever`, and a fork only defaulted by a `_ ->` wildcard;
- a numeric height another fork shares (it could not tell which literal is whose).

Every code occurrence of the fork's height token moves with it (the fork line,
and e.g. a gas rule keyed to the same literal), so one height still drives the
whole bundle; a typed-hole height (`_H_AUDIT`, the not-yet-chosen mainnet
height) is filled the same way. The height may also live in a top-level binding
that the fork line names (`StoaAuditFix -> AllChains (ForkAtBlockHeight
stoaAuditFixHeight)` with `stoaAuditFixHeight = BlockHeight _H_AUDIT`, the
3.3.0 shape, because the verifier-set rule shares it): then the binding is what
moves, and every other use of the name moves with it and is listed in the
output and the record. A binding two forks name is refused. `build` records the override in the clone
manifest (`fork_override`, `latest_behavior`) and in the image labels, `up`
refuses an image built for a different clone, and after start the node's
`/info` `nodeLatestBehaviorHeight` must equal the recorded value — the compiled
fork table read back from the running binary, not a health check.

### H_clone is read from the snapshot, not from the sample

`clone` samples the source node's cut BEFORE it asks for the backup, and the
backup lands a few blocks later. A test fork height must clear the highest
block that is really in the clone, on every chain, so `homunculus.sh hclone`
reads each chain's highest `BlockHistory` row straight out of the snapshot's
Pact SQLite (a clean `VACUUM INTO` copy) and cross-checks the manifest. `clone`
records it (`h_clone`); `build` uses it.

```bash
homunculus.sh hclone --margin 150      # per-chain table, H_clone, H_test
```

### Why in place, and not a new version module

`Chainweb.Version.Registry.lookupVersionByCode` short-circuits before it ever
consults the registry:

```haskell
| code == _versionCode mainnet   = mainnet
| code == _versionCode testnet04 = testnet04
| code == _versionCode stoa      = stoa      -- hardcoded
```

and `ChainwebVersionCode` sits in every block header's Merkle log
(`BlockHeader/Internal.hs`, `toLog`), so it determines the block hash. That
leaves no third option:

- **a new version code** → every header in the clone becomes invalid and genesis
  no longer matches. The clone is unusable.
- **a new module with the same code** → the short-circuit still returns the real
  `stoa`, so `_disablePow` is read off the real version and PoW stays on.

`prop_block_pow` resolves the version from the *header*
(`b ^. chainwebVersion . versionCheats . disablePow`) — which is exactly why the
`--disable-pow` CLI flag is inert on stoa, as found during the chainweb 3.2
test round. The cheat must be compiled into whatever code `0x0000000A`
resolves to, and that is `stoa` itself.

### Why PoW cannot stay on — measured, not assumed

Chain 0 at height 816,351 carries a target requiring **5.07 × 10¹⁵ hashes per
block**, about 5 × 10¹⁰ times genesis difficulty. A 16-core CPU at a generous
100 MH/s needs **~1.6 years per block**, on one of ten chains — and difficulty
only readjusts after 120 blocks have been mined at that difficulty, so it never
eases. "Clone the live chain and CPU-mine it" cannot work with PoW on.

With the cheat compiled in, mining goes through
`Chainweb.Miner.Miners.localTest`, which **hashes nothing**: it sleeps a
geometrically distributed delay and declares the work solved. With the default
`MinerCount 10` and the Petersen graph's order 10, the mean is

```
t = graphOrder / (minerCount × blockDelay) → ~30 s per chain
```

i.e. **mainnet's own cadence**, which is what makes a measured height advance
mean something. There is no CLI knob for `_nodeTestMiners`; 10 is the compiled
default.

### Nothing branches on the network name

Checked 2026-12-09 across `src/`, `node/` and `cwtools/`: no code compares the
literal string `"stoa"`. The only comparisons are value-level (`v == stoa`),
which survive a rename because they compare the same Haskell value — including
`Pact/Backend/Compaction.hs:675`, which keeps Stoa's 1000-block compaction
margin.

On the contract side the same premise was checked by the Ouronet half: the only
occurrence of the network string in `coin.pact` or `01_UNITY.pact` is a `format`
message about allocations. And per `DEPLOY.md`, *"the module hash is computed
over the `(module …)` form, not the transaction"* — so the rename moves no
module hash, and the `05 → 06` dot-pin result transfers to mainnet unchanged.

**If a module ever does branch on the network name, this premise is gone and
this document is wrong until it is fixed.**

---

## 4. Isolation — three independent barriers

1. **The name differs.** The API path becomes
   `/chainweb/0.0/homunculus/...`, so a real node 404s every request; and
   `preInsertSingle` (`Chainweb/Chainweb.hs:306`) rejects any transaction whose
   `networkId` is not the node's own version name, at `/send` **and** at mempool
   gossip. The two networks cannot exchange a cut or a transaction.
2. **PoW is off.** Blocks mined here carry no valid proof of work, so mainnet
   rejects them at block validation. Even a leaked block cannot be accepted.
3. **The binary cannot run mainnet at all.** No version is named `stoa` in it,
   so `findKnownVersion "stoa"` fails and `chainweb-node` exits at startup. A
   Homunculus image deployed to a fleet host dies immediately instead of
   diverging silently.

On top of that the container publishes **only** the service port, bound to
`127.0.0.1`; the P2P port is not published at all, bootstrap discovery is off
(`IGNORE_BOOTSTRAP_NODES=true`), the bootstrap address is an RFC 2606
`.invalid` name that can never resolve, and `BOOTSTRAP_REACHABILITY=0` is
required so the node does not refuse to start over an unreachable peer it is
never meant to reach.

---

## 5. Pointing OuronetUI at it

OuronetUI already has the mechanism: **Settings → ⚡ Kadena Override**. Its
`network` field is a free-form string (`src/lib/kadena-override.ts:18`), not an
enum, and it builds URLs as `{host}/chainweb/0.0/{network}/chain/{n}/pact`. So:

```
host    http://127.0.0.1:19848
network homunculus
```

The service port is bound to loopback, so from a workstation open a tunnel
first:

```powershell
ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -N -L 19848:127.0.0.1:19848 ancientintel
```

> The keepalives are not decoration: without them these forwards get reset
> (`client_loop: send disconnect: Connection reset by peer`) and the page
> simply stops updating — which during a deploy watch reads like a stalled
> chain rather than a dead tunnel.

> A **timeout** is a different fault from a reset. `connect to host ... port
> 22222: Connection timed out` is not the tunnel and not the chain: the ISP
> reconnected, the box's WAN address moved, and `bytales.duckdns.org` lags
> behind it by up to five minutes (`ancientholdings-duckdns-update.timer`,
> every 5 min, `ip=` empty so DuckDNS takes the source address). From the same
> LAN, skip the name entirely:
>
> ```powershell
> ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -i ~/.ssh/ancientintel_claude -p 22222 ancientbox@192.168.178.22
> ```
>
> The four production slaves advertise that same name as `P2P_HOSTNAME`, so
> they are unreachable to peers in the same window after every reconnect.
> Before concluding the mocknet died, check `docs` → `homunculus.sh status` on
> the box itself.

Chainweb's service API sends CORS headers (`chainwebCors`, `simpleCorsResourcePolicy`
with `simpleHeaders`), so a browser app can call it cross-origin.

### ⚠ The gas cap will bite

`kadena-override.ts` defines `KADENA_OVERRIDE_GAS_CAP = 150_000` and
`clampGasForOverride` applies `Math.min(gasLimit, 150_000)` — **silently**.

`DEPLOY.md` puts `02`'s cost at **~126 K exec + ~393 size**. That fits under
150 K with about 19% headroom, so it will probably pass — but:

- if the real mainnet send declares a gas limit above 150 K, the mocknet run
  executes under a **different** limit than mainnet will. That is an untested
  difference, and the canon requires every difference to be enumerated rather
  than trusted.
- there is no warning when the clamp fires. A gas-exhaustion failure on `02`
  would look like a contract problem.

Either raise the cap for this mode in OuronetUI, or record the declared gas
limit for every one of the six transactions in `MOCKNET-SIGNOFF.md` and confirm
it is the same number on both networks.

Note also that in override mode OuronetUI disables everything except **Execute
Code** and the Codex, and the gas payer must be your own key (there is no gas
station on a mock network, same as on Kadena). Execute Code is the surface for
these six sends.

---

## 6. Observing — what counts as evidence

Run `watch` **before** deploying anything. A chain that was already stuck tells
you nothing about your round, and "it stopped" is the verdict you are looking
for.

```bash
/Homunculus/bin/homunculus.sh watch          # 90s window, two samples
```

The only evidence of liveness is a height that **moves**. A halted chain serves
`/local` perfectly well from its last block, so every other figure reads healthy
on a dead chain. `watch` takes two samples 90 s apart — longer than the 30 s
block delay, because a window shorter than the block time reports healthy chains
as stalled.

`logs --bad` greps for the signatures that matter: `hash not blessed`,
`Key not found in object`, `Upgrade transaction failed`, `CoinbaseFailure`,
`row not found`, `ModuleAdminNotAcquired`, `Cannot find module`.

Liveness is **observation 1 only**. Correctness past the gate is a separate
observation and belongs to the Ouronet tools:

```bash
python3 REPL/tools/_unitylive.py --node http://127.0.0.1:19848 --network homunculus ...
python3 REPL/tools/_vaultsweep.py --node http://127.0.0.1:19848 --network homunculus
```

Remember the network name goes in **two** places for every read — the URL path
segment and the `networkId` inside the command. Getting one wrong gives a 404 or
a rejected command, which during this test reads like a broken contract rather
than a misaddressed request.

Hand back `MOCKNET-SIGNOFF.md` (`_mocknet.py --template Deploy/PureV69`), then
`_mocknet.py --presend Deploy/PureV69` must print **"Clear to send"**.

---

## 7. An explorer — built

`StoaExplorer` runs a second, isolated instance against the mocknet: the same
code as the production explorer, pointed at the homunculus node and told to
begin indexing at the clone height instead of genesis.

| | port | what |
|---|---|---|
| dashboard | `3021` | the real nodes, the clone button, explorer controls |
| Homunculus Explorer UI | `3022` | `VITE_BRAND=Homunculus Explorer` |
| Homunculus Explorer API | `3023` | `/api/v1/stats/sync` |

`homunculus.sh explorer up` (or the dashboard buttons) wraps `docker compose -p
homunculus-explorer -f docker-compose.yml -f docker-compose.homunculus.yml` in
`seers/StoaExplorer/docker/development/`. Its Postgres and Redis are separate
containers with no host ports, so production explorer data is never touched.

**It indexes from the clone, not from genesis.** `clone_height()` reads the
manifest and passes it as `HOM_SYNC_START_HEIGHT` → `SYNC_START_HEIGHT`, which
`freshStartHeight` honours; `sync-status.service.ts` subtracts the skipped
blocks from *both* sides of the percentage so "blocks behind" and the ETA are
not permanently pessimistic. A backfill of 816 k blocks x 10 chains is
therefore never attempted — only the window the test cares about. The start
height applies solely to a chain with no rows, so re-pointing an existing
database needs `explorer reset` (which does `down -v`), not `up`.

### What to read, and what to ignore

Watch **`indexedHeight` against `nodeTipHeight`**, plus `isSyncing`. Those are
the honest numbers:

```
indexedHeight 817034   nodeTipHeight 817034   isSyncing false
```

Ignore `networkTipHeight`, `nodeToNetworkPercent` and `totalSyncPercent`.
`networkTipHeight` is not a peer — it is `max(nodeTip, (now - genesisTimestamp)
/ 30 s)`, and the stoa profile pins genesis at 2025-02-18 22:30 UTC, so it projects
~1.9 M while the real chain sits at ~817 k. Homunculus inherits that constant
through `resolveNetworkProfile`'s `?? BASE.stoa` fallback, and the production
explorer reports the same ~43 %: it measures the chain's real cadence
(~70 s/block against a nominal 30 s), not sync health. During a deploy watch
`totalSyncPercent` reads 0.06 % and means nothing.

---

## 8. A second instance — scratch runs, A/B pairs, a second box

The long-lived mock is the **primary** instance: `/Homunculus`, container
`homunculus-node`, port 19848, and the explorer stack. Anything else is a
**secondary** instance with its own `HOM_ROOT` and its own `homunculus.env`,
and it must not share ONE resource with the primary: `up` does `docker rm -f
$HOM_CONTAINER` and `build` retags `$HOM_IMAGE`, so a secondary that only
changed `HOM_ROOT` would delete the primary's container on its first `up`.
`homunculus.sh` therefore refuses, before anything runs, a secondary whose
container, image, docker network or service port equals the primary's:

```bash
# /Homunculus33/homunculus.env -- every one of these must differ from the primary
HOM_ROOT=/Homunculus33
HOM_IMAGE=stoa-node-homunculus33:local
HOM_CONTAINER=homunculus33-node
HOM_DOCKER_NET=homunculus33-net
HOM_SERVICE_PORT=19948
SRC_TREE=/home/ancientbox/rc-export          # a git archive export, never ~/stoa-build
HOM_FORKS="StoaAuditFix=+150"
```

The explorer is one compose project with fixed container names, so it belongs
to the primary alone (`HOM_EXPLORER=auto`): a secondary's `up`, `reset` and
`rollback` leave it untouched — re-indexing would run `down -v` on the
primary's explorer database.

**The same state twice.** `clone --from DIR` copies another instance's pristine
snapshot and manifest instead of taking a new backup, so an A/B pair (or a
disposable copy for a test that is expected to halt its node) starts from
byte-identical state. Across boxes, stream it first:

```bash
ssh ancientintel 'sudo tar -C /Homunculus -cf - snapshot/0 manifest.txt' \
  | ssh ancientone 'mkdir -p ~/hom-b2/import && tar -C ~/hom-b2/import -xf -'
# then, on the second box:  HOM_ROOT=... homunculus.sh clone --from ~/hom-b2/import
```

**Test-only image variants.** `HOM_BUILD_HOOK=<executable>` runs on the staged,
already transformed tree right before the docker build (it is given the build
dir). The image then carries the hook's sha256 in
`com.stoachain.homunculus.build_hook`, so a variant can never pass for the plain
mock; give it its own `HOM_IMAGE`.

**Without docker.** `netns-node.sh` runs a mock BINARY on a database copy inside
its own loopback-only network namespace (the R2 replay runner's construction):
nothing outside can reach it, it can reach nothing, and two nodes started with
the same `--netns` peer over 127.0.0.1 only. `--mem 4G` puts it in a systemd
scope with a hard memory cap, for boxes with little free RAM next to live nodes.
On the build boxes every node run goes inside `~/r2lock.sh`.

**A client.** `homtx.py` is a small Pact 5 client for the mock (stdlib plus
`cryptography`): mock-only key generation, signing, `/send`, `/poll`, `/local`,
`/spv`. It refuses networkId `stoa` and any non-loopback node, and caps TTLs:
a transaction signed for the mock must never be usable anywhere else, so it
signs only with mock-only keys for accounts that exist on the mock alone, and
never trusts a single check to keep it there. `spv-selftest.py` uses it to prove the mock
produces genuine cross-chain SPV between its own chains: an honest
`transfer-crosschain`, the node's own `/spv` proof, the redeem mined on the
target chain, the books checked, and the same proof refused a second time.
