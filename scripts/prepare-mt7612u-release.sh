#!/usr/bin/env bash
set -euo pipefail

base=$(git rev-parse HEAD)
if [[ "$GITHUB_REF" == refs/heads/main ]]; then
  git fetch --no-tags https://github.com/zheznanohana/nekodrop.git refs/heads/main
else
  git fetch --no-tags . HEAD
fi
upstream=$(git rev-parse FETCH_HEAD)
if [[ ${REBUILD:-false} == true ]]; then
  upstream=$(git merge-base "$base" "$upstream")
fi
git switch -c mt7612u-candidate
git config user.name 'github-actions[bot]'
git config user.email '41898282+github-actions[bot]@users.noreply.github.com'

if ! git merge-base --is-ancestor "$upstream" "$base"; then
  if ! git merge --no-ff --no-commit "$upstream"; then
    git rev-parse -q --verify MERGE_HEAD >/dev/null
  fi
  # Keep this fork's reviewed workflows across upstream syncs.
  git restore --source="$base" --staged --worktree -- .github/workflows
  if [[ -n $(git diff --name-only --diff-filter=U) ]]; then
    git diff --name-only --diff-filter=U
    if [[ ${GITHUB_EVENT_NAME:-} == schedule ]]; then
      echo '::warning::Sync blocked by upstream conflicts. Build and publication skipped.'
      {
        echo "### Manual merge required for upstream $upstream"
        echo 'No release or branch was changed. Conflicting files:'
        git diff --name-only --diff-filter=U | sed 's/^/    /'
      } >> "$GITHUB_STEP_SUMMARY"
      echo 'build=false' >> "$GITHUB_OUTPUT"
      exit 0
    fi
    echo '::error::Upstream merge needs manual conflict resolution. No branch or release was changed.'
    exit 1
  fi
  git commit -m "Merge nekodrop upstream ${upstream:0:12}"
elif [[ ${REBUILD:-false} != true ]]; then
  tag=$(gh api "repos/$GITHUB_REPOSITORY/releases?per_page=15" --jq '[.[] | select(.draft == false)][0].tag_name // ""')
  if [[ -n "$tag" ]] && git merge-base --is-ancestor "refs/tags/$tag" "$base" &&
     git diff --quiet "refs/tags/$tag" "$base" -- . ':(exclude).github/workflows/**' \
       ':(exclude)scripts/prepare-mt7612u-release.sh' ':(exclude)scripts/test-mt7612u-release.sh'; then
    echo 'No installer changes since the last release.'
    exit 0
  fi
fi

upstream_version=$(sed -nE 's/^#define AppVersion "([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' installer/nekodrop.iss)
[[ $upstream_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
version="$upstream_version.$GITHUB_RUN_NUMBER"
git bundle create candidate.bundle refs/heads/mt7612u-candidate
{
  echo 'build=true'
  echo "base=$base"
  echo "version=$version"
  echo "revision=$(git rev-parse HEAD)"
  echo "upstream=$upstream"
} >> "$GITHUB_OUTPUT"
