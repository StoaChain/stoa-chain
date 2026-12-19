#!/usr/bin/env bash
# Upgrade every StoaChain node on THIS host to v3.2.1-stoa.3.
#   DRY RUN:  ./stoa-upgrade.sh
#   APPLY:    ./stoa-upgrade.sh --apply
set -uo pipefail
OLD=v3.2.1-stoa.2
NEW=v3.2.1-stoa.3
IMG=ghcr.io/stoachain/stoa-node
APPLY=0; [ "${1:-}" = "--apply" ] && APPLY=1

mapfile -t NODES < <(docker ps -a --filter "ancestor=$IMG:$OLD" --format '{{.Names}}')
if [ ${#NODES[@]} -eq 0 ]; then echo "No containers on $IMG:$OLD here."; exit 0; fi
echo "Found ${#NODES[@]} node(s) on $OLD"; echo

[ $APPLY -eq 1 ] && { echo ">> docker pull $IMG:$NEW"; docker pull "$IMG:$NEW" || exit 1; echo; }

for n in "${NODES[@]}"; do
  cf=$(docker inspect "$n" --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}')
  echo "--- $n"
  if [ -z "$cf" ] || [ ! -f "$cf" ]; then echo "    !! no compose file ($cf) - upgrade by hand"; continue; fi
  if ! grep -q "$IMG:$OLD" "$cf"; then echo "    !! $OLD not found in $cf - inspect by hand"; continue; fi
  echo "    compose: $cf"
  if [ $APPLY -eq 1 ]; then
    cp -n "$cf" "$cf.bak-$OLD"
    sed -i "s|$IMG:$OLD|$IMG:$NEW|g" "$cf"
    docker compose -f "$cf" up -d && echo "    -> restarted on $NEW"
  else
    echo "    would: sed $OLD -> $NEW, then docker compose up -d   [DRY RUN]"
  fi
done

echo; echo "=== verify: every node must report 600001 ==="
for n in "${NODES[@]}"; do
  # service-API port differs per node (1848 on bootstraps, 184xx on slaves),
  # so try every host-mapped port and keep the first that answers /info
  info=""
  for hp in $(docker port "$n" 2>/dev/null | sed 's/.*://' | sort -u); do
    r=$(curl -s --max-time 5 "http://127.0.0.1:$hp/info" 2>/dev/null)
    case "$r" in *nodeLatestBehaviorHeight*) info=$r; break;; esac
  done
  bh=$(echo "$info" | grep -oE '"nodeLatestBehaviorHeight":[0-9]+' | cut -d: -f2)
  case "$bh" in
    600001) echo "  $n: $bh  OK";;
    "")     echo "  $n: no answer yet (still starting?)";;
    *)      echo "  $n: $bh  *** STILL OLD ***";;
  esac
done
