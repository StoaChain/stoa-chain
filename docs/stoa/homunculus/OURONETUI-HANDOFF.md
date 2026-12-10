# Handoff: a Homunculus toggle in the LocalHost build of OuronetUI

**To:** whoever maintains **OuronetUI** (`/z/OuroborosNetwork/daimons/OuronetUI`, LocalHost position 3011).
**From:** StoaChain / `_infra/stoa-chain`.
**Goal:** a toggle that repoints the LocalHost build at the **Homunculus mocknet**, so a `coin` deploy round can be sent exactly as it would be to mainnet — same UI, same flow, same artefacts — and land on a throwaway clone instead.

---

## What Homunculus is, in one paragraph

A clone of the live StoaChain database, running as a single isolated node under a **different network name** with proof-of-work compiled off, mining its own blocks. Real accounts, real guards, real rows — the chain as it actually is, forked off at a known height. It exists so that a `coin` upgrade can be proven not to halt block production before it touches mainnet: `coin.coinbase` runs unattended on every block, and if it aborts, production stops and the chain cannot accept its own repair, because a transaction needs a block. StoaChain lost ~16 hours and took a fleet-wide rollback to exactly that on 2026-11-09.

| | |
|---|---|
| node | `http://localhost:19848` (loopback on AncientIntel; tunnel it) |
| networkId | `homunculus` |
| chains | 0–9, same as stoa |
| explorer | `http://localhost:3022` — "Homunculus Explorer" |
| dashboard | `http://localhost:3021` — clone / start / reset / stop |

Everything else is stoa: same fork heights, same gas model, same contracts, same block delay. It **is** stoa, renamed so it cannot peer with the real network.

---

## ⛔ Do NOT reuse Kadena Override for this

It is the obvious candidate and it will not work. Three independent reasons, each sufficient on its own.

### 1. It signs at a gas price the chain rejects

`kadena-override.ts` has:

```ts
export const KADENA_OVERRIDE_GAS_PRICE = 0.00000001;
```

with the comment *"the Stoa `anuToStoa` conversion is meaningless on Kadena, so under override we sign with this instead"*. True for Kadena. **Fatal on Homunculus.**

Homunculus is stoa past the `StoaMinGasPrice` fork at block 600,000 — its tip is ~816,500 — so the Yin floor is enforced at **consensus**, not merely at mempool admission. Right now that floor is **12,312 ANU**, read off the mocknet itself and confirmed by the formula `10000 + floor((now − genesis) / 10800)`.

`1e-8 STOA × 1e12 ANU/STOA = 10,000 ANU`, and **10,000 < 12,312**. Every transaction signed in override mode is rejected, and the floor rises by 1 ANU every 3 hours, so this only gets worse. Worst of all it would read as a contract failure during the one test whose entire purpose is telling a contract failure from a healthy chain.

### 2. The gas cap silently truncates the round

```ts
export const KADENA_OVERRIDE_GAS_CAP = 150_000;
export function clampGasForOverride(g) { return isKadenaOverrideActive() ? Math.min(g, 150_000) : g; }
```

`Math.min`, no warning. `Deploy/PureV69`'s transaction `02` costs **~126 K exec gas**. It fits, with 19% headroom — but if the real mainnet send declares a limit above 150 K then the mocknet runs `02` under a *different* limit than mainnet will, and the mocknet canon is explicit that every difference must be enumerated rather than trusted.

### 3. It disables exactly what we need

Override locks every section except Execute Code and the Codex, and makes the gas payer your own key with no gas station. That is correct for Kadena, where the Ouronet stack does not exist. On Homunculus it **does** exist — it is a clone of stoa carrying every Ouronet contract, gas stations included. Locking those sections throws away the thing being tested.

**So: a separate mode that behaves like normal Stoa mode, pointed at a different node.** Not a variant of Kadena mode.

---

## The one hard constraint: `networkId` is signed

`@stoachain/stoa-core` hardwires it:

```
node_modules/@stoachain/stoa-core/dist/constants/kadena.js:22:  export const KADENA_NETWORK = "stoa";
node_modules/@stoachain/stoa-core/dist/network/nodeFailover.js:11: const KADENA_NETWORK = "stoa";   // a second copy
```

That value goes into the Pact command's `networkId`, **inside the `cmd` that is hashed and signed**. So a fetch-level interceptor — the trick the Kadena Override changelog describes for retargeting chainweb calls — can rewrite the URL but **cannot** rewrite the networkId without invalidating the signature.

