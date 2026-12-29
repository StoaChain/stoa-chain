#!/usr/bin/env bash
# =============================================================================
# netns-node.sh -- run a Homunculus mock BINARY (not an image) on a private
# database copy, inside its own LOOPBACK-ONLY network namespace.
# =============================================================================
#
# For scratch and A/B instances on the build boxes: dry runs of acceptance
# scenarios, a disposable node for a test expected to halt it, and two-node
# peering (two nodes in ONE namespace talk over 127.0.0.1 and nothing else).
#
#   netns-node.sh start   NAME BIN DB_DIR [--svc 29848] [--p2p 29789]
#                         [--miner PUBKEY] [--netns NS] [--log-level info]
#                         [--rts "-N4"] [--mem 4G] [--env NAME=VALUE]...
#                         [-- EXTRA chainweb-node flags...]
#                         --mem puts the node in a transient systemd scope with
#                         MemoryMax (and no swap): on a box with little free RAM
#                         next to live nodes, the mock dies instead of the box
#                         swapping the live nodes out.
#   netns-node.sh restart NAME          same arguments as the last start
#   netns-node.sh stop    NAME          SIGINT, then SIGKILL after 60 s
#   netns-node.sh status  NAME          pid, rss, heights, nodeLatestBehaviorHeight
#   netns-node.sh exec    NAME CMD...   run CMD inside the namespace (as you)
#   netns-node.sh destroy NAME          stop, and delete the namespace if unused
#   netns-node.sh hold    NAME HOURS START-ARGS...
#                         start, then keep it until ~/.netns-node/NAME/STOP exists
#                         or HOURS pass, then destroy. Give THIS to ~/r2lock.sh, so
#                         the box's replay lock is held for exactly the node's life:
#                           setsid nohup ~/r2lock.sh bash netns-node.sh hold t6b 4 \
#                             BIN DB --miner PUB --mem 4G > hold.log 2>&1 < /dev/null &
#                         Logs node RSS, MemAvailable and swap every 60 s to
#                         ~/.netns-node/NAME/mem.log (is there room for it?).
#
# Isolation is the namespace, not flags: it holds a loopback interface and
# nothing else, so the node cannot reach a real peer and nothing outside can
# reach it (the same construction as the R2 replay runner). Reach its API with
# `exec`. Bootstrap discovery is off and the mock's bootstrap is .invalid on
# top of that.
#
# On a PRODUCTION box (both build boxes are): wrap `start` in ~/r2lock.sh, one
# node run at a time per box, and never use a port or name of the long-lived
# homunculus (19848 / homunculus-node). Every process is niced.
#
# State: ~/.netns-node/NAME/{args,log}. A namespace is named hom-NAME unless
# --netns shares one with another NAME (S12: both nodes in one namespace).
# =============================================================================

set -euo pipefail

STATE_ROOT="${NETNS_NODE_STATE:-$HOME/.netns-node}"
ME="$(id -un)"

die()  { printf 'netns-node: %s\n' "$*" >&2; exit 1; }
say()  { printf '%s\n' "$*"; }

valid_name() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,20}$ ]] || die "bad name '$1' (a-z 0-9 -, max 21)"; }

ns_of() { cat "$STATE_ROOT/$1/netns" 2>/dev/null || echo "hom-$1"; }

ns_ensure() {
    local ns="$1"
    if ! sudo -n ip netns list | awk '{print $1}' | grep -qx "$ns"; then
        sudo -n ip netns add "$ns"
    fi
    sudo -n ip netns exec "$ns" ip link set lo up
    # refuse anything but loopback (a veth would make this a network, not a box)
    if sudo -n ip netns exec "$ns" ip -o link show | grep -v ': lo:' | grep -q .; then
        die "namespace $ns has a non-loopback interface -- refusing"
    fi
}

