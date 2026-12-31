# StoaChain

<p align="center">
<img src="assets/StoaLogo.png" width="200" height="200" alt="StoaChain Logo" title="StoaChain">
</p>

<h3 align="center">A Proof-of-Work Parallel-Chain Protocol</h3>

StoaChain is its own blockchain: a braided, parallel-chain Proof-of-Work network (10 chains, Petersen graph, 30-second
blocks) that runs smart contracts in Pact. This repository is the **node implementation**. It started as a software fork
of Kadena's `chainweb-node`; it shares no ledger history with Kadena's network, and it has had its own genesis since
2026-02-23.

**Current release: [`v3.3.0-stoa.1`](docs/stoa/RELEASE-v3.3.0-stoa.1.md)** (Chainweb 3.3.0-stoa1 with Pact 5.5.0).
Its consensus changes went live at **block 877,800** on all 10 chains on 2026-12-31.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Built with Haskell](https://img.shields.io/badge/Built%20with-Haskell-5e5086.svg)](https://www.haskell.org/)
[![Pact Version](https://img.shields.io/badge/Pact-5.5.0-blue.svg)](https://github.com/StoaChain/pact-5)

---

## Table of Contents

- [What is in this release](#what-is-in-this-release)
- [Run a node](#run-a-node)
- [Check that a node is upgraded](#check-that-a-node-is-upgraded)
- [Build from source](#build-from-source)
- [Live network](#live-network)
- [Repository layout](#repository-layout)
- [Key differences from chainweb-node](#key-differences-from-chainweb-node)
- [Tests](#tests)
- [Documentation](#documentation)
- [License](#license)

---

## What is in this release

`v3.3.0-stoa.1` is the first release on StoaChain's own engine line, **Pact 5.5.0**.

- **17 security fixes** (3 critical, 5 high, 5 medium, 4 low). Ten switch on at block 877,800; seven apply from the moment a
  node is upgraded. The full list is in the [release notes](docs/stoa/RELEASE-v3.3.0-stoa.1.md).
- **Gas is unchanged.** Every transaction costs exactly what it cost under v3.2.1, at every height. Wallets need no new gas
  headroom.
- **Speed-ups with identical results and gas:** decimal arithmetic, module loading (a node-wide module cache), table
  reads, keyset checks and several built-ins.
- **Kadena code StoaChain never used is removed:** the Pact 4 engine, all Ethereum code, Kadena's miner-reward table and
  34 unused fork names.
- **Operator and API changes:** a faster `/local`, a leaner `/poll`, new `/mempool/member` and `/mempool/status`
  endpoints, working `/spv2` result proofs, and `/send` answering 400 with the reason instead of 500.

Every node must run this release **before block 877,800**. A node that is still on v3.2.1 at that height splits off from the
network. The activation height has passed: a node still on v3.2.1 does not follow the network and must be upgraded.

---

## Run a node

The supported way is the container image:

```bash
docker pull ghcr.io/stoachain/stoa-node:v3.3.0-stoa.1        # `latest` points at the same image

docker run -d --name stoa-node --restart=unless-stopped \
  -p 1789:1789 \
  -v stoa-data:/data \
  -e P2P_HOSTNAME=your-public-dns-name \
  ghcr.io/stoachain/stoa-node:v3.3.0-stoa.1
```

- `P2P_HOSTNAME` is required: the node advertises it to peers. Port 1789 is peer-to-peer. The service API is on 1848
  (publish it only if you want to serve requests).
- Data lives in `/data`; keep it on a volume. For a long-lived node put `tls-cert.pem` and `tls-key.pem` in the data
  directory so the peer identity stays stable across restarts.
- To mine, set `ENABLE_MINING_COORDINATION=true` and supply `MINING_PUBKEY`. The full list of environment variables is at
  the top of [`docker/entrypoint.sh`](docker/entrypoint.sh). Anything not modelled there can be passed in `EXTRA_FLAGS`.
- **Upgrading from v3.2.1 is a binary swap:** no resync, no database migration. Stop the container, start the new image on
  the same volume. Rolling back is only clean before the activation height.

Without Docker, build the binary (below) and use [`run-stoa.sh`](run-stoa.sh) and [`stoa-node.service`](stoa-node.service) as
the starting point. The network selector is `--chainweb-version stoa`.

---

## Check that a node is upgraded

A node that is healthy is not necessarily a node that is upgraded. Ask the node:

```bash
curl -s http://<host>:1848/info | jq '{v: .nodePackageVersion, fork: .nodeLatestBehaviorHeight}'
```

| Result | Meaning |
|---|---|
| `{"v": "3.3.0", "fork": 877801}` | upgraded to v3.3.0-stoa.1 |
| `fork` is `600001` | still on v3.2.x |

`nodeLatestBehaviorHeight` comes from the fork table compiled into the binary, so a config file or a stale image tag cannot
fake it. To see exactly which build an image is:

```bash
docker inspect ghcr.io/stoachain/stoa-node:v3.3.0-stoa.1 \
  --format '{{index .Config.Labels "org.opencontainers.image.revision"}}'
```

The revision should be `cc7fae16d93b4a496885481b6436b6d18ac1a981`.

---

## Build from source

Prerequisites:

- **GHC 9.10.2**
- **Cabal 3.14 or newer** (the custom setup in `node/chainweb-node.cabal` fails on older Cabal)
- A Unix-like environment with the usual native libraries (`pkg-config`, `libsodium`, `libgmp`, `libtool`, a C and C++
  compiler; RocksDB is built from the pinned `rocksdb-haskell` package)

Build against the **committed `cabal.project.freeze`**. It pins the dependency versions the release was tested with;
a build that ignores it can pick different versions of consensus-relevant libraries.

```bash
git clone https://github.com/StoaChain/stoa-chain
cd stoa-chain
git checkout v3.3.0-stoa.1
cabal update
cabal build chainweb-node
cabal list-bin chainweb-node          # prints the binary path
```

The Pact engine is **not** vendored. `cabal.project` pins it from
[`StoaChain/pact-5`](https://github.com/StoaChain/pact-5), tag `pact-5.5.0` (commit `bcbcff05`), and cabal fetches it for
you. Do not substitute another engine revision: the engine is part of consensus.

Genesis payload modules are generated; you only need to regenerate them if you change a genesis YAML:

```bash
cabal run ea
```

---

## Live network

| Property | Value |
|----------|-------|
| **Network** | `stoa` (single network, no separate testnet) |
| **Version code** | `0x0000000A` (= 10) |
| **Chains** | 10 (Petersen graph, degree 3) |
| **Block delay** | 30 seconds |
| **Genesis time** | `2026-02-23T18:00:00Z` |
| **CLI flag** | `--chainweb-version stoa` |
| **Engine** | Pact 5.5.0 |

Public endpoints and bootstrap peers: `https://node1.stoachain.com` and `https://node2.stoachain.com` (peer port 1789).
Bootstrap peers are declared in [`src/Chainweb/Version/Stoa.hs`](src/Chainweb/Version/Stoa.hs); changing them needs a rebuild.

Liveness check:

```bash
curl -s https://node1.stoachain.com/info
```

---

## Repository layout

```
stoa-chain/
├── src/Chainweb/                 Haskell source of the node
│   ├── Version/Stoa.hs           the Stoa network: version, bootstraps, genesis, forks, gas limits
│   ├── Version/Registry.hs       registers `stoa`
│   ├── Chainweb/Configuration.hs runtime defaults (block gas limit 1.6M default, 2M network maximum)
│   └── Pact5/                    the Pact 5 execution layer (the only engine)
├── pact/
│   ├── genesis/stoa/             genesis YAML and Pact sources for chain 0 and chains 1-9
│   └── stoa-coin/                coin module material (genesis is the authority; see docs)
├── cwtools/                      tools, including `ea` (genesis payload generator)
├── docker/                       container entrypoint
├── docs/stoa/                    StoaChain documentation and release notes
├── cabal.project, cabal.project.freeze   build pins
└── run-stoa.sh, stoa-node.service        systemd deployment helpers
```

---

## Key differences from chainweb-node

| Aspect | Kadena Chainweb | StoaChain |
|--------|-----------------|-----------|
| Native token | KDA (`coin`) | STOA (`stoa-ns.*` modules) |
| Pact engine | Pact 4 and Pact 5 | **Pact 5.5.0 only** (StoaChain's engine line); Pact 4 removed |
| Networks | mainnet01, testnet04, development, ... | one network: `stoa` |
| Chains | 20 | 10 |
| Block gas limit | 180k max / 150k default | **2M max / 1.6M default** |
| Minimum gas price | static | time-based floor ("Yin engine") enforced from block 600,000 |
| Emission | CSV table | computed inside Pact by `coin.URC_Emissions` |

For the emission formula, staking, governance and the genesis pipeline see the documentation repository,
[StoaChain-Docs](https://github.com/StoaChain/StoaChain-Docs).

---

## Tests

```bash
cabal test chainweb-tests                                   # unit tests
cabal test chainweb-tests --test-options='-p "Pact5"'       # Pact 5 tests only
cabal test chainweb-tests --test-options='-p "Stoa"'        # StoaChain tests
```

The unit tests share one RocksDB overlay and must stay fast and parallel-safe; read the header comments in
`chainweb.cabal` before adding tests.

---

## Documentation

- [Release notes for v3.3.0-stoa.1](docs/stoa/RELEASE-v3.3.0-stoa.1.md)
- [Pact 5.5.0 (engine)](https://github.com/StoaChain/pact-5)
- [`docs/stoa/`](docs/stoa/README.md): StoaChain documentation
- [StoaChain-Docs](https://github.com/StoaChain/StoaChain-Docs)
- Explorer: [`explorer.stoachain.com`](https://explorer.stoachain.com)

Older release notes (`v3.2.1-stoa.*`) are kept for the record. They describe earlier releases; where they differ from the
v3.3.0 notes about when a fix became active, the v3.3.0 notes are right.

---

## License

MIT. See [`LICENSE`](LICENSE).
