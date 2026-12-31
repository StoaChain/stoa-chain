# StoaChain v3.3.0-stoa.1: Chainweb 3.3.0-stoa1 with Pact 5.5.0

**Activation:** the consensus changes in this release switch on at block **877,800** on all 10 chains. Every node must run v3.3.0-stoa.1 before that height. A node still on v3.2.1 at 877,800 splits off from the network.

**Docker image:** `ghcr.io/stoachain/stoa-node:v3.3.0-stoa.1`

**How to check a node is upgraded:** `/info` must report `nodePackageVersion: 3.3.0` and `nodeLatestBehaviorHeight: 877801`. A node still on v3.2.1 reports `600001`.

**Gas is unchanged.** Every transaction costs exactly what it cost under v3.2.1, at every height. Wallets need no new gas headroom. All gas repricing is held for Pact 6.

The v3.2.1-stoa.1/.2 notes list the SC-1 and SC-2 fixes as active from block 525,000 / 516,500; that was wrong, and they were corrected in place.

## What's in it

- StoaChain now runs on its own engine line, **Pact 5.5.0**. Kadena's legacy **Pact 4 engine is removed**.
- **17 security fixes:** 3 critical, 5 high, 5 medium, 4 low.
- **Speed-ups with identical results and gas:** decimal arithmetic, module loading (a node-wide module cache), table reads, keyset checks and several built-ins.
- **The Kadena code StoaChain never used is removed:** Pact 4, all Ethereum code, Kadena's miner-reward table and 34 unused fork names.

## Security fixes

### From block 877,800 (consensus)

| # | Severity | Fix |
|---|---|---|
| 1 | Critical | A defpact's yield can only be set from inside its own running step. |
| 2 | Critical | A WebAuthn signer counts only for its own key. This Pact 5.4.1 fix was added earlier but not correctly activated; it is now in force. |
| 3 | Critical | Composing a capability requires the rights its module demands. This is the same Pact 5.4.1 fix and is now in force. |
| 4 | High | A cross-chain continuation is accepted only on the chain it was sent to, including through nested defpacts. |
| 5 | High | Blocks refuse transactions with no Pact expression. The mempool refuses them on every upgraded node. |
| 9 | Medium | Every transaction in a block must carry StoaChain's network id, and a block may include a given transaction only once. |
| 10 | Medium | Out-of-range arguments are refused instead of silently changed: a list index, a rounding precision outside 0-255, time values out of range, and malformed keyset names. |
| 11 | Medium | A branch that fails inside `try`, or is skipped by `enforce-one`, leaves no events and no defpact state. Read a transaction's outcome, not only its events. |
| 14 | Low | Retired natives are refused: the three Hyperlane natives and `poseidon-hash-hack-a-chain`. `hash-poseidon` is unchanged. |
| 15 | Low | Only the `signed_list` verifier remains enabled. |

### From the upgrade (every height)

| # | Severity | Fix |
|---|---|---|
| 6 | High | `shift` and `make-list` refuse counts outside the signed 64-bit range. |
| 7 | High | Absurdly large numbers in protocol fields and payloads are refused before they are processed. Exponent notation such as `1e-8` is still accepted. |
| 8 | High | Decimal `^`, `ln`, `log`, `sqrt` and `exp` convert numbers directly, without the memory growth of the old method. Results are identical. |
| 12 | Medium | Transactions from orphaned blocks are re-checked before they are reused, and `--disable-tx-reintro` works. |
| 13 | Medium | Quoted gas settings in the config are read as written; malformed ones are refused at startup. |
| 16 | Low | `int-to-str` in base 64 uses linear memory. The output is unchanged. |
| 17 | Low | `/send` answers 400 with the rejection reason, instead of 500. |

## Changes for node operators and API users

- **`/local`** reports gas used (`gasConsumed`), and still refuses a negative gas limit or price.
- **`/poll`** reads each block once, reports confirmation depth, and has a memory limit per request.
- **New endpoints:** `/mempool/member` and `/mempool/status`.
- **SPV:**
  - `/spv` accepts the target chain only as a plain chain id in the graph.
  - `/spv2` result proofs work on StoaChain, and must be requested from the chain the transaction ran on. It offers SHA512t_256 proofs only.
  - `/spv/eth` is removed.
- **New option:** `--module-cache-limit` (default 256 MB). It sizes the node-wide module cache and uses up to that much additional RAM.
- **Removed options:** `--enable/--disable-validate-spec`, `--fork-upper-bound` and `--block-delay`. `--disable-pow` is refused on stoa.
- **Wording:** some error texts have changed.

## How it was tested

- Full-history replays to block 867,937 on two data sets, and a full re-sync from genesis. Both were identical to v3.2.1.
- A comparison of 20,883 REST requests against the running v3.2.1 fleet. The only differences are the intended changes listed above.
- v3.2.1 and v3.3.0 nodes mined side by side across two difficulty epochs, and each accepted the other's blocks.
- A rehearsal on a clone of the live chain:
  - The node was upgraded from v3.2.1 to v3.3.0 while running, and mined across the activation height, which was set on an epoch block.
  - Every fix was off before the height and on after it, with gas unchanged.
  - A second clone proved the fixes that need mined transactions: forged yields, duplicate transactions in a block, and foreign network ids are all refused after the height.

## Building from source

This release builds with GHC 9.10.2 and Cabal 3.14+ against the committed `cabal.project.freeze`. The Pact 5.5.0 engine is pinned in `cabal.project`.
