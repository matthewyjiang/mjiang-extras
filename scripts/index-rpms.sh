#!/usr/bin/env bash
# Regenerates the repodata of a dnf repo directory, without signing it.
#
# Usage: scripts/index-rpms.sh DIR
#
# RPMs listed in DIR/released.sha256 (`sha256sum` format) live in this
# repository's GitHub releases, and `_redirects` forwards their addresses there.
# createrepo_c drops every package it can't read, so they are fetched, checked
# and indexed, then removed again so that no caller commits them.
set -euo pipefail

dir="${1:?usage: scripts/index-rpms.sh DIR}"
# Each package is alone in a release whose tag is its file name.
releases_url="${RELEASES_URL:-https://github.com/matthewyjiang/mjiang-extras/releases/download}"

fetched=()
trap 'rm -f "${fetched[@]}"' EXIT
if [[ -s "$dir/released.sha256" ]]; then
  while read -r _ file; do
    fetched+=("$dir/$file")
    curl -fsSL --retry 5 --output "$dir/$file" "$releases_url/$file/$file"
  done < "$dir/released.sha256"
  (cd "$dir" && sha256sum --quiet --check released.sha256)
fi

# The old signature no longer matches. gzip metadata (createrepo_c defaults to
# zstd) so the website can read it with the browser's DecompressionStream.
rm -f "$dir/repodata/repomd.xml.asc"
createrepo_c --quiet --general-compress-type=gz "$dir"
