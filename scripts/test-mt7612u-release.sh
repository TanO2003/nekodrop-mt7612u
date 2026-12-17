#!/usr/bin/env bash
# Offline integration tests. Each repository and tag is local to a temporary directory.
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/prepare-mt7612u-release.sh"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
export GITHUB_REF=refs/heads/main GITHUB_RUN_NUMBER=42 GITHUB_REPOSITORY=example/usb
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
export GITHUB_OUTPUT="$root/outputs"
export GITHUB_EVENT_NAME=workflow_dispatch GITHUB_STEP_SUMMARY="$root/summary"
git init -q -b main "$root/upstream"
cd "$root/upstream"
mkdir -p installer .github/workflows
echo '#define AppVersion "3.3.4"' >installer/nekodrop.iss
echo upstream >.github/workflows/release.yml
echo base >radio
git add .
git commit -qm base
git clone -q . "$root/fork"
cd "$root/fork"
echo usb >radio
echo reviewed >.github/workflows/release.yml
git commit -qam usb
git tag v3.3.4.41
gh() { echo v3.3.4.41; }
export -f gh
check() {
  git clone -q "$root/fork" "$root/$1"
  cd "$root/$1"
  git config "url.$root/upstream.insteadOf" https://github.com/zheznanohana/nekodrop.git
  : >"$GITHUB_OUTPUT"
  bash "$script"
}
check unchanged
test ! -s "$GITHUB_OUTPUT" && test ! -e candidate.bundle || exit 1
echo reviewed-again >"$root/fork/.github/workflows/release.yml"
git -C "$root/fork" commit -qam workflow-only
check workflow_only
test ! -s "$GITHUB_OUTPUT" && test ! -e candidate.bundle || exit 1
REBUILD=true check forced
grep -qx version=3.3.4.42 "$GITHUB_OUTPUT"
git bundle verify candidate.bundle
cd "$root/upstream"
echo new >feature
echo changed >.github/workflows/release.yml
git add .
git commit -qm feature
check merged
test "$(cat feature)" = new
test "$(cat .github/workflows/release.yml)" = reviewed-again
test "$(cat radio)" = usb
git bundle verify candidate.bundle
cd "$root/upstream"
echo incompatible >radio
git commit -qam incompatible
if check conflict >"$root/conflict.log" 2>&1; then exit 1; fi
grep -q 'manual conflict resolution' "$root/conflict.log"
test ! -s "$GITHUB_OUTPUT"
test ! -e candidate.bundle
GITHUB_EVENT_NAME=schedule check scheduled
grep -qx build=false "$GITHUB_OUTPUT"
grep -q radio "$GITHUB_STEP_SUMMARY"
test ! -e candidate.bundle
REBUILD=true check pinned
test "$(git rev-parse HEAD)" = "$(git -C "$root/fork" rev-parse HEAD)"
git bundle verify candidate.bundle
echo 'USB release tests passed (unchanged, workflow-only, forced, merge, conflict, scheduled, pinned)'
