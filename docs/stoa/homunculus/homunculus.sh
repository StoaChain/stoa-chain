#!/usr/bin/env bash
# =============================================================================
# Homunculus — clone the live StoaChain into an isolated mocknet, one command.
# =============================================================================
#
# Purpose: prove that a `coin` module deploy does not halt block production, and
# that gated behaviour fires correctly at its target height, against THE REAL
# ROWS — before any of it touches mainnet.
#
#   homunculus doctor     preflight: source node, disk, ports, image, snapshot
#   homunculus clone      live backup -> pristine snapshot (node stays up)
#   homunculus build      build the mocknet image (patched version module)
#   homunculus up         start the node on a working copy of the snapshot
#   homunculus restart    recreate the container, KEEPING the chain
#   homunculus status     per-chain heights, one sample
#   homunculus watch      TWO samples -> liveness verdict (the real check)
#   homunculus logs       tail; `logs --bad` greps the known halt signatures
#   homunculus checkpoint mark the current chain  (name defaults to its height)
#   homunculus rollback   restore a checkpoint and restart  (re-indexes explorer)
#   homunculus checkpoints  list them: height, date, size
#   homunculus rewind H   go back to block H (restores the nearest checkpoint <= H)
#   homunculus reset      restore the working copy from the snapshot, restart
#   homunculus down       stop and remove the container
#   homunculus nuke       down + delete the working copy (keeps the snapshot)
#   homunculus all        doctor -> clone -> build -> up -> watch   (the button)
#
# Read docs/stoa/homunculus/README.md before the first run. The version-module
# patch and the reasoning behind it live in make-mock-version.py.
#
# Config: $HOM_ROOT/homunculus.env, or the environment. Defaults below.
# =============================================================================

set -euo pipefail

HOM_ROOT="${HOM_ROOT:-/Homunculus}"
[[ -f "${HOM_ROOT}/homunculus.env" ]] && . "${HOM_ROOT}/homunculus.env"

# --- what we clone FROM (a live fleet node on this host) ---------------------
SRC_CONTAINER="${SRC_CONTAINER:-stoa-node-slave-002}"
SRC_SERVICE="${SRC_SERVICE:-http://127.0.0.1:18486}"
SRC_NETWORK="${SRC_NETWORK:-stoa}"
SRC_DATA="${SRC_DATA:-/StoaNode-slave-002/data}"

# --- the mocknet ------------------------------------------------------------
HOM_NETWORK="${HOM_NETWORK:-homunculus}"
HOM_IMAGE="${HOM_IMAGE:-stoa-node-homunculus:local}"
HOM_CONTAINER="${HOM_CONTAINER:-homunculus-node}"
HOM_DOCKER_NET="${HOM_DOCKER_NET:-homunculus-net}"
# Bound to loopback by default. Reach it from elsewhere with an SSH tunnel:
#   ssh -N -L 19848:127.0.0.1:19848 ancientintel
# Set HOM_SERVICE_BIND=0.0.0.0 only if you accept an open, unauthenticated
# node API on this host's public interface.
HOM_SERVICE_BIND="${HOM_SERVICE_BIND:-127.0.0.1}"
HOM_SERVICE_PORT="${HOM_SERVICE_PORT:-19848}"
HOM_MINING_PUBKEY="${HOM_MINING_PUBKEY:-}"

# --- build ------------------------------------------------------------------
SRC_TREE="${SRC_TREE:-/home/ancientbox/stoa-build}"
BUILD_DIR="${BUILD_DIR:-${HOM_ROOT}/build}"

SNAPSHOT="${HOM_ROOT}/snapshot"
# Named CHECKPOINTS, distinct from the single pristine SNAPSHOT above.
#
# The snapshot is the clone point and is never mined on; `reset` returns to it,
# which discards every block AND every contract deployed since. That is right
# for "start the mocknet over" and wrong for "retry the test I just ran": on
# 2026-12-20 the working chain carried PureV70 through V75, and resetting would
# have meant redeploying nine transactions before the next attempt.
#
# A checkpoint is the state at a height YOU chose to mark. Take one after a
# deploy round lands, roll back to it as often as the test needs.
CHECKPOINTS="${HOM_ROOT}/checkpoints"
RUN="${HOM_ROOT}/run"
MANIFEST="${HOM_ROOT}/manifest.txt"
KEEP_BACKUP="${KEEP_BACKUP:-false}"

HOM_URL="http://127.0.0.1:${HOM_SERVICE_PORT}"
HOM_BASE="${HOM_URL}/chainweb/0.0/${HOM_NETWORK}"

# Signatures of the failure this whole exercise exists to catch.
BAD_PATTERNS='hash not blessed|Key not found in object|Upgrade transaction failed|CoinbaseFailure|coinbase.*fail|row not found|ModuleAdminNotAcquired|Cannot find module'

# =============================================================================
# plumbing
# =============================================================================

