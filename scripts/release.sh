#!/usr/bin/env bash
# One-command release for agtop: bump, fan out, repair, verify.
#
#   scripts/release.sh 2.5.2          # full release of a new version
#   scripts/release.sh --resume 2.5.1 # existing tag: repair + local steps + verify
#   scripts/release.sh --verify 2.5.1 # read-only: report every channel
#
# Flow:
#   1. Preflight   clean main in sync with origin; fmt/clippy/tests;
#                  required repo secrets present; winget fork synced.
#   2. Bump        Cargo.toml + Cargo.lock, commit, push.  auto-tag.yml
#                  tags vX.Y.Z and dispatches release.yml, which builds
#                  5 platforms and publishes GitHub Release, Homebrew,
#                  AUR, apt, crates.io, npm and winget.
#   3. Watch       wait for the Release run; for each failed channel
#                  job apply the known fix and retry it once:
#                    winget  -> sync fork, rerun job
#                    apt     -> dispatch publish-apt.yml for the tag
#                    others  -> rerun job
#   4. Local       steps CI cannot do:
#                    crates.io -> `cargo publish` from the tag if still missing
#                    npm       -> `npm publish` from the tag if still missing
#                                 (npm asks for 2FA in the browser)
#                    PPA       -> packages/ppa/build.sh per series, signed
#                                 with PPA_KEY (gpg shows a passphrase popup)
#   5. Verify      query every registry and print a table.
#
# Environment:
#   PPA_SERIES   Ubuntu series to upload (default: "noble")
#   PPA_KEY      GPG fingerprint registered on Launchpad
#                (default: the mbrassey Launchpad key)
#   SKIP_PPA=1   skip the Launchpad upload
#   SKIP_CHECKS=1 skip fmt/clippy/test in preflight
set -euo pipefail

REPO="MBrassey/agtop"
WINGET_FORK="MBrassey/winget-pkgs"
NPM_PKG="@mbrassey/agtop"
PPA_SERIES="${PPA_SERIES:-noble}"
PPA_KEY="${PPA_KEY:-840A80484C0F1C8EC62588573A752D77A28CD412}"
REQUIRED_SECRETS=(CRATES_IO_TOKEN NPM_TOKEN AUR_SSH_PRIVATE_KEY HOMEBREW_TAP_TOKEN
                  APT_REPO_TOKEN APT_REPO_GPG_PRIVATE_KEY WINGET_PAT)

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

c_bold=$'\e[1m'; c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_off=$'\e[0m'
[ -t 1 ] || { c_bold=; c_red=; c_grn=; c_yel=; c_off=; }
step() { printf '\n%s==> %s%s\n' "$c_bold" "$*" "$c_off"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    %s! %s%s\n' "$c_yel" "$*" "$c_off"; }
die()  { printf '%sERROR: %s%s\n' "$c_red" "$*" "$c_off" >&2; exit 1; }

usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

mode=release
case "${1:-}" in
  --resume) mode=resume; shift ;;
  --verify) mode=verify; shift ;;
  -h|--help|"") usage ;;
esac
VERSION="${1:-}"; VERSION="${VERSION#v}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be X.Y.Z (got '${1:-}')"
TAG="v$VERSION"

for bin in gh git curl python3 cargo; do
  command -v "$bin" >/dev/null || die "$bin not on PATH"
done

# ---------------------------------------------------------------- helpers

json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }

release_run_id() {
  gh run list -R "$REPO" -w release.yml -L 20 --json databaseId,headBranch \
    --jq "[.[]|select(.headBranch==\"$TAG\")][0].databaseId // empty"
}

job_field() {  # job_field RUN_ID NAME_PREFIX FIELD
  gh run view "$1" -R "$REPO" --json jobs \
    --jq "[.jobs[]|select(.name|startswith(\"$2\"))][0].$3 // empty"
}

wait_run() {
  local id="$1"
  info "watching https://github.com/$REPO/actions/runs/$id"
  gh run watch "$id" -R "$REPO" --interval 20 >/dev/null 2>&1 || true
}

