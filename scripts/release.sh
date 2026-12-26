#!/usr/bin/env bash
# Release rules and steps for .github/workflows/main.yml. Run from the repo root.
# Usage: scripts/release.sh version|plan|package|check-manifest|publish
#        scripts/release.sh verify-bundle PATH
set -euo pipefail
export LC_ALL=C

sums=aws-sso-config-generator-checksums.txt
bundle=packslip.sigstore.json

die() {
  echo "::error::$*"
  exit 1
}

# Sets version.
read_version() {
  local found re='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
  found=$(grep -oE 'version: "[^"]*"' mix.exs || true)
  [ "$(printf '%s' "$found" | grep -c .)" = 1 ] ||
    die 'mix.exs must have exactly one version: "..." line. Fix mix.exs.'
  version=${found#*\"}
  version=${version%\"}
  [[ $version =~ $re ]] ||
    die "mix.exs version '$version' is not X.Y.Z or X.Y.Z-suffix. Fix mix.exs."
}

# Sets binaries to the file names that packslip.toml lists.
read_binaries() {
  local name
  binaries=()
  while read -r name; do
    binaries+=("$name")
  done < <(sed -n 's|^path *= *"burrito_out/\([^"]*\)".*|\1|p' packslip.toml)
  [ "${#binaries[@]}" -gt 0 ] || die 'packslip.toml lists no burrito_out/ artifacts. Fix packslip.toml.'
}

# require_files NAME...: burrito_out holds these files and nothing else.
require_files() {
  local want have
  want=$(printf '%s\n' "$@" | sort)
  have=$(ls -A burrito_out)
  [ "$want" = "$have" ] ||
    die "burrito_out must hold exactly: ${want//$'\n'/ }. It holds: ${have//$'\n'/ }. Check the build and download steps."
}

# The release rules. Sets version and action (check, release or skip), or stops.
decide() {
  local event=${GITHUB_EVENT_NAME:-} ref=${GITHUB_REF:-} repo tags assets file missing=
  read_version
  if [[ $version != *-* ]] && [ ! -f "release-notes/$version.md" ]; then
    die "release-notes/$version.md is missing. Add it before merging version $version."
  fi
  case $event in
    pull_request)
      action=check
      return
      ;;
    push | workflow_dispatch) ;;
    *) die "Event '$event' cannot release. Use a pull request, a push or a manual run." ;;
  esac
  if [[ $version == *-* ]]; then
    [ "$event" = workflow_dispatch ] ||
      die "Prerelease $version is not released by a push. Start the release workflow by hand from a branch."
  else
    [ "$ref" = refs/heads/main ] ||
      die "Stable version $version is released only from main, not from $ref. Merge to main, or use a prerelease version."
  fi
  repo=${GITHUB_REPOSITORY:?}
  # matching-refs matches by prefix and answers [] for no match, so a failed
  # call always means GitHub could not be read.
  tags=$(gh api "repos/$repo/git/matching-refs/tags/$version" \
    --jq "map(select(.ref == \"refs/tags/$version\")) | length") ||
    die "Could not read the tags of $repo from GitHub. Run the workflow again."
  case $tags in
    0)
      action=release
      return
      ;;
    1) ;;
    *) die "Unexpected answer from GitHub about tag $version: '$tags'. Run the workflow again." ;;
  esac
  # This endpoint never returns a draft, so a draft fails like a missing release.
  assets=$(gh api "repos/$repo/releases/tags/$version" --jq '.assets[].name') ||
    die "Tag $version exists, but its release could not be read (missing, a draft, or GitHub failed). Fix the release by hand or bump the version in mix.exs."
  read_binaries
  for file in "${binaries[@]}" "$sums" "$bundle"; do
    grep -qxF -- "$file" <<<"$assets" || missing="$missing $file"
  done
  [ -z "$missing" ] ||
    die "Release $version lacks:$missing. Fix the release by hand or bump the version in mix.exs."
  action=skip
}

plan() {
  decide
  printf 'version=%s\naction=%s\n' "$version" "$action" | tee -a "${GITHUB_OUTPUT:-/dev/null}"
}

package() {
  local path name new
  for path in burrito_out/*; do
    name=${path##*/}
    new=${name//_/-}
    [ "$name" = "$new" ] && continue
    [ ! -e "burrito_out/$new" ] || die "burrito_out has both $name and $new. Start from a clean build."
    mv "$path" "burrito_out/$new"
  done
  read_binaries
  require_files "${binaries[@]}"
  (cd burrito_out && shasum -a 256 "${binaries[@]}" >"$sums")
}

# Signs with a throwaway key and no log entry, to check packslip.toml against
# the built binaries. The arguments mirror what the packslip action passes.
check_manifest() {
  local tmp url file files=() artifacts=()
  read_version
  read_binaries
  url=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:?}
  for file in "${binaries[@]}"; do
    files+=("burrito_out/$file")
    artifacts+=(--artifact "burrito_out/$file")
  done
  tmp=$(mktemp -d)
  packslip keygen --out "$tmp/check.key"
  packslip create --key "$tmp/check.key" --no-log --manifest packslip.toml \
    --project "github.com/$GITHUB_REPOSITORY" --version "$version" --out "$tmp" \
    --url-base "$url/releases/download/$version" \
    --notes-url "$url/releases/tag/$version" \
    --source-repo "$url" --tag "$version" --commit "${GITHUB_SHA:?}" \
    "${files[@]}"
  packslip verify "$tmp/$bundle" --pubkey "$tmp/check.pub" --allow-unlogged "${artifacts[@]}"
}

# Verifies a signed bundle against the fingerprint users are told to pin.
verify_bundle() {
  local pin file artifacts=()
  pin=$(grep -oE 'ps1_[A-Za-z0-9]+' README.org | sort -u || true)
  [ "$(printf '%s' "$pin" | grep -c .)" = 1 ] ||
    die 'README.org must name exactly one ps1_ signer fingerprint. Fix README.org.'
  read_binaries
  for file in "${binaries[@]}"; do
    artifacts+=(--artifact "burrito_out/$file")
  done
  packslip verify "$1" --pin "$pin" "${artifacts[@]}"
}

publish() {
  local repo file files=() flags=()
  [ "${GITHUB_ACTIONS:-}" = true ] || die 'publish runs only in GitHub Actions.'
  decide
  case $action in
    release) ;;
    skip)
      echo "Release $version is already complete. Nothing to publish."
      return
      ;;
    *) die "publish cannot run for a $action plan." ;;
  esac
  read_binaries
  require_files "${binaries[@]}" "$sums" "$bundle"
  (cd burrito_out && shasum -a 256 -c "$sums") ||
    die "Checksums do not match the files. Run all jobs again."
  for file in "${binaries[@]}" "$sums" "$bundle"; do
    files+=("burrito_out/$file")
  done
  if [[ $version == *-* ]]; then
    flags=(--prerelease --latest=false --generate-notes)
  else
    flags=(--latest -F "release-notes/$version.md")
  fi
  repo=${GITHUB_REPOSITORY:?}
  # One call: gh uploads to a draft and publishes only when every file is up.
  gh release create "$version" -R "$repo" --target "${GITHUB_SHA:?}" --title "$version" \
    "${flags[@]}" "${files[@]}"
}

case ${1:-} in
  version)
    read_version
    echo "$version"
    ;;
  plan) plan ;;
  package) package ;;
  check-manifest) check_manifest ;;
  verify-bundle) verify_bundle "${2:?usage: release.sh verify-bundle PATH}" ;;
  publish) publish ;;
  *) die "usage: release.sh version|plan|package|check-manifest|verify-bundle PATH|publish" ;;
esac