c_red=$'\033[31m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
say()  { printf '%s\n' "$*"; }
ok()   { printf '%s  OK %s %s\n' "$c_grn" "$c_off" "$*"; }
warn() { printf '%s WARN%s %s\n' "$c_yel" "$c_off" "$*"; }
bad()  { printf '%s FAIL%s %s\n' "$c_red" "$c_off" "$*"; }
die()  { bad "$*"; exit 1; }
hdr()  { printf '\n%s== %s ==%s\n' "$c_dim" "$*" "$c_off"; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"; }

# heights per chain from a cut, as "chain height" lines
cut_heights() {
    local base="$1"
    curl -sS --max-time 15 "${base}/cut" 2>/dev/null | python3 -c '
import json,sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
h = d.get("hashes", {})
for cid in sorted(h, key=lambda x: int(x)):
    print(cid, h[cid]["height"])
'
}

require_up() {
    docker ps --format '{{.Names}}' | grep -qx "$HOM_CONTAINER" \
        || die "$HOM_CONTAINER is not running (homunculus up)"
}

# =============================================================================
# doctor
# =============================================================================

cmd_doctor() {
    local rc=0
    need curl; need python3; need docker

    hdr "source node"
    if docker ps --format '{{.Names}}' | grep -qx "$SRC_CONTAINER"; then
        ok "$SRC_CONTAINER is running"
    else
        bad "$SRC_CONTAINER is not running"; rc=1
    fi
    local src_cut; src_cut=$(cut_heights "${SRC_SERVICE}/chainweb/0.0/${SRC_NETWORK}" || true)
    if [[ -n "$src_cut" ]]; then
        ok "service API answers; chain 0 height $(awk '$1==0{print $2}' <<<"$src_cut")"
    else
        bad "no cut from ${SRC_SERVICE}/chainweb/0.0/${SRC_NETWORK}"; rc=1
    fi
    if docker inspect "$SRC_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
         | grep -qx 'ENABLE_BACKUP_API=true'; then
        ok "backup API enabled on the source node"
    else
        bad "ENABLE_BACKUP_API is not true on $SRC_CONTAINER — clone cannot run"; rc=1
    fi
    [[ -d "$SRC_DATA/0" ]] && ok "source data dir readable: $SRC_DATA/0" \
                           || { bad "cannot read $SRC_DATA/0"; rc=1; }

    hdr "disk"
    local avail_k live_k
    avail_k=$(df -Pk "$(dirname "$HOM_ROOT")" | awk 'NR==2{print $4}')
    live_k=$(sudo du -sk "$SRC_DATA/0" 2>/dev/null | awk '{print $1}')
    say "live db        : $(( live_k / 1024 )) MiB"
    say "free on target : $(( avail_k / 1024 / 1024 )) GiB"
    # snapshot + working copy = two copies
    if (( avail_k > live_k * 3 )); then ok "room for a snapshot and a working copy"
    else bad "not enough free space for two copies of the database"; rc=1; fi
    local bk_k; bk_k=$(sudo du -sk "$SRC_DATA/backups" 2>/dev/null | awk '{print $1}' || echo 0)
    (( bk_k > 50 * 1024 * 1024 )) && \
        warn "$(( bk_k / 1024 / 1024 )) GiB of old backups in $SRC_DATA/backups — consider pruning"

    hdr "mocknet"
    if docker image inspect "$HOM_IMAGE" >/dev/null 2>&1; then
        ok "image present: $HOM_IMAGE"
    else
        warn "image missing: $HOM_IMAGE  (homunculus build)"
    fi
    [[ -d "$SNAPSHOT/0" ]] && ok "snapshot present: $SNAPSHOT" \
                           || warn "no snapshot yet (homunculus clone)"
    if ss -ltn 2>/dev/null | grep -q ":${HOM_SERVICE_PORT}\b"; then
        docker ps --format '{{.Names}}' | grep -qx "$HOM_CONTAINER" \
            && ok "port ${HOM_SERVICE_PORT} held by $HOM_CONTAINER" \
            || { bad "port ${HOM_SERVICE_PORT} is already in use by something else"; rc=1; }
    else
        ok "port ${HOM_SERVICE_PORT} free"
    fi
    [[ -n "$HOM_MINING_PUBKEY" ]] && ok "mining pubkey set" \
        || { bad "HOM_MINING_PUBKEY is unset — the node cannot mine (see README)"; rc=1; }
    [[ -d "$SRC_TREE/src/Chainweb/Version" ]] && ok "build tree: $SRC_TREE" \
        || warn "no build tree at $SRC_TREE (needed only by: homunculus build)"

    hdr "verdict"
    (( rc == 0 )) && ok "ready" || bad "not ready — fix the FAIL lines above"
    return $rc
}

# =============================================================================
# clone
# =============================================================================

cmd_clone() {
    local base="${SRC_SERVICE}/chainweb/0.0/${SRC_NETWORK}"

    hdr "pre-clone height (recorded for the sign-off)"
    local before; before=$(cut_heights "$base") || die "source node not answering"
    say "$before" | sed 's/^/    chain /'

    hdr "requesting a live backup"
    # NOTE: ?backupPact is MANDATORY. Without it only rocksDb is checkpointed and
    # the clone has no Pact state at all.
    local id
    id=$(curl -sS --max-time 60 -X POST "${base}/make-backup?backupPact") \
        || die "make-backup failed"
    id=$(tr -dc '0-9' <<<"$id")
    [[ -n "$id" ]] || die "make-backup returned no identifier"
    local bdir="${SRC_DATA}/backups/${id}"
    ok "backup id $id -> $bdir"

    hdr "waiting for backup-done"
    # The node writes "backup-done" to <backup>/status on success. On failure it
    # writes "backup-failed" to <backup>/0/status -- a DIFFERENT path (upstream
    # bug), so <backup>/status would sit at backup-in-progress forever. Watch
    # both, and time out regardless.
    local waited=0 step=5 limit="${CLONE_TIMEOUT:-1800}" st=""
    while (( waited < limit )); do
        st=$(sudo cat "${bdir}/status" 2>/dev/null || true)
        [[ "$st" == "backup-done" ]] && break
        if [[ "$(sudo cat "${bdir}/0/status" 2>/dev/null || true)" == "backup-failed" ]]; then
            die "the node reported backup-failed (see its logs)"
        fi
        printf '\r    %ss  status=%s   ' "$waited" "${st:-<none>}"
        sleep "$step"; waited=$(( waited + step ))
    done
    printf '\r'
    [[ "$st" == "backup-done" ]] || die "backup did not finish within ${limit}s (status=${st:-<none>})"
    ok "backup complete after ${waited}s"

    hdr "copying to a pristine snapshot"
    # An explicit copy, not the checkpoint itself: RocksDB checkpoints HARDLINK
    # immutable SST files back into the live database. Running a miner directly
    # on those links is safe in principle, but a real copy means (a) the live
    # node is untouchable by anything we do, and (b) the snapshot can be re-used
    # to reset the mocknet instantly between test runs.
    sudo rm -rf "${SNAPSHOT}.new"
    sudo mkdir -p "${SNAPSHOT}.new"
    sudo cp -a "${bdir}/0" "${SNAPSHOT}.new/0"
    sudo rm -rf "$SNAPSHOT"
    sudo mv "${SNAPSHOT}.new" "$SNAPSHOT"
    ok "snapshot at $SNAPSHOT ($(sudo du -sh "$SNAPSHOT" | awk '{print $1}'))"

    if [[ "$KEEP_BACKUP" == "true" ]]; then
        warn "keeping $bdir (KEEP_BACKUP=true) — it hardlinks into the live db"
    else
        sudo rm -rf "$bdir"
        ok "removed the intermediate backup"
    fi

    {
        echo "cloned_at      : $(date -Is)"
        echo "source_node    : $SRC_CONTAINER ($SRC_NETWORK)"
        echo "backup_id      : $id"
        echo "mock_network   : $HOM_NETWORK"
        echo "heights_at_clone:"
        say "$before" | sed 's/^/    chain /'
    } | sudo tee "$MANIFEST" >/dev/null
    ok "manifest written to $MANIFEST"
}

# =============================================================================
# build
# =============================================================================

cmd_build() {
    [[ -d "$SRC_TREE/src/Chainweb/Version" ]] || die "no build tree at $SRC_TREE"
    local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local patcher="${here}/make-mock-version.py"
    [[ -f "$patcher" ]] || die "make-mock-version.py not found next to this script"

    hdr "staging a build tree"
    sudo rm -rf "$BUILD_DIR"
    mkdir -p "$BUILD_DIR"
    # dist-newstyle is a local cabal cache and is not part of the build context
    tar -C "$SRC_TREE" --exclude=dist-newstyle --exclude=.git -cf - . \
        | tar -C "$BUILD_DIR" -xf -
    ok "staged $(du -sh --exclude=dist-newstyle "$BUILD_DIR" | awk '{print $1}') at $BUILD_DIR"
    # Provenance: a sign-off has to be able to say exactly what was built.
    local tree_sha
    tree_sha=$(cd "$BUILD_DIR" && find src node cwtools libs -type f -name '*.hs' \
                 -exec sha256sum {} + | sort | sha256sum | cut -c1-16)
    ok "source digest (haskell sources): $tree_sha"

    hdr "patching the version module"
    python3 "$patcher" --file "$BUILD_DIR/src/Chainweb/Version/Stoa.hs" \
                       --network "$HOM_NETWORK" \
                       --miner-config "$BUILD_DIR/src/Chainweb/Miner/Config.hs"

    hdr "docker build (this is the long part)"
    say "${c_dim}target stoa-node; the dependency layers come from the buildx cache${c_off}"
    docker build "$BUILD_DIR" \
        --target stoa-node \
        -t "$HOM_IMAGE" \
        --build-arg "STOA_VERSION=${HOM_NETWORK}-mocknet" \
        --build-arg "STOA_REVISION=${tree_sha}" \
        --label "com.stoachain.homunculus.network=${HOM_NETWORK}" \
        --label "com.stoachain.homunculus.pow=disabled" \
        --label "com.stoachain.homunculus.source=${tree_sha}"
    ok "built $HOM_IMAGE"
    warn "this image CANNOT run the real network: no version is named 'stoa',"
    warn "so chainweb-node exits at startup. That is deliberate."
}

# =============================================================================
# up / down / reset
# =============================================================================

# Create the container and wait for it to answer. Shared by `up` (which has
# just laid down a fresh working copy) and `restart` (which must not touch it).
start_container() {
    docker network inspect "$HOM_DOCKER_NET" >/dev/null 2>&1 \
        || docker network create "$HOM_DOCKER_NET" >/dev/null

    hdr "starting the mocknet node"
    # Isolation, in order of strength:
    #   1. the version NAME differs -> real nodes 404 us and our mempool rejects
    #      any transaction carrying networkId "stoa"
    #   2. PoW is compiled OFF -> blocks mined here are invalid on mainnet
    #   3. the P2P port is NOT published, bootstraps point at .invalid, and
    #      bootstrap discovery is off -> no inbound, nothing to dial
    #
    # PoW must be turned off in BOTH places, for two different code paths:
    #
    #   --disable-pow (here)      `parseVersion`/`constructVersion` in
    #                             Chainweb/Chainweb/Configuration.hs ends with
    #                             `& versionCheats . disablePow .~ disablePow'`
    #                             -- a plain overwrite from the CLI switch,
    #                             which defaults to False. `runMiner` reads
    #                             THIS version, so without the flag it picks
    #                             localPOW and grinds at mainnet difficulty
    #                             forever: no blocks, no errors, no stall
    #                             warning. Verified 2026-12-09 ("start
    #                             Chainweb.Miner.Miners.localPOW" at Debug).
    #
    #   compiled-in cheat         `prop_block_pow` reads the version from the
    #                             BLOCK HEADER via lookupVersionByCode, which
    #                             short-circuits to the compiled `stoa` and
    #                             never sees the config. So the flag alone is
    #                             not enough either -- mined blocks would fail
    #                             validation.
    #
    # Every other env var here either matches a live fleet slave or is an
    # intended deviation; `homunculus diffenv` enumerates them.
    # FULL_HISTORIC_PACT_STATE must be false: the fleet's Pact state is
    # COMPACTED (earliest history 742,644, not genesis), so a clone that
    # demands full history fails with FullHistoryRequired on all ten chains --
    # the node stays up while pact-service dies in a loop, which looks like a
    # hang rather than an error. The live slaves run false too, so this is the
    # faithful setting as well as the working one.
    docker run -d \
        --name "$HOM_CONTAINER" \
        --network "$HOM_DOCKER_NET" \
        --restart unless-stopped \
        --ulimit nofile=65536:65536 \
        -p "${HOM_SERVICE_BIND}:${HOM_SERVICE_PORT}:1848" \
        -v "${HOM_ROOT}:/hom" \
        -e "DB_DIR=/hom/run" \
        -e "BACKUP_DIR=/hom/checkpoints" \
        -e "CHAINWEB_VERSION=${HOM_NETWORK}" \
        -e "CLUSTER_ID=homunculus" \
        -e "LOG_LEVEL=${HOM_LOG_LEVEL:-info}" \
        -e "P2P_HOSTNAME=${HOM_NETWORK}.invalid" \
        -e "P2P_PORT=1789" \
        -e "SERVICE_PORT=1848" \
        -e "SERVICE_INTERFACE=0.0.0.0" \
        -e "IGNORE_BOOTSTRAP_NODES=true" \
        -e "BOOTSTRAP_REACHABILITY=0" \
        -e "ENABLE_MEMPOOL_P2P=false" \
        -e "ENABLE_MINING_COORDINATION=true" \
        -e "MINING_PUBKEY=${HOM_MINING_PUBKEY}" \
        -e "ENABLE_NODE_MINING=true" \
        -e "NODE_MINING_PUBKEY=${HOM_MINING_PUBKEY}" \
        -e "ALLOW_READS_IN_LOCAL=true" \
        -e "MINING_PAYLOAD_REFRESH_DELAY=2000000" \
        -e "FULL_HISTORIC_PACT_STATE=false" \
        -e "ENABLE_BACKUP_API=true" \
        -e "BLOCK_GAS_LIMIT=2000000" \
        -e "REORG_LIMIT=${HOM_REORG_LIMIT:-480}" \
        -e "EXTRA_FLAGS=--disable-pow ${HOM_EXTRA_FLAGS:-}" \
        "$HOM_IMAGE" >/dev/null
    ok "container $HOM_CONTAINER started"

    hdr "waiting for the service API"
    local waited=0
    while (( waited < 300 )); do
        # Fail fast on a crash loop. `--restart unless-stopped` will happily
        # restart a node that dies on a config error, and waiting out the full
        # timeout for that hides the real message.
        local state; state=$(docker inspect "$HOM_CONTAINER" \
            --format '{{.State.Status}} {{.RestartCount}}' 2>/dev/null || echo "gone 0")
        if [[ "${state%% *}" == "restarting" || "${state%% *}" == "exited" ]] \
           || (( ${state##* } > 0 )); then
            printf '\r'
            bad "the node is crash-looping (state: $state). Last error:"
            docker logs "$HOM_CONTAINER" 2>&1 | grep -v '^\[entrypoint\]' \
                | grep -v '^>>> chainweb-node' | grep -vE '^\s*$' | head -6 | sed 's/^/    /'
            return 1
        fi
        if cut_heights "$HOM_BASE" >/dev/null 2>&1; then
            ok "answering after ${waited}s"
            say ""
            say "  node URL : ${HOM_URL}"
            say "  network  : ${HOM_NETWORK}"
            say "  pact base: ${HOM_BASE}/chain/<c>/pact"
            [[ "$HOM_SERVICE_BIND" == "127.0.0.1" ]] && \
              say "  ${c_dim}reach it from your workstation:  ssh -N -L ${HOM_SERVICE_PORT}:127.0.0.1:${HOM_SERVICE_PORT} ancientintel${c_off}"
            return 0
        fi
        printf '\r    %ss ' "$waited"; sleep 5; waited=$(( waited + 5 ))
    done
    printf '\r'
    bad "no answer after ${waited}s — check: homunculus logs"
    return 1
}

cmd_up() {
    local fresh=false
    [[ "${1:-}" == "--fresh" ]] && { fresh=true; shift; }

    [[ -d "$SNAPSHOT/0" ]] || die "no snapshot — run: homunculus clone"
    docker image inspect "$HOM_IMAGE" >/dev/null 2>&1 || die "no image — run: homunculus build"
    [[ -n "$HOM_MINING_PUBKEY" ]] || die "HOM_MINING_PUBKEY is unset"

    # `up` means "start from the pristine snapshot", and the copy below DELETES
    # the working copy first — every block mined and every contract deployed
    # since the clone goes with it. That is correct for a first start and wrong
    # for everything else, so an existing chain has to be named explicitly.
    #
    # Not hypothetical: changing the mining key on 2026-12-10 needed the
    # container recreated 40 blocks before Unity genesis, with Deploy/PureV69
    # already deployed. `up` would have rolled the chain back to the clone
    # height and taken the deployment with it. `restart` is that operation.
    if [[ -d "$RUN/0" ]] && ! $fresh; then
        bad "a working copy already exists: $RUN"
        say ""
        say "    'up' starts from the pristine snapshot, which DISCARDS it —"
        say "    every block mined and every contract deployed since the clone."
        say ""
        say "      restart the node, keep the chain :  homunculus restart"
        say "      deliberately start over         :  homunculus up --fresh"
        say ""
        exit 1
    fi

    docker rm -f "$HOM_CONTAINER" >/dev/null 2>&1 || true

    hdr "working copy from snapshot"
    sudo rm -rf "$RUN"
    sudo mkdir -p "$RUN"
    sudo cp -a "${SNAPSHOT}/0" "${RUN}/0"
    ok "$RUN ($(sudo du -sh "$RUN" | awk '{print $1}'))"

    start_container
    # THE CHAIN JUST CHANGED UNDERNEATH THE EXPLORER — see `explorer_follow_chain`.
    explorer_follow_chain "$(clone_height || ckpt_height || echo '')"
}

# Recreate the container from the CURRENT config, leaving the working copy
# alone. This is how an edited homunculus.env takes effect — a new mining key,
# a log level, a gas limit: docker cannot change a running container's
# environment, so the container must be replaced. The chain must not be.
cmd_restart() {
    [[ -d "$RUN/0" ]] || die "no working copy at $RUN — run: homunculus up"
    docker image inspect "$HOM_IMAGE" >/dev/null 2>&1 || die "no image — run: homunculus build"
    [[ -n "$HOM_MINING_PUBKEY" ]] || die "HOM_MINING_PUBKEY is unset"

    hdr "restarting, keeping the working copy"
    local h
    h=$(cut_heights "$HOM_BASE" 2>/dev/null | awk '$1==0{print $2}') || true
    ok "chain 0 at ${h:-?} — $RUN kept as it is"
    say "    miner: ${HOM_MINING_PUBKEY}"
    docker rm -f "$HOM_CONTAINER" >/dev/null 2>&1 || true

    start_container
}

# =============================================================================
# checkpoints — roll back to a height you marked, not to the clone
# =============================================================================
#
# WHY THIS IS A COPY AND NOT A REWIND. Chainweb has no operator-facing "rewind
# to height": the Pact checkpointer rewinds only on fork, from inside, and this
# node additionally runs --disable-reset-chain-databases. The only honest way
# back is a copy of the database directory taken while the node is STOPPED,
# which is also how `clone` already works. So "roll back to a previous block"
# means "restore a block you marked", and the naming says so rather than
# implying an arbitrary rewind that is not on offer.
#
# A name must be a plain token: it reaches a command line, and the dashboard
# accepts it from an HTTP request.
ckpt_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$ ]]; }

# Chain 0's height, which is what the checkpoint is named for and listed by.
ckpt_height() { cut_heights "$HOM_BASE" 2>/dev/null | awk '$1==0{print $2}'; }

cmd_checkpoints() {
    hdr "checkpoints"
    [[ -d "$CHECKPOINTS" ]] || { say "    none yet — homunculus checkpoint"; return 0; }
    local any=false n
    for d in "$CHECKPOINTS"/*/; do
        [[ -d "$d/0" ]] || continue
        any=true; n=$(basename "$d")
        local meta="${d}meta.txt" h="?" when="?"
        [[ -f "$meta" ]] && { h=$(awk -F= '$1=="height"{print $2}' "$meta"); \
                              when=$(awk -F= '$1=="taken"{print $2}' "$meta"); }
        printf '    %-24s block %-10s %-20s %s\n' "$n" "${h:-?}" "${when:-?}" \
            "$(sudo du -sh "$d" 2>/dev/null | awk '{print $1}')"
    done
    $any || say "    none yet — homunculus checkpoint"
    [[ -d "$CHECKPOINTS" ]] && say "" && \
        say "    total: $(sudo du -sh "$CHECKPOINTS" 2>/dev/null | awk '{print $1}')"
    return 0
}

# Wait for the node's own backup to report done. Bounded by $2 (default 900s):
# an unbounded wait here would turn a failed backup into a hung command.
backup_wait() {
    local bdir="$1" limit="${2:-900}" waited=0 step=3 st=""
    while (( waited < limit )); do
        st=$(sudo cat "${bdir}/status" 2>/dev/null || true)
        [[ "$st" == "backup-done" ]] && { printf '\r'; return 0; }
        if [[ "$(sudo cat "${bdir}/0/status" 2>/dev/null || true)" == "backup-failed" ]]; then
            printf '\r'; bad "the node reported backup-failed (see: homunculus logs)"; return 1
        fi
        printf '\r    %ss  status=%s   ' "$waited" "${st:-<none>}"
        sleep "$step"; waited=$(( waited + step ))
    done
    printf '\r'; bad "backup did not finish within ${limit}s (status=${st:-<none>})"; return 1
}

cmd_checkpoint() {
    local name="${1:-}"
    [[ -d "$RUN/0" ]] || die "no working copy at $RUN — nothing to checkpoint"
    require_up

    local h; h="$(ckpt_height || true)"
    [[ -n "$name" ]] || name="${h:-manual}"
    ckpt_ok "$name" || die "bad checkpoint name '$name' — letters, digits, . _ - only (max 40)"
    local dest="${CHECKPOINTS}/${name}"
    [[ -e "$dest" ]] && die "checkpoint '$name' already exists — pick another name or delete it"

    # THE NODE CHECKPOINTS ITSELF, AND THAT IS WHAT MAKES THIS ROUTINE.
    #
    # `make-backup` is a RocksDB checkpoint: it HARDLINKS the immutable SST
    # files rather than copying them, so it costs seconds and almost no disk,
    # and THE NODE KEEPS RUNNING throughout. The first version of this command
    # stopped the node and copied 7 GB — which works, and is far too expensive
    # to do before every test. A rollback you cannot afford to prepare for is
    # a rollback you do not have, which is exactly how 2026-12-20 ended up with
    # no mark below the transaction it wanted to erase.
    #
    # ?backupPact IS MANDATORY. Without it only rocksDb is checkpointed and the
    # result carries no Pact state at all — the same trap `clone` documents.
    hdr "checkpoint '$name' at block ${h:-?}"
    local id
    # ${HOM_BASE}, NOT ${HOM_URL}: the backup endpoint lives UNDER the network
    # path (/chainweb/0.0/<network>/make-backup), exactly as `clone` calls it on
    # the live node. The bare host 404s, which reads as "the API is off" rather
    # than "wrong URL" — it cost a wrong diagnosis on 2026-12-20.
    id=$(curl -sS --max-time 60 -X POST "${HOM_BASE}/make-backup?backupPact") \
        || die "make-backup failed — is ENABLE_BACKUP_API=true? (homunculus restart)"
    id=$(tr -dc '0-9' <<<"$id")
    [[ -n "$id" ]] || die "make-backup returned no identifier"
    # WHERE THE NODE ACTUALLY PUTS IT, MEASURED RATHER THAN CONFIGURED.
    #
    # `--backup-directory /hom/checkpoints` is passed and IGNORED: the node logs
    # "making backup to /hom/run/backups/<id>" and writes under <DB_DIR>/backups
    # regardless. That matters far beyond a wrong path, because <DB_DIR> IS $RUN
    # -- the directory `rollback` and `up --fresh` DELETE. Polling the configured
    # location simply hung; trusting it would have put every checkpoint inside
    # the one thing it exists to survive, and destroyed the lot on first restore.
    local bdir="${RUN}/backups/${id}"
    ok "backup id $id -> $bdir"
    backup_wait "$bdir" || die "checkpoint failed"

    # The node names it by timestamp; we name it by what it IS. The rename is
    # within one directory and therefore atomic, so a checkpoint is whole or absent.
    printf 'height=%s\ntaken=%s\nnetwork=%s\nbackup_id=%s\n' \
        "${h:-unknown}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$HOM_NETWORK" "$id" \
        | sudo tee "${bdir}/meta.txt" >/dev/null
    # MOVED OUT OF $RUN, and `mv` rather than `cp` deliberately: within one
    # filesystem a rename is instant AND preserves the hardlinks the RocksDB
    # checkpoint made to the live SST files. Copying here would cost 7 GB and
    # throw away the entire point of using the backup API.
    sudo mkdir -p "$CHECKPOINTS"
    sudo mv "$bdir" "$dest"
    ok "$dest (on disk: $(sudo du -sh "$dest" 2>/dev/null | awk '{print $1}'))"
    say "    the node never stopped."
}
cmd_rollback() {
    local name="${1:-}" keep_explorer=false
    [[ "${2:-}" == "--keep-explorer" ]] && keep_explorer=true
    [[ -n "$name" ]] || { cmd_checkpoints; die "which checkpoint? homunculus rollback <name>"; }
    ckpt_ok "$name" || die "bad checkpoint name '$name'"

    local src="${CHECKPOINTS}/${name}"
    [[ -d "$src/0" ]] || die "no checkpoint '$name' — homunculus checkpoints"
    local h="?"; [[ -f "$src/meta.txt" ]] && h=$(awk -F= '$1=="height"{print $2}' "$src/meta.txt")

    hdr "rolling back to '$name' (block $h)"
    say "    every block mined since is discarded, and the chain will re-mine"
    say "    FORWARD from here — the request keys of the discarded blocks are gone."
    # SAME GUARD AS `checkpoint`, and it matters more here: this one has already
    # deleted the working copy by the time a copy can fail, so an abort without
    # a restart leaves no chain AND no node. `start_container` on a half-copied
    # $RUN will fail its own health wait loudly, which is the right failure to
    # see — far better than a silent stop.
    trap 'bad "rollback failed — restarting the node"; start_container' ERR INT TERM
    cmd_down
    sudo rm -rf "$RUN"
    sudo mkdir -p "$RUN"
    sudo cp -a "${src}/0" "${RUN}/0"
    ok "$RUN restored from $name"

    trap - ERR INT TERM
    start_container

    # THE EXPLORER WOULD OTHERWISE BE AHEAD OF THE CHAIN, describing blocks that
    # no longer exist — measured on 2026-12-20, its Postgres at 846,118 against
    # a node at 846,117. A block explorer confidently showing a chain that is not
    # there is worse than one that is briefly empty, so re-indexing is the
    # DEFAULT and skipping it has to be asked for.
    if $keep_explorer; then
        warn "explorer left as it is — it is now AHEAD of the chain (--keep-explorer)"
    elif docker ps --format '{{.Names}}' | grep -q explorer_backend_homunculus; then
        hdr "re-indexing the explorer from $h"
        cmd_explorer reset "$h"
    else
        say "    explorer is not running — nothing to re-index"
    fi
}

# =============================================================================
# rewind — go back to a block height, and actually STAY there
# =============================================================================
#
# ─────────────────────────────────────────────────────────────────────────────
# WHAT WAS TRIED FIRST, WHY IT LOOKED RIGHT, AND HOW IT FAILED — 2026-12-20
# ─────────────────────────────────────────────────────────────────────────────
# chainweb-node really does have `--initial-block-height-limit INT` ("Reset
# initial cut to this block height"), and it really is what recovered the fleet
# from the 2026-11-09 coinbase bust. It was wired here, run against a live
# mocknet at 846,142 with `rewind 846105`, and it reported success: the node
# came back at 846,107 and the flag was gone.
#
# IT DID NOT HOLD. Within minutes the chain was at 846,118 and climbing, and the
# transaction the rewind was meant to discard — `SWP|C_IssueStandard`, request
# key DUCpC7ZkSn0V…SW08MrzQ — was still in block 846,106 with its ORIGINAL
# request key. The node had walked straight back up its own branch.
#
# THE FLAG RESETS A POINTER; IT DELETES NOTHING. Every block above the target is
# still in rocksDb, still valid, and still heavier than the short branch mining
# from the reset cut — so the cut pipeline re-adopts it immediately. That is not
# a bug in the flag. On the fleet the branch above was INVALID (the coinbase
# halt is exactly what made it unmineable), so nothing could re-adopt it and
# resetting the cut was sufficient. Here the branch above is perfectly good, and
# "perfectly good" is precisely what makes it come back.
#
# SO A REWIND THAT STICKS MUST REPLACE THE DATABASE, not re-point at it — which
# is what a checkpoint is. `rewind <height>` therefore restores the newest
# checkpoint at or below that height and says which height it actually landed
# on. With no such checkpoint it REFUSES, because the alternative is the cosmetic
# rewind above: a command that reports success and leaves the chain where it was.
#
# The lesson is in the verification, not the mechanism: the first version checked
# the height ONCE, immediately after restart, against a +500 tolerance. A node
# that is re-adopting its own branch passes that check easily, because at that
# instant it has only climbed two blocks. A single sample cannot tell "mining
# forward from the rewind" from "climbing back over the old chain" — only the
# IDENTITY of the block above the target can, which is what `rewind_stuck`
# below compares.
#
# Measured bounds, kept because a future cut-reset path would need them:
#   Pact state   BlockHistory 742,644..846,115 — a 103,471-block window
#   --reorg-limit 480 by default; a deeper reorg is refused

# The hash of the block ONE ABOVE the target, which is the only thing that can
# distinguish a real rewind from a re-adoption. Same hash after as before means
# the node is back on the branch the rewind was supposed to abandon.
hash_above() {
    local h="$1"
    curl -sS --max-time 15 "${HOM_BASE}/cut" 2>/dev/null | python3 -c '
import json,sys
try: d = json.load(sys.stdin)
except Exception: sys.exit(1)
c = d.get("hashes", {}).get("0", {})
print(c.get("hash",""))
'
}

pact_earliest() {
    sudo python3 - "$RUN" <<'PYEOF' 2>/dev/null
import sqlite3, sys, os
f = os.path.join(sys.argv[1], "0", "sqlite", "pact-v1-chain-0.sqlite")
try:
    con = sqlite3.connect(f"file:{f}?mode=ro&immutable=1", uri=True)
    print(con.execute("select min(blockheight) from BlockHistory").fetchone()[0])
except Exception:
    pass
PYEOF
}

# The newest checkpoint whose recorded height is <= $1, as "name height".
ckpt_at_or_below() {
    local want="$1"
    [[ -d "$CHECKPOINTS" ]] || return 1
    local best="" besth=-1 n h
    for d in "$CHECKPOINTS"/*/; do
        [[ -d "$d/0" && -f "${d}meta.txt" ]] || continue
        n=$(basename "$d"); h=$(awk -F= '$1=="height"{print $2}' "${d}meta.txt")
        [[ "$h" =~ ^[0-9]+$ ]] || continue
        (( h <= want && h > besth )) && { best="$n"; besth="$h"; }
    done
    [[ -n "$best" ]] && { printf '%s %s' "$best" "$besth"; return 0; }
    return 1
}

cmd_rewind() {
    local want="${1:-}"
    [[ "$want" =~ ^[0-9]{1,12}$ ]] || die "rewind needs a block height — homunculus rewind <height>"

    local hit name h
    if ! hit="$(ckpt_at_or_below "$want")"; then
        bad "no checkpoint at or below block $want"
        say ""
        say "    A rewind only sticks if the database is REPLACED. Re-pointing the cut"
        say "    with --initial-block-height-limit leaves every block above $want in"
        say "    rocksDb, valid and heavier, and the node climbs straight back up it —"
        say "    measured on 2026-12-20, see the comment above this function."
        say ""
        say "    So there has to be a checkpoint from at or below that height:"
        say ""
        cmd_checkpoints
        say ""
        say "      take one now, before the next run :  homunculus checkpoint"
        exit 1
    fi
    name="${hit%% *}"; h="${hit##* }"

    if (( h < want )); then
        warn "nearest checkpoint at or below $want is '$name' at block $h"
        say "    landing on $h, which is $(( want - h )) block(s) earlier than asked."
    fi
    cmd_rollback "$name"
}

cmd_down()  { docker rm -f "$HOM_CONTAINER" >/dev/null 2>&1 && ok "stopped" || warn "not running"; }
cmd_nuke()  { cmd_down; sudo rm -rf "$RUN"; ok "working copy deleted (snapshot kept)"; }
cmd_reset() {
    hdr "resetting to the pristine snapshot"
    cmd_down
    cmd_up --fresh
}

# =============================================================================
# THE EXPLORER MUST BE TOLD WHEN THE CHAIN UNDERNEATH IT IS REPLACED.
# =============================================================================
#
# Reported live, 2026-12-20, after a clone + reset:
#   *"it mixed the databases? i thought that wasnt possible ... the last 3
#    transactions on the master chain are here, but the issued standard is also
#    here, this shouldnt be possible"*
#
# It was not the node. The node was a clean mainnet clone at 846,392 and had
# never heard of the older transaction. The explorer's Postgres held BOTH: rows
# 846,105..846,142 indexed from the PREVIOUS homunculus chain (including that
# `SWP|C_IssueStandard` at 846,106) and rows 846,392+ indexed from the new one.
# One database, two different chains, nothing to tell them apart — so the UI
# listed them together and it read exactly like a corrupted node.
#
# `up --fresh` and `reset` REPLACE the chain and said nothing to the explorer,
# which went on appending. `rollback` already re-indexed because that hazard was
# obvious there; it is the same hazard here and it was missed. The explorer is
# now re-pointed by the SAME call in all three places.
explorer_follow_chain() {
    local h="$1"
    docker ps --format '{{.Names}}' | grep -q explorer_backend_homunculus || {
        say "    explorer is not running — nothing to re-index"; return 0; }
    hdr "re-indexing the explorer from $h"
    say "    the chain under it was replaced; its old rows describe a DIFFERENT chain"
    cmd_explorer reset "$h"
}

# =============================================================================
# observation
# =============================================================================

cmd_status() {
    require_up
    hdr "heights"
    local h; h=$(cut_heights "$HOM_BASE") || die "no cut from $HOM_BASE"
    say "$h" | awk '{printf "    chain %-2s  %s\n", $1, $2}'
    say ""
    say "    min $(awk '{print $2}' <<<"$h" | sort -n | head -1)   max $(awk '{print $2}' <<<"$h" | sort -n | tail -1)"
}

# The only evidence of liveness is a height that MOVES. A halted chain serves
# /local perfectly well from its last block, so every other figure reads healthy
# on a dead chain. Two samples, separated by more than one block time.
cmd_watch() {
    require_up
    local gap="${1:-${WATCH_GAP:-90}}"
    hdr "sample 1"
    local a; a=$(cut_heights "$HOM_BASE") || die "no cut"
    say "$a" | awk '{printf "    chain %-2s  %s\n", $1, $2}'
    say ""
    say "waiting ${gap}s (block delay is 30s per chain; a window shorter than"
    say "that reports healthy chains as stalled)"
    sleep "$gap"
    hdr "sample 2"
    local b; b=$(cut_heights "$HOM_BASE") || die "no cut"
    say "$b" | awk '{printf "    chain %-2s  %s\n", $1, $2}'

    hdr "liveness verdict"
    local stalled=0
    while read -r cid h1; do
        local h2; h2=$(awk -v c="$cid" '$1==c{print $2}' <<<"$b")
        if (( h2 > h1 )); then
            ok "chain $cid  $h1 -> $h2  (+$(( h2 - h1 )))"
        else
            bad "chain $cid  $h1 -> $h2  NOT ADVANCING"
            stalled=$(( stalled + 1 ))
        fi
    done <<<"$a"

    say ""
    if (( stalled == 0 )); then
        ok "all ten chains advanced — observation 1 holds for this window"
        say "${c_dim}This is liveness only. Correctness past the gate is a separate"
        say "observation: _unitylive.py against --node ${HOM_URL} --network ${HOM_NETWORK}${c_off}"
    else
        bad "${stalled} chain(s) did not advance — NOTHING SHIPS"
        say "look for a cause:  homunculus logs --bad"
        return 1
    fi
}

# =============================================================================
# the Homunculus Explorer
# =============================================================================
#
# StoaExplorer, pointed at the mocknet instead of the live chain. It needs no
# fork: `resolveNetworkProfile` falls back to the stoa profile for an unknown
# network id while keeping the name, and Homunculus IS stoa renamed.
#
# The one thing it does need is a START HEIGHT. The mocknet is a clone taken at
# height H, so its inherited 816k blocks are the live chain's history, already
# indexed by the real explorer and of no interest here. SYNC_START_HEIGHT=H
# makes every chain -- chain 0 included -- begin at the clone, which turns a
# multi-day backfill into an empty database that fills as the mocknet mines.
#
# The height is read from the clone manifest, so it always matches the snapshot
# the node is actually running. Pass one explicitly only to override.

EXPLORER_DIR="${EXPLORER_DIR:-/home/ancientbox/ClaudeWS/StoaChain/seers/StoaExplorer/docker/development}"
EXPLORER_PROJECT="${EXPLORER_PROJECT:-homunculus-explorer}"
HOM_EXPLORER_FRONTEND_PORT="${HOM_EXPLORER_FRONTEND_PORT:-3022}"
HOM_EXPLORER_BACKEND_PORT="${HOM_EXPLORER_BACKEND_PORT:-3023}"
EXPLORER_API="http://127.0.0.1:${HOM_EXPLORER_BACKEND_PORT}"

explorer_compose() {
    [[ -d "$EXPLORER_DIR" ]] || die "no explorer at $EXPLORER_DIR"
    ( cd "$EXPLORER_DIR" && \
      HOM_SYNC_START_HEIGHT="${1:-0}" \
      HOM_FRONTEND_PORT="$HOM_EXPLORER_FRONTEND_PORT" \
      HOM_BACKEND_PORT="$HOM_EXPLORER_BACKEND_PORT" \
      HOM_NETWORK_ID="$HOM_NETWORK" \
      HOM_PUBLIC_NODE_URL="http://localhost:${HOM_SERVICE_PORT}" \
      docker compose -p "$EXPLORER_PROJECT" \
        -f docker-compose.yml -f docker-compose.homunculus.yml "${@:2}" )
}

# The height the mocknet was cloned at, straight from the manifest.
clone_height() {
    [[ -f "$MANIFEST" ]] || return 1
    grep -oE 'chain [0-9]+ [0-9]+' "$MANIFEST" | awk '{print $3}' | sort -n | head -1
}

explorer_start_height() {
    local h="${1:-}"
    [[ -z "$h" ]] && h="$(clone_height || true)"
    [[ -n "$h" ]] || die "no clone manifest and no height given — run clone first, or pass one"
    printf '%s' "$h"
}

cmd_explorer() {
    local sub="${1:-status}"; shift || true
    case "$sub" in
      up)
        local h; h="$(explorer_start_height "${1:-}")"
        hdr "starting the Homunculus Explorer at height $h"
        docker network inspect "$HOM_DOCKER_NET" >/dev/null 2>&1 \
            || die "$HOM_DOCKER_NET does not exist — start the mocknet first (homunculus up)"
        explorer_compose "$h" up -d hom-postgres hom-redis hom-backend hom-frontend
        ok "explorer starting; first build can take several minutes"
        say "    UI  http://127.0.0.1:${HOM_EXPLORER_FRONTEND_PORT}"
        say "    API http://127.0.0.1:${HOM_EXPLORER_BACKEND_PORT}"
        say "    ${c_dim}indexing from ${h}; it stays empty until the mocknet mines past it${c_off}"
        ;;
      down)
        hdr "stopping the Homunculus Explorer"
        explorer_compose 0 down
        ok "stopped (its database volume is kept)"
        ;;
      reset)
        # Re-indexing from a different height means starting from an EMPTY
        # database: SYNC_START_HEIGHT only applies to a chain with no rows.
        local h; h="$(explorer_start_height "${1:-}")"
        hdr "re-indexing the Homunculus Explorer from height $h"
        explorer_compose 0 down -v
        ok "database discarded"
        explorer_compose "$h" up -d hom-postgres hom-redis hom-backend hom-frontend
        ok "explorer restarted, indexing from $h"
        ;;
      status)
        hdr "Homunculus Explorer"
        explorer_compose 0 ps 2>/dev/null | tail -n +1
        say ""
        local s; s=$(curl -s --max-time 8 "${EXPLORER_API}/api/v1/stats/sync" 2>/dev/null)
        if [[ -n "$s" ]]; then
            python3 -c '
