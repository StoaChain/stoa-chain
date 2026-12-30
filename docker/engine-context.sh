#!/usr/bin/env bash
# engine-context.sh SOURCE_REPO OUT_DIR
#
# Make the `pact-engine` build context for an image build that cannot reach the
# Pact engine repository pinned in cabal.project (a private repository, or an
# offline build). OUT_DIR gets
#
#   pact-ultra.git   a bare copy of SOURCE_REPO (any git repository or URL that
#                    holds the pinned commit)
#   gitconfig        tells git to fetch the pinned location from that copy
#
# Then build with
#
#   docker buildx build --build-context pact-engine=OUT_DIR ...
#
# The Dockerfile only bind-mounts this directory into its cabal steps; nothing
# from it is copied into an image layer.
set -eu
[ $# -eq 2 ] || { echo "usage: $0 SOURCE_REPO OUT_DIR" >&2; exit 2; }
SRC=$1
OUT=$2
HERE=$(cd "$(dirname "$0")/.." && pwd)
PROJECT=$HERE/cabal.project

# The location and commit cabal.project pins for the engine (the
# source-repository-package whose location ends in /pact-ultra).
LOC=$(awk '/^ *location: .*\/pact-ultra(\.git)?$/ { print $2; exit }' "$PROJECT")
TAG=$(awk -v loc="$LOC" '$1 == "location:" { hit = ($2 == loc) } hit && $1 == "tag:" { print $2; exit }' "$PROJECT")
[ -n "$LOC" ] && [ -n "$TAG" ] || { echo "no pact-ultra source-repository-package in $PROJECT" >&2; exit 3; }

[ -e "$OUT" ] && { echo "$OUT exists; give a new directory" >&2; exit 4; }
mkdir -p "$OUT"
git clone --quiet --mirror "$SRC" "$OUT/pact-ultra.git"
git -C "$OUT/pact-ultra.git" cat-file -e "$TAG^{commit}" 2>/dev/null \
    || { echo "$SRC does not contain the pinned commit $TAG" >&2; exit 5; }
# cabal fetches the remote HEAD when it syncs an existing checkout, so HEAD
# must name a branch that exists: point it at the pinned commit.
git -C "$OUT/pact-ultra.git" update-ref refs/heads/engine-pin "$TAG"
git -C "$OUT/pact-ultra.git" symbolic-ref HEAD refs/heads/engine-pin

cat > "$OUT/gitconfig" <<EOF
[url "/engine/pact-ultra.git"]
	insteadOf = $LOC
[safe]
	directory = *
EOF
echo "pact-engine context in $OUT: $LOC at $TAG"