node_pids() {   # the node process(es) in NAME's namespace: its binary, its DB
    local name="$1" ns db bin
    ns="$(ns_of "$name")"
    db="$(sed -n 's/^db=//p' "$STATE_ROOT/$name/args" 2>/dev/null)"
    bin="$(sed -n 's/^bin=//p' "$STATE_ROOT/$name/args" 2>/dev/null)"
    [[ -n "$db" && -n "$bin" ]] || return 0
    local p
    for p in $(sudo -n ip netns pids "$ns" 2>/dev/null); do
        [[ "$(sudo -n readlink "/proc/$p/exe" 2>/dev/null)" == "$bin" ]] || continue
        if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q -- "--database-directory $db "; then
            echo "$p"
        fi
    done
}

cmd_start() {
    local name="$1" bin="$2" db="$3"; shift 3
    valid_name "$name"
    local svc=29848 p2p=29789 miner="" ns="hom-$name" lvl=info rts="-N4" mem="" extra=() envs=()
    while (( $# )); do
        case "$1" in
            --svc) svc="$2"; shift 2 ;;
            --p2p) p2p="$2"; shift 2 ;;
            --miner) miner="$2"; shift 2 ;;
            --netns) ns="$2"; shift 2 ;;
            --log-level) lvl="$2"; shift 2 ;;
            --rts) rts="$2"; shift 2 ;;
            --mem) mem="$2"; shift 2 ;;
            --env) [[ "$2" =~ ^[A-Z_][A-Z0-9_]*= ]] || die "--env wants NAME=VALUE"
                   envs+=("$2"); shift 2 ;;
            --) shift; extra=("$@"); break ;;
            *) die "unknown option $1" ;;
        esac
    done
    bin="$(readlink -f "$bin")"; db="$(readlink -f "$db")"
    [[ -x "$bin" ]] || die "no executable at $bin"
    [[ -d "$db/0/rocksDb" ]] || die "no database at $db (expected $db/0/rocksDb)"
    [[ "$svc" != 19848 && "$svc" != 19850 ]] || die "port $svc belongs to the long-lived homunculus"
    [[ -n "$(node_pids "$name" 2>/dev/null)" ]] && die "$name is already running"

    mkdir -p "$STATE_ROOT/$name"
    {
        echo "bin=$bin"; echo "db=$db"; echo "svc=$svc"; echo "p2p=$p2p"; echo "miner=$miner"
        echo "lvl=$lvl"; echo "rts=$rts"; echo "mem=$mem"
        # ONE prefix, then every element shell-quoted (printf repeats its whole
        # format per argument, so the prefix must not be part of it)
        printf 'envs='; (( ${#envs[@]} )) && printf '%q ' "${envs[@]}"; echo
        printf 'extra='; (( ${#extra[@]} )) && printf '%q ' "${extra[@]}"; echo
    } > "$STATE_ROOT/$name/args"
    echo "$ns" > "$STATE_ROOT/$name/netns"
    ns_ensure "$ns"

    local args=(
        --chainweb-version homunculus
        --database-directory "$db"
        --p2p-hostname 127.0.0.1 --p2p-interface 127.0.0.1 --p2p-port "$p2p"
        --service-interface 127.0.0.1 --service-port "$svc"
        --log-level "$lvl"
        --bootstrap-reachability 0 --enable-ignore-bootstrap-nodes
        --no-full-historic-pact-state --disable-reset-chain-databases --allowReadsInLocal
        --block-gas-limit 2000000 --min-gas-price 0.00000001 --reorg-limit 480
        --disable-pow
    )
    if [[ -n "$miner" ]]; then
        args+=(--enable-mining-coordination "--mining-public-key=$miner"
               --mining-payload-refresh-delay 2000000
               --enable-node-mining "--node-mining-public-key=$miner")
    else
        args+=(--disable-node-mining)
    fi
    args+=("${extra[@]}")
    # shellcheck disable=SC2206
    local rtsa=(+RTS -T $rts -RTS)
    local log="$STATE_ROOT/$name/log"
    echo "=== $(date -u +%FT%TZ) start $name ns=$ns bin=$bin md5=$(md5sum < "$bin" | cut -c1-32)" >> "$log"
    echo ">>> ${args[*]}" >> "$log"
    local scope=()
    [[ -n "$mem" ]] && scope=(systemd-run --scope -q --unit "netns-node-$name-$$"
                              -p "MemoryMax=$mem" -p MemorySwapMax=0)
    # sudo resets the environment: anything the node must see goes through env(1)
    sudo -n setsid "${scope[@]}" ip netns exec "$ns" runuser -u "$ME" -- env "${envs[@]}" nice -n 19 ionice -c3 \
        "$bin" "${args[@]}" "${rtsa[@]}" >> "$log" 2>&1 < /dev/null &
    disown || true
    local waited=0
    while (( waited < 600 )); do
        sleep 5; waited=$(( waited + 5 ))
        if [[ -z "$(node_pids "$name")" ]]; then
            tail -20 "$log" >&2; die "$name exited during startup (log: $log)"
        fi
        if sudo -n ip netns exec "$ns" curl -sf --max-time 5 "http://127.0.0.1:$svc/info" >/dev/null 2>&1; then
            say "$name up after ${waited}s: ns=$ns svc=127.0.0.1:$svc p2p=127.0.0.1:$p2p log=$log"
            return 0
        fi
    done
    die "$name did not answer within 600s (log: $log)"
}

cmd_stop() {
    local name="$1" p waited=0
    local pids; pids="$(node_pids "$name")"
    [[ -n "$pids" ]] || { say "$name: not running"; return 0; }
    for p in $pids; do sudo -n kill -INT "$p" 2>/dev/null || true; done
    while (( waited < 60 )); do
        [[ -z "$(node_pids "$name")" ]] && { say "$name stopped"; return 0; }
        sleep 2; waited=$(( waited + 2 ))
    done
    for p in $(node_pids "$name"); do sudo -n kill -KILL "$p" 2>/dev/null || true; done
    say "$name killed after 60s"
}

cmd_restart() {
    local name="$1"
    [[ -f "$STATE_ROOT/$name/args" ]] || die "$name was never started"
    local bin db svc p2p miner lvl rts extra ns
    bin="$(sed -n 's/^bin=//p' "$STATE_ROOT/$name/args")"
    db="$(sed -n 's/^db=//p' "$STATE_ROOT/$name/args")"
    svc="$(sed -n 's/^svc=//p' "$STATE_ROOT/$name/args")"
    p2p="$(sed -n 's/^p2p=//p' "$STATE_ROOT/$name/args")"
    miner="$(sed -n 's/^miner=//p' "$STATE_ROOT/$name/args")"
    lvl="$(sed -n 's/^lvl=//p' "$STATE_ROOT/$name/args")"
    rts="$(sed -n 's/^rts=//p' "$STATE_ROOT/$name/args")"
    extra="$(sed -n 's/^extra=//p' "$STATE_ROOT/$name/args")"
    local mem envs; mem="$(sed -n 's/^mem=//p' "$STATE_ROOT/$name/args")"
    envs="$(sed -n 's/^envs=//p' "$STATE_ROOT/$name/args")"
    ns="$(ns_of "$name")"
    cmd_stop "$name"
    local more=(); [[ -n "$miner" ]] && more+=(--miner "$miner")
    [[ -n "$mem" ]] && more+=(--mem "$mem")
    local e; eval "local en=($envs)"
    for e in "${en[@]}"; do more+=(--env "$e"); done
    eval "local ex=($extra)"
    # shellcheck disable=SC2154
    cmd_start "$name" "$bin" "$db" --svc "$svc" --p2p "$p2p" --netns "$ns" --log-level "$lvl" \
        --rts "$rts" "${more[@]}" -- "${ex[@]}"
}

cmd_status() {
    local name="$1" ns svc pids
    ns="$(ns_of "$name")"; svc="$(sed -n 's/^svc=//p' "$STATE_ROOT/$name/args" 2>/dev/null)"
    pids="$(node_pids "$name")"
    if [[ -z "$pids" ]]; then say "$name: not running"; return 1; fi
    say "$name: pid $pids, rss $(ps -o rss= -p "${pids%% *}" | awk '{printf "%.0f MiB", $1/1024}'), ns $ns"
    sudo -n ip netns exec "$ns" curl -s --max-time 10 "http://127.0.0.1:$svc/info" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print("  version", d["nodeVersion"], d["nodePackageVersion"], " latestBehavior", d["nodeLatestBehaviorHeight"])'
    sudo -n ip netns exec "$ns" curl -s --max-time 10 \
        "http://127.0.0.1:$svc/chainweb/0.0/homunculus/cut" | python3 -c '
import json,sys
h={int(k):v["height"] for k,v in json.load(sys.stdin)["hashes"].items()}
print("  heights", " ".join(f"{c}:{h[c]}" for c in sorted(h)), " min", min(h.values()), "max", max(h.values()))'
}

cmd_exec() {
    local name="$1"; shift
    sudo -n ip netns exec "$(ns_of "$name")" runuser -u "$ME" -- "$@"
}

cmd_destroy() {
    local name="$1" ns; ns="$(ns_of "$name")"
    cmd_stop "$name"
    if [[ -z "$(sudo -n ip netns pids "$ns" 2>/dev/null)" ]]; then
        sudo -n ip netns delete "$ns" 2>/dev/null && say "namespace $ns deleted" || true
    else
        say "namespace $ns still has processes (another node?) -- kept"
    fi
}

mem_sample() {   # one line: time, node RSS MiB, MemAvailable MiB, swap used MiB
    local name="$1" pids rss=0 p
    pids="$(node_pids "$name")"
    for p in $pids; do rss=$(( rss + $(ps -o rss= -p "$p" 2>/dev/null || echo 0) )); done
    awk -v t="$(date -u +%FT%TZ)" -v rss="$(( rss / 1024 ))" '
        /^MemAvailable:/ {a=$2} /^SwapTotal:/ {st=$2} /^SwapFree:/ {sf=$2}
        END {printf "%s node_rss_mib=%s mem_available_mib=%d swap_used_mib=%d\n", t, rss, a/1024, (st-sf)/1024}
    ' /proc/meminfo
}

cmd_hold() {
    local name="$1" hours="$2"; shift 2
    [[ "$hours" =~ ^[0-9]{1,2}$ ]] || die "hold: HOURS must be a small integer"
    valid_name "$name"
    mkdir -p "$STATE_ROOT/$name"
    rm -f "$STATE_ROOT/$name/STOP"
    echo "$(date -u +%FT%TZ) baseline (before start): $(mem_sample "$name" | cut -d' ' -f3-)" \
        >> "$STATE_ROOT/$name/mem.log"
    cmd_start "$name" "$@" || exit 1
    local end=$(( $(date +%s) + hours * 3600 ))
    while [[ ! -e "$STATE_ROOT/$name/STOP" ]] && (( $(date +%s) < end )); do
        mem_sample "$name" >> "$STATE_ROOT/$name/mem.log"
        sleep 60
    done
    cmd_destroy "$name"
    rm -f "$STATE_ROOT/$name/STOP"
    echo "$(date -u +%FT%TZ) released" >> "$STATE_ROOT/$name/mem.log"
}

case "${1:-}" in
    start)   shift; (( $# >= 3 )) || die "start NAME BIN DB_DIR [...]"; cmd_start "$@" ;;
    hold)    shift; (( $# >= 4 )) || die "hold NAME HOURS BIN DB_DIR [...]"; cmd_hold "$@" ;;
    stop)    shift; cmd_stop "${1:?name}" ;;
    restart) shift; cmd_restart "${1:?name}" ;;
    status)  shift; cmd_status "${1:?name}" ;;
    exec)    shift; n="${1:?name}"; shift; cmd_exec "$n" "$@" ;;
    destroy) shift; cmd_destroy "${1:?name}" ;;
    *) sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