import json,sys
d=json.loads(sys.argv[1])
print(f"    indexed height : {d.get(\"indexedHeight\")}")
print(f"    node tip       : {d.get(\"nodeTipHeight\")}")
print(f"    indexed blocks : {d.get(\"indexedBlocks\")}")
print(f"    chains         : {d.get(\"chainCount\")}")
' "$s"
            say ""
            say "    ${c_dim}'blocks behind' from this API is meaningless here: it compares a"
            say "    COUNT of indexed blocks against the node's total height, and we"
            say "    deliberately skipped everything below the clone. Compare indexed"
            say "    height against node tip instead.${c_off}"
        else
            warn "API not answering on ${EXPLORER_API}"
        fi
        ;;
      *) die "explorer: unknown subcommand '$sub' (up|down|reset|status)" ;;
    esac
}

# "A mock artefact is not the shipped artefact, so every difference is an
# untested difference and must be enumerated rather than trusted." The same
# applies to the node it runs on.
cmd_diffenv() {
    local l="/tmp/.hom-live.env" h="/tmp/.hom-mock.env"
    docker inspect "$SRC_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' \
        2>/dev/null | grep -E '^[A-Z_]+=' | LC_ALL=C sort > "$l"
    docker inspect "$HOM_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' \
        2>/dev/null | grep -E '^[A-Z_]+=' | LC_ALL=C sort > "$h"
    [[ -s "$l" ]] || die "could not read env from $SRC_CONTAINER"
    [[ -s "$h" ]] || die "could not read env from $HOM_CONTAINER (is it created?)"
    hdr "on the live node, not on the mocknet"
    comm -23 "$l" "$h" | sed 's/^/    /'
    hdr "on the mocknet, not on the live node"
    comm -13 "$l" "$h" | sed 's/^/    /'
    hdr "intended deviations"
    say "    CHAINWEB_VERSION          the rename IS the isolation"
    say "    KNOWN_PEER_INFO absent    nothing to peer with"
    say "    IGNORE_BOOTSTRAP_NODES    do not dial the real network"
    say "    ENABLE_MINING_*           the mocknet must mine its own blocks"
    say "    ENABLE_BACKUP_API=true    the mocknet backs up ITSELF (checkpoints)"
    say "    CLUSTER_ID, SERVICE_PORT  log tag and internal port only"
    say ""
    warn "anything listed above and NOT in that list is an untested difference"
    rm -f "$l" "$h"
}