And it must be right, because the node checks it. `Chainweb/Chainweb.hs:306`, `preInsertSingle`:

```haskell
| not $ assertNetworkId v ver -> Left Mempool.InsertErrorMetadataMismatch
```

which runs on `/send` **and** on mempool gossip. A command carrying `networkId: "stoa"` is rejected by a node whose version is named `homunculus`. (That same check is what makes the rename a real isolation barrier rather than a label.)

**So the mode has to emit `networkId: "homunculus"` at signing time.** Three ways, your call:

1. **Make `KADENA_NETWORK` configurable in stoa-core** and publish it (the wasp cascade already handles that fan-out). Cleanest, widest blast radius, fixes both copies.
2. **Reuse the existing transport seams.** The Kadena Override already proves OuronetUI can build and submit a command itself — `transportSubmit` in `send.ts` and the Execute-Code builder both bypass core. A Homunculus mode can use the same seams with the right networkId, the normal Stoa gas-price logic, and no lockdown. Smallest change, no package publish.
3. **A build-time alias for the LocalHost build only.** Cheapest, but it makes the mode a property of the build rather than a toggle, which is not what was asked for.

Option 2 looks like the right size to us, but you know that code.

---

## What the toggle should do

| | normal Stoa | Homunculus |
|---|---|---|
| node host | the Stoa node | `http://localhost:19848` |
| networkId | `stoa` | `homunculus` |
| gas price | Yin floor | **the same Yin floor** — unchanged |
| gas limits | as declared | **as declared** — no clamp |
| sections | all enabled | **all enabled** |
| banner | — | something unmissable |

The banner matters more than it looks. A mocknet and mainnet render identically, and the failure mode is sending a round to the wrong one — or concluding something about mainnet from a mock chain. We put the same guard on the explorer side: its header reads "Homunculus Explorer" rather than "StoaChain Explorer", driven by `VITE_BRAND`.

The chain set is 0–9, same as stoa, so the chain selector needs no change.

---

## Verifying the toggle works, before trusting it with a round

1. **Read:** with the toggle on, open the Codex and confirm balances resolve. They should look like mainnet's, because the database is a clone of it.
2. **`/local`:** evaluate `(coin.UC_MinimumGasPriceANU)` on chain 0. It returns the live Yin floor — **12,312** at the time of writing, rising 1 every 3 hours. If this errors, the node URL or the path segment is wrong.
3. **Send one cheap transaction** and confirm it appears in the **Homunculus Explorer** at `http://localhost:3022` within ~30 s (that is the mocknet's block cadence). If it is accepted by `/send` but never appears, the networkId is wrong in a way the API did not catch.
4. **Confirm you are not on mainnet:** the Homunculus Explorer's tip and the real StoaChain explorer's tip must differ. They diverged the moment the clone was taken.

---

## Reaching it from Windows

Everything is loopback-bound on AncientIntel by design — the mocknet node runs with PoW disabled and must never be reachable from the LAN:

```
ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -N -L 19848:127.0.0.1:19848 -L 3022:127.0.0.1:3022 -L 3021:127.0.0.1:3021 ancientintel
```

> The keepalives are not decoration: without them these forwards get reset
> (`client_loop: send disconnect: Connection reset by peer`) and the page
> simply stops updating — which during a deploy watch reads like a stalled
> chain rather than a dead tunnel.
>
> A **timeout** (`connect to host ... port 22222: Connection timed out`) is a
> different fault: the ISP reconnected, the box's WAN address moved, and
> `bytales.duckdns.org` trails it by up to five minutes. Nothing is wrong with
> the node. Either wait for the next updater tick or, on the same LAN, go
> direct: `-p 22222 ancientbox@192.168.178.22`.

`19848` is the node (what the toggle points at), `3022` the explorer, `3021` the dashboard.

---

## Where the rest of it is documented

- `docs/stoa/homunculus/README.md` in `_infra/stoa-chain` — what the mocknet is, how it is built, the three isolation barriers, and why PoW has to be off in two places at once.
- `docs/stoa/homunculus/LOCALHOST-HANDOFF.md` — the LocalHost aggregator registrations (3021 dashboard, 3022 explorer, 3023 explorer API).
- `OuronetInformational/HOW-MOCKNET-TESTING-WORKS.md` in the Ouronet repo — the owner's ruling on when this tier of testing is required and what counts as a pass.

Questions about the node, the clone or the explorer come back to us; questions about what to deploy go to whoever owns `Deploy/PureV69`.