# A self-contained clone of the tag (not a `git worktree`: the PPA
# build mounts the tree into a container, where a worktree's .git
# link back to this repo does not resolve).
worktree=""
cleanup() { [ -n "$worktree" ] && rm -rf "$worktree"; return 0; }
trap cleanup EXIT
tag_worktree() {
  if [ -z "$worktree" ]; then
    # Fetch only this tag: older local tags may differ from origin
    # (history rewrite), which makes a blanket --tags fetch fail.
    git fetch -q origin "+refs/tags/$TAG:refs/tags/$TAG"
    worktree="$(mktemp -d -t agtop-release.XXXXXX)"
    git clone -q --depth 1 --branch "$TAG" "file://$root" "$worktree" 2>/dev/null
  fi
}

# ------------------------------------------------------------- channel checks
# Each prints the published version (or nothing).

v_github()  { gh release view "$TAG" -R "$REPO" --json assets --jq '[.assets[].name]|length' 2>/dev/null \
                | awk '$1>=6{print "'"$VERSION"'"}'; }
v_crates()  { curl -fsS -A 'agtop-release-script' "https://crates.io/api/v1/crates/agtop/$VERSION" 2>/dev/null \
                | json 'd["version"]["num"]'; }
v_npm()     { curl -fsS "https://registry.npmjs.org/${NPM_PKG/\//%2f}" 2>/dev/null \
                | json "'$VERSION' if '$VERSION' in d['versions'] else ''"; }
v_aur()     { curl -fsS 'https://aur.archlinux.org/rpc/v5/info?arg[]=agtop' 2>/dev/null \
                | json 'd["results"][0]["Version"].split("-")[0]'; }
v_brew()    { gh api repos/MBrassey/homebrew-tap/contents/Formula/agtop.rb --jq .content 2>/dev/null \
                | base64 -d | grep -o "refs/tags/v[0-9.]*\.tar\.gz" | sed 's|refs/tags/v||;s|\.tar\.gz||'; }
v_apt()     { curl -fsS https://mbrassey.github.io/apt/Packages 2>/dev/null \
                | awk -v v="$VERSION" '$1=="Version:" && $2==v {print v; exit}'; }
# PPA counts only once Launchpad has *built and published a binary*:
# an accepted source upload can still fail to build (it did, silently,
# from 2.4.8 to 2.5.1-1).
v_ppa()     { curl -fsS "https://api.launchpad.net/1.0/~mbrassey/+archive/ubuntu/agtop?ws.op=getPublishedBinaries&binary_name=agtop&exact_match=true" 2>/dev/null \
                | json "' '.join(sorted({e['binary_package_version'] for e in d['entries'] if e['binary_package_version'].startswith('$VERSION-') and e['status'] in ('Published','Pending')}))"; }
v_winget()  {
  local pr
  pr="$(gh pr list -R microsoft/winget-pkgs --author MBrassey --state all --search "MBrassey.agtop $VERSION in:title" \
          --json number,state --jq '.[0]|"#\(.number) \(.state)"' 2>/dev/null)"
  [ -n "$pr" ] && [ "$pr" != "#null null" ] && printf '%s' "$pr"
}

verify_all() {
  step "Verify $TAG on every channel"
  local ok=0 total=0 name fn got
  for pair in "GitHub Release:v_github" "crates.io:v_crates" "npm:v_npm" "AUR:v_aur" \
              "Homebrew:v_brew" "apt repo:v_apt" "Launchpad PPA:v_ppa" "winget PR:v_winget"; do
    name="${pair%%:*}"; fn="${pair#*:}"; total=$((total+1))
    got="$($fn || true)"
    if [ -z "$got" ]; then
      printf '    %s✗%s %-15s missing\n' "$c_red" "$c_off" "$name"
    elif [ "$fn" = v_winget ] || [ "$fn" = v_ppa ] || [ "$got" = "$VERSION" ]; then
      printf '    %s✓%s %-15s %s\n' "$c_grn" "$c_off" "$name" "$got"; ok=$((ok+1))
    else
      printf '    %s✗%s %-15s has %s\n' "$c_red" "$c_off" "$name" "$got"
    fi
  done
  info "$ok/$total channels carry $TAG (winget/PPA count once submitted; they publish after external review/build)"
  [ "$ok" -eq "$total" ]
}

