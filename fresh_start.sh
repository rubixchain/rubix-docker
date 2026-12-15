#!/usr/bin/env bash
# Reset Docker's build cache, rebuild, and restart every node in this folder.
# Use it when an update fails with errors such as "snapshot ... does not exist",
# "missing parent ... bucket: not found" or "blob not found".
#
#   ./fresh_start.sh          # show the plan, ask, then do it
#   ./fresh_start.sh --yes    # same, no prompts
#
# Node data is KEPT: DIDs, keys, tokens and databases are never deleted.
# Branch-built nodes get the latest commits of their branch.
#
# Order matters: images are repaired and built first, and nodes are stopped only
# once that has worked. Each node is then recreated (down + up), which also gives it
# a new Docker network. Ports, network mode and version come from its .env.nodeN.
#
# If clearing the cache is not enough, the script renames Docker's buildkit folder
# and restarts Docker. That needs sudo and briefly stops ALL containers on this host,
# so it asks first (unless --yes).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
. ./common.sh

API_WAIT="${API_WAIT:-180}"      # seconds to wait for the node APIs at the end
ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --yes|-y)  ASSUME_YES=1;;
    -h|--help) print_usage_header "$0"; exit 0;;
    *) echo "unknown argument: $arg"; echo; print_usage_header "$0"; exit 1;;
  esac
done

die() { echo; echo "ERROR: $*" >&2; exit 1; }

confirm() {
  local ans=""
  [ "$ASSUME_YES" -eq 1 ] && return 0
  [ -t 0 ] || die "not an interactive shell; re-run with --yes."
  read -r -p "$1 [y/N] " ans || ans=""
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

# ── 1. checks: nothing is changed here ──────────────────────────────────────
docker info >/dev/null 2>&1 || die "can't talk to Docker. Is it running, and are you in the docker group?"
nodes="$(node_indices)"
[ -n "$nodes" ] || die "no nodes found here (no .env.nodeN files)."

echo "Nodes in $(pwd):"
pg_versions=""
for i in $nodes; do
  envf=".env.node${i}"
  data="$(getenvv "$envf" DATA_PATH)"; data="${data:-./data/node${i}}"
  # Starting a node whose data has gone missing would create a new, empty one.
  for d in db app; do
    [ -d "$data/$d" ] || die "node $i has no $data/$d. Its data may be missing or on an unmounted disk. Nothing was changed."
  done
  branch="$(getenvv "$envf" BUILD_BRANCH)"
  printf "  node %-3s %-9s %-22s %s\n" "$i" "$(getenvv "$envf" NETWORK_MODE)" \
    "${branch:-$(getenvv "$envf" RUBIX_VERSION)}" "$data"
  pg="$(getenvv "$envf" POSTGRES_VERSION)"; pg="${pg:-18}"
  case " $pg_versions " in *" $pg "*) ;; *) pg_versions="${pg_versions}${pg_versions:+ }${pg}";; esac
done
echo
echo "This clears Docker's build cache, rebuilds, then recreates the nodes above."
echo "Node data is kept. Branch builds get the latest code on their branch."
confirm "Proceed?" || { echo "Nothing was changed."; exit 0; }

# ── 2. Postgres image ───────────────────────────────────────────────────────
for pg in $pg_versions; do
  echo; echo "── checking postgres:$pg"
  if ! docker run --rm --network none "postgres:$pg" postgres --version; then
    echo "postgres:$pg is damaged or missing; downloading it again ..."
    docker image rm -f "postgres:$pg" >/dev/null 2>&1 || true
    docker pull "postgres:$pg" || die "couldn't download postgres:$pg. No nodes were stopped."
    docker run --rm --network none "postgres:$pg" postgres --version \
      || die "postgres:$pg still doesn't run. No nodes were stopped."
  fi
done

# ── 3. build cache + node images ────────────────────────────────────────────
build_all() {
  local i
  for i in $nodes; do
    echo; echo "── building image for node $i"
    ./node.sh build "$i" || return 1
  done
}

reset_buildkit() {
  local root dir stamp moved=0 _
  root="$(docker info -f '{{.DockerRootDir}}')"
  dir="$root/buildkit"
  stamp="$(date +%Y%m%d-%H%M%S)"
  command -v systemctl >/dev/null 2>&1 || die "no systemctl here; reset $dir by hand. No nodes were changed."
  sudo test -d "$dir" || die "no build cache folder at $dir. No nodes were changed."
  sudo systemctl stop docker.socket 2>/dev/null || true
  if sudo systemctl stop docker && sudo mv "$dir" "$dir.broken-$stamp"; then moved=1; fi
  sudo systemctl start docker || die "Docker did not start again. Check: sudo journalctl -u docker"
  [ "$moved" -eq 1 ] || die "couldn't move $dir aside."
  echo "Old build cache kept at $dir.broken-$stamp (safe to delete once all is well)."
  for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && return 0; sleep 2; done
  die "Docker is not responding after the restart."
}

echo; echo "── clearing the build cache"
docker builder prune -af >/dev/null || echo "(prune reported an error; continuing)"

if ! build_all; then
  echo
  echo "The build failed. If the error above mentions a snapshot, parent or blob that is"
  echo "missing, Docker's build cache needs a full reset. That restarts Docker, so ALL"
  echo "containers on this host stop briefly:"
  docker ps --format '  {{.Names}}' || true
  confirm "Reset it and try again?" || die "stopped. No nodes were changed."
  reset_buildkit
  build_all || die "the build still fails, so the cause is not the build cache. It may be Docker's
       image store, the network, disk space or the code itself: see the error above.
       The nodes were not recreated and their data is untouched."
fi

# ── 4. recreate the nodes ───────────────────────────────────────────────────
failed=""
for i in $nodes; do
  echo; echo "── restarting node $i"
  if ! { ./node.sh down "$i" && ./node.sh up "$i"; }; then
    echo "node $i FAILED to start; continuing with the rest."
    failed="${failed}${failed:+ }${i}"
  fi
done

# ── 5. check each API from the host ─────────────────────────────────────────
# Docker's "healthy" is tested inside the container, so it misses network faults.
echo; echo "── waiting for the node APIs (up to ${API_WAIT}s)"
deadline=$(( $(date +%s) + API_WAIT ))
for i in $nodes; do
  case " $failed " in *" $i "*) continue;; esac
  port="$(getenvv ".env.node${i}" API_PORT)"; port="${port:-20000}"
  while :; do
    if out="$(curl -fsS --max-time 5 "http://127.0.0.1:${port}/rubix/v1/dids" 2>/dev/null)"; then
      count="$(printf '%s' "$out" | grep -o 'bafybmi[a-z0-9]*' | wc -l | tr -d '[:space:]' || true)"
      peers="$(docker exec -e IPFS_PATH=/app/data/.ipfs "node${i}-node" /app/ipfs swarm peers 2>/dev/null \
        | wc -l | tr -d '[:space:]' || true)"
      printf "  node %-3s OK   port %s, %s DID(s), %s peer(s)\n" "$i" "$port" "$count" "$peers"
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      printf "  node %-3s NO ANSWER on port %s (see ./node.sh logs %s)\n" "$i" "$port" "$i"
      failed="${failed}${failed:+ }${i}"
      break
    fi
    sleep 3
  done
done

echo
if [ -n "$failed" ]; then echo "Needs attention: node(s) $failed. Their data is untouched."; exit 1; fi
echo "Done. All nodes are up."