cmd_logs() {
    if [[ "${1:-}" == "--bad" ]]; then
        hdr "known halt signatures in the node log"
        if docker logs "$HOM_CONTAINER" 2>&1 | grep -nEi "$BAD_PATTERNS" | tail -40; then
            say ""
            warn "matches above — read them before trusting any height"
        else
            ok "none of the known halt signatures present"
        fi
    else
        docker logs -f --tail "${1:-100}" "$HOM_CONTAINER"
    fi
}

# =============================================================================
# the button
# =============================================================================

cmd_all() {
    cmd_doctor || die "preflight failed"
    docker image inspect "$HOM_IMAGE" >/dev/null 2>&1 || cmd_build
    cmd_clone
    cmd_up
    hdr "proving the node mines BEFORE anything is deployed"
    say "A chain that was already stuck tells you nothing about your round."
    cmd_watch
    hdr "ready"
    say "Point OuronetUI's Kadena Override at:"
    say "    host    ${HOM_URL}"
    say "    network ${HOM_NETWORK}"
    say ""
    say "Then send Deploy/PureV69 in order 01..06, and re-run:  homunculus watch"
}

# =============================================================================

case "${1:-}" in
    doctor)  shift; cmd_doctor "$@" ;;
    clone)   shift; cmd_clone  "$@" ;;
    build)   shift; cmd_build  "$@" ;;
    up)      shift; cmd_up     "$@" ;;
    restart) shift; cmd_restart "$@" ;;
    down)    shift; cmd_down   "$@" ;;
    nuke)    shift; cmd_nuke   "$@" ;;
    reset)   shift; cmd_reset  "$@" ;;
    checkpoint)  shift; cmd_checkpoint  "$@" ;;
    checkpoints) shift; cmd_checkpoints "$@" ;;
    rollback)    shift; cmd_rollback    "$@" ;;
    rewind)      shift; cmd_rewind      "$@" ;;
    status)  shift; cmd_status "$@" ;;
    watch)   shift; cmd_watch  "$@" ;;
    logs)    shift; cmd_logs   "$@" ;;
    diffenv) shift; cmd_diffenv "$@" ;;
    explorer) shift; cmd_explorer "$@" ;;
    all)     shift; cmd_all    "$@" ;;
    env)     set | grep -E '^(HOM_|SRC_|BUILD_DIR|SNAPSHOT|CHECKPOINTS|RUN)' | sort ;;
    ""|-h|--help|help)
        sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command: $1  (try: homunculus help)" ;;
esac