# ----------------------------------------------------------------- phases

preflight() {
  step "Preflight"
  git fetch -q origin
  [ "$(git rev-parse --abbrev-ref HEAD)" = main ] || die "not on main"
  [ -z "$(git status --porcelain)" ] || die "working tree not clean"
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
    || die "local main differs from origin/main (pull or push first; origin history has been rewritten before)"
  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "$TAG already exists — use --resume $VERSION"
  info "git: main == origin/main, clean"

  local have missing=()
  have="$(gh secret list -R "$REPO" --json name --jq '.[].name')"
  for s in "${REQUIRED_SECRETS[@]}"; do grep -qx "$s" <<<"$have" || missing+=("$s"); done
  [ ${#missing[@]} -eq 0 ] || die "repo secrets missing: ${missing[*]}"
  info "secrets: all ${#REQUIRED_SECRETS[@]} present"

  if [ "${SKIP_CHECKS:-0}" != 1 ]; then
    info "cargo fmt / clippy / test"
    cargo fmt --check >/dev/null 2>&1 || warn "cargo fmt --check reports diffs (CI does not gate on it)"
    cargo clippy -q --release --all-targets -- -D warnings
    cargo test -q >/dev/null
    info "checks: green"
  fi

  gh repo sync "$WINGET_FORK" >/dev/null 2>&1 && info "winget fork synced" \
    || warn "could not sync $WINGET_FORK (winget job may fail; it is retried later)"
}

bump_and_push() {
  step "Bump to $VERSION and push"
  sed -i -E "0,/^version = \"[^\"]+\"/s//version = \"$VERSION\"/" Cargo.toml
  cargo update -q -p agtop --offline 2>/dev/null || cargo update -q -p agtop
  sed -i -E "s/^pkgver=.*/pkgver=$VERSION/" packages/pacman/PKGBUILD
  git add Cargo.toml Cargo.lock packages/pacman/PKGBUILD
  git commit -q -m "release $VERSION"
  git push -q origin main
  info "pushed $(git rev-parse --short HEAD); auto-tag will create $TAG"
}

find_run() {
  local id=""
  for _ in $(seq 1 60); do
    id="$(release_run_id)"; [ -n "$id" ] && break
    sleep 10
  done
  [ -n "$id" ] || die "no Release run for $TAG after 10 min — check auto-tag.yml runs"
  printf '%s' "$id"
}

repair_ci() {
  local run="$1" name conclusion jid
  step "Repair failed channel jobs"
  local any=0
  for name in "Publish to winget" "Publish .deb to apt repo" "Publish to Homebrew tap" \
              "Publish to AUR" "Publish to crates.io" "Publish to npm"; do
    conclusion="$(job_field "$run" "$name" conclusion)"
    [ "$conclusion" = failure ] || continue
    any=1
    case "$name" in
      "Publish to winget")
        info "winget failed — syncing fork and re-running"
        gh repo sync "$WINGET_FORK" >/dev/null 2>&1 || true
        jid="$(job_field "$run" "$name" databaseId)"; gh run rerun "$run" -R "$REPO" --job "$jid"
        wait_run "$run" ;;
      "Publish .deb to apt repo")
        info "apt failed — dispatching publish-apt.yml for $TAG"
        gh workflow run publish-apt.yml -R "$REPO" -f tag="$TAG"
        sleep 10
        wait_run "$(gh run list -R "$REPO" -w publish-apt.yml -L 1 --json databaseId --jq '.[0].databaseId')" ;;
      "Publish to crates.io"|"Publish to npm")
        info "$name failed — handled by the local fallback below" ;;
      *)
        info "$name failed — re-running"
        jid="$(job_field "$run" "$name" databaseId)"; gh run rerun "$run" -R "$REPO" --job "$jid"
        wait_run "$run" ;;
    esac
  done
  [ "$any" = 1 ] || info "no failed channel jobs"
}

