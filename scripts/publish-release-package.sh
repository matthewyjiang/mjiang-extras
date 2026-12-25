#!/usr/bin/env bash
# Publishes one rho package that waits in a draft release of this repository:
# signs it, publishes the release, then commits the index that names it and the
# redirect to it. Run by .github/workflows/publish-release-package.yml.
#
# Usage: scripts/publish-release-package.sh FILE SHA256 RELEASE_ID
#
# The release's tag is FILE and its text is SHA256, the checksum of the package
# as rho built it. Signing changes an RPM, so rho uploads that one as
# `unsigned-FILE`, and the signed one takes the name FILE.
#
# Until the final push users see nothing new. Every step can run again: it
# continues with what the last run left, and never replaces a published file.
# Local changes in this checkout are discarded.
#
# Environment: GITHUB_TOKEN with `contents: write`, GITHUB_REPOSITORY,
# GITHUB_API_URL and GITHUB_SERVER_URL as Actions sets them, and GPG_KEY_ID and
# GPG_PASSPHRASE as the signing scripts take them.
set -euo pipefail

die() {
  echo "error: $*" >&2
  exit 1
}

# api METHOD PATH_OR_URL [curl args...]
api() {
  local method="$1" url="$2"
  shift 2
  [[ "$url" == http* ]] || url="$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/$url"
  curl -fsSL -X "$method" -H "Authorization: Bearer $GITHUB_TOKEN" "$@" "$url"
}

# asset NAME FIELD: a field of the release's asset, empty if there is none.
asset() {
  jq -r --arg name "$1" ".assets[] | select(.name == \$name) | .$2" <<<"$release"
}

download_asset() {
  local url
  url="$(asset "$1" url)"
  [[ -n "$url" ]] || die "release $release_id has no asset $1"
  api GET "$url" -H "Accept: application/octet-stream" --output "$2"
}

# Signs the RPM at $package, or takes the one an earlier run signed.
sign_rpm() {
  local repo="$work/repo" reused="" before
  mkdir -p "$repo/fedora/x86_64"
  cp mjiang-extras.gpg "$repo/"
  package="$repo/fedora/x86_64/$file"
  if [[ "$(asset "$file" state)" == uploaded ]]; then
    reused=1
    download_asset "$file" "$package"
  else
    download_asset "unsigned-$file" "$package"
    check_built "$package"
  fi
  before="$(sha256sum < "$package")"
  bash scripts/sign-fedora-repo.sh --repo-dir "$repo"
  if [[ -n "$reused" ]]; then
    [[ "$(sha256sum < "$package")" == "$before" ]] || die "$file in release $release_id isn't signed with our key"
    return
  fi
  # An upload that was cut off leaves an asset that isn't `uploaded`.
  if [[ -n "$(asset "$file" id)" ]]; then
    api DELETE "releases/assets/$(asset "$file" id)"
  fi
  api POST "$(jq -r '.upload_url | sub("{.*"; "")' <<<"$release")?name=$file" \
    -H "Content-Type: application/octet-stream" --data-binary "@$package" >/dev/null
}

check_built() {
  [[ "$(sha256sum < "$1")" == "$sha256  -" ]] || die "$file doesn't have the checksum $sha256"
}

publish_release() {
  if [[ -n "$(asset "unsigned-$file" id)" ]]; then
    api DELETE "releases/assets/$(asset "unsigned-$file" id)"
  fi
  api PATCH "releases/$release_id" -d '{"draft": false}' >/dev/null
}

# Rewrites the index in this checkout so that it names the package.
index_package() {
  if [[ "$file" == *.rpm ]]; then
    bash scripts/publish-rpms.sh "$package"
    bash scripts/sign-fedora-repo.sh
    (cd fedora/x86_64 && sha256sum "$file" >> released.sha256 && rm "$file")
  else
    bash scripts/publish-packages.sh "$package"
    bash scripts/sign-repo.sh
    rm "x86_64/$file"
  fi
  echo "/$dir/$file $public_url 302" >> _redirects
}

# A function, so that bash has read all of it before `git reset` changes it.
main() {
  [[ $# -eq 3 ]] || die "usage: scripts/publish-release-package.sh FILE SHA256 RELEASE_ID"
  file="$1" sha256="$2" release_id="$3"
  local version='[0-9]+\.[0-9]+\.[0-9]+-[0-9]+'
  if [[ "$file" =~ ^rho-coding-agent-$version\.fc[0-9]+\.x86_64\.rpm$ ]]; then
    dir=fedora/x86_64
  elif [[ "$file" =~ ^rho-coding-agent-$version-x86_64\.pkg\.tar\.zst$ ]]; then
    dir=x86_64
  else
    die "not a package of rho: $file"
  fi
  [[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || die "not a sha256: $sha256"
  [[ "$release_id" =~ ^[0-9]+$ ]] || die "not a release id: $release_id"
  public_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/releases/download/$file/$file"

  cd "$(dirname "${BASH_SOURCE[0]}")/.."
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT

  local rules
  rules="$(grep -c '^/' _redirects || true)"
  ((rules < 2000)) || die "_redirects has $rules rules, and Cloudflare Pages takes 2,000: remove the oldest"

  release="$(api GET "releases/$release_id")"
  [[ "$(jq -r .tag_name <<<"$release")" == "$file" ]] || die "release $release_id isn't for $file"
  [[ "$(jq -r .body <<<"$release")" == "$sha256" ]] || die "release $release_id is for another build of $file"

  if [[ "$dir" == fedora/x86_64 ]]; then
    sign_rpm
    [[ "$(rpm -qp --nosignature --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}.rpm' "$package")" == "$file" ]] ||
      die "$file holds another package"
  else
    package="$work/$file"
    download_asset "$file" "$package"
    check_built "$package"
    [[ "$(pacman -Qp "$package")" == "rho-coding-agent $(cut -d- -f4,5 <<<"$file")" ]] ||
      die "$file holds another package"
  fi

  if [[ "$(jq -r .draft <<<"$release")" == true ]]; then
    publish_release
  fi
  curl -fsSL --retry 5 --retry-all-errors --output "$work/public" "$public_url"
  [[ "$(sha256sum < "$work/public")" == "$(sha256sum < "$package")" ]] || die "$public_url isn't the package of this run"

  # As in push-rpms.sh: every writer rewrites the index, so a rebase would
  # conflict. Each attempt starts from a fresh main instead.
  local attempt published newest
  for attempt in 1 2 3 4 5; do
    git fetch --quiet origin main
    git reset --quiet --hard origin/main
    # The redirects say what was published, so a late run can't move the index
    # back to an older version.
    published="$(sed -n "s#^/$dir/\(rho-coding-agent-[^ ]*\) .*#\1#p" _redirects)"
    if grep -qxF "$file" <<<"$published"; then
      echo "$file was already published."
      return 0
    fi
    newest="$(printf '%s\n' "$published" "$file" | sort -V | tail -n 1)"
    [[ "$newest" == "$file" ]] || die "$newest is published already, which is newer than $file"
    index_package
    git add "$dir" _redirects
    git commit --quiet -m "Publish $file"
    if git push --quiet origin HEAD:main; then
      echo "Published $file"
      return 0
    fi
    echo "Push attempt $attempt lost a race; retrying"
    sleep $((attempt * 5))
  done
  die "could not push after $attempt attempts"
}

main "$@"
exit