local_crates() {
  [ -n "$(v_crates)" ] && { info "crates.io already has $VERSION"; return; }
  step "crates.io: publishing locally from $TAG"
  warn "CI publish failed — CRATES_IO_TOKEN is likely expired; rotate it with: gh secret set CRATES_IO_TOKEN -R $REPO"
  tag_worktree
  ( cd "$worktree" && cargo publish --locked )
}

local_npm() {
  [ -n "$(v_npm)" ] && { info "npm already has $VERSION"; return; }
  command -v npm >/dev/null || { warn "npm not installed — skipping npm"; return; }
  step "npm: publishing locally from $TAG (approve 2FA in the browser)"
  warn "CI cannot publish while NPM_TOKEN lacks 2FA bypass"
  tag_worktree; local wt="$worktree"
  bash "$wt/packages/npm/build.sh" >/dev/null
  # Without a terminal npm skips its browser login and exits EOTP, so
  # give it a pseudo-terminal via script(1): it then prints the auth URL
  # and waits for approval.  A failure must not abort the PPA and
  # verify steps that follow.
  local pub="npm publish --access public"
  [ "$(uname)" = Linux ] && command -v script >/dev/null && pub="script -qfec '$pub' /dev/null"
  if ! ( cd "$wt/packages/npm/build" && eval "$pub" ); then
    warn "npm publish failed; publish by hand with a one-time code:"
    warn "  bash packages/npm/build.sh && cd packages/npm/build && npm publish --access public --otp=<code>"
  fi
}

local_ppa() {
  [ "${SKIP_PPA:-0}" = 1 ] && { info "SKIP_PPA=1 — skipping Launchpad"; return; }
  command -v docker >/dev/null || command -v podman >/dev/null \
    || { warn "no docker/podman — skipping PPA"; return; }
  step "Launchpad PPA: ${PPA_SERIES}"
  info "unlocking signing key ${PPA_KEY: -16} (a passphrase popup may appear)"
  echo agtop-ppa-warmup | gpg --yes --local-user "$PPA_KEY" --output /dev/null --sign - \
    || die "gpg signing with $PPA_KEY failed"
  # Launchpad uploads go over SFTP with ~/.ssh/id_ed25519.  Make sure
  # an ssh-agent holds it (passphrase via the same kind of popup).
  if ! ssh-add -l >/dev/null 2>&1; then
    [ -S "${SSH_AUTH_SOCK:-}" ] || eval "$(ssh-agent -s)" >/dev/null
    info "loading SSH key for Launchpad (a passphrase popup may appear)"
    SSH_ASKPASS="$root/packages/ppa/askpass-pinentry.sh" SSH_ASKPASS_REQUIRE=force \
      ssh-add "${PPA_SSH_KEY:-$HOME/.ssh/id_ed25519}" </dev/null \
      || die "could not load the SSH key into ssh-agent"
  fi
  tag_worktree; local wt="$worktree" series
  # PPA script from main (fixes since the tag); its `git archive HEAD`
  # still packages the tagged sources.
  cp "$root/packages/ppa/build.sh" "$wt/packages/ppa/build.sh"
  for series in $PPA_SERIES; do
    if v_ppa | tr ' ' '\n' | grep -q "~${series}"; then
      info "$series already has $VERSION"; continue
    fi
    info "building + uploading for $series"
    ( cd "$wt" && PPA_KEY="$PPA_KEY" bash packages/ppa/build.sh "$series" </dev/null )
  done
  info "Launchpad builds asynchronously; it emails the result per series"
}

# ------------------------------------------------------------------- main

case "$mode" in
  verify)
    verify_all ;;
  release|resume)
    if [ "$mode" = release ]; then
      preflight
      bump_and_push
    fi
    step "Wait for the Release workflow"
    run="$(find_run)"
    wait_run "$run"
    repair_ci "$run"
    local_crates
    local_npm
    local_ppa
    verify_all || { warn "some channels are not there yet — re-check with: $0 --verify $VERSION"; exit 1; }
    ;;
esac
