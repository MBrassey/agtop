#!/usr/bin/env bash
# Build a source-only Debian package and upload it to Launchpad PPA.
#
# Usage:
#   ./packages/ppa/build.sh [SERIES]
#
# SERIES defaults to `noble` (Ubuntu 24.04 LTS).  Pass any active
# Ubuntu series to publish to that pocket: `noble`, `jammy`,
# `oracular`, etc.  Run multiple times for a multi-series PPA.
#
# Requirements (one-time, on your packaging host):
#   sudo apt install devscripts dput-ng debhelper dh-cargo \
#        cargo rustc lintian build-essential
#   gpg --list-secret-keys           # confirm a signing key exists
#   echo "DEBEMAIL=matt@brassey.io"  >> ~/.bashrc
#   echo "DEBFULLNAME=\"Matt Brassey\"" >> ~/.bashrc
#
# Launchpad PPA (one-time):
#   1. Create the PPA at https://launchpad.net/~mbrassey/+activate-ppa
#      Name: agtop  Display: agtop
#   2. Upload your GPG public key to Launchpad:
#      gpg --send-keys <KEYID>           # to keyserver
#      Then paste the keyid at https://launchpad.net/~mbrassey/+editpgpkeys
#   3. Confirm the email Launchpad sends — that activates the key
#      for source uploads.
#
# Each release thereafter: bump debian/changelog (or run this with
# a fresh `dch -i`), commit, then `./packages/ppa/build.sh noble`.
# `dput` will refuse to re-upload an already-published version, so
# re-runs are safe.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
cd "$root"

series="${1:-noble}"
ppa="${PPA_TARGET:-ppa:mbrassey/agtop}"

# Auto-fall-back to a podman/docker container on hosts that don't
# ship the Debian packaging toolchain natively (e.g. Arch / CachyOS
# / Fedora).  PPA_NO_CONTAINER=1 forces native execution; PPA_FORCE_CONTAINER=1
# forces container even if `dch` is on PATH.
if [ "${PPA_FORCE_CONTAINER:-0}" = "1" ] || \
   { [ "${PPA_NO_CONTAINER:-0}" != "1" ] && ! command -v dch >/dev/null 2>&1; }; then
  if [ "${IN_PPA_CONTAINER:-0}" = "1" ]; then
    echo "==> Already inside the container but dch still missing — bug in this script."
    exit 1
  fi
  engine=""
  for cand in podman docker; do
    if command -v "$cand" >/dev/null 2>&1; then engine="$cand"; break; fi
  done
  if [ -z "$engine" ]; then
    cat >&2 <<EOF
==> Debian packaging tools (dch, debuild, dpkg-buildpackage) not on PATH and no container engine found.

Install on Arch / CachyOS:
  yay -S devscripts dput-ng           # AUR

Install on Debian / Ubuntu / Mint / Pop!_OS:
  sudo apt install devscripts dput-ng debhelper cargo rustc lintian build-essential

Or set PPA_FORCE_CONTAINER=1 after installing podman or docker — the
script will run the build inside an ubuntu:${series} image with
all tooling preinstalled.
EOF
    exit 1
  fi
  echo "==> Running build inside ${engine} ubuntu:${series} container"
  # Strategy: export the host's secret key for ${DEBEMAIL} into a
  # tempfile, mount it read-only into the container, and `gpg
  # --import` it inside.  Pre-2.4.10 we tried `cp -a ~/.gnupg`, but
  # gpg's split keybox + agent + dirmngr layout differs subtly
  # between Arch (gnupg 2.4.x) and Ubuntu (gnupg 2.4.x but
  # different distro defaults), and trustdb files copied across
  # are read but not always indexed → 'No secret key' even when
  # the .key file is present.  Export+import sidesteps every
  # variant.
  email="${DEBEMAIL:-matt@brassey.io}"
  if ! gpg --list-secret-keys "$email" >/dev/null 2>&1; then
    echo
    echo "==> No secret key for '$email' in your host GPG."
    echo "    Available secret keys:"
    gpg --list-secret-keys --keyid-format LONG | sed 's/^/      /'
    echo
    echo "    Either set DEBEMAIL to a UID gpg knows, or generate /"
    echo "    import the missing key first."
    exit 1
  fi
  # PPA_KEY selects the signing key by fingerprint/keyid when more
  # than one secret key shares DEBEMAIL; only that key is exported
  # and used to sign.  Defaults to DEBEMAIL.
  signkey="${PPA_KEY:-$email}"
  secret_export="$(mktemp -t agtop-ppa-key.XXXXXX.gpg)"
  pubkey_export="$(mktemp -t agtop-ppa-pub.XXXXXX.gpg)"
  trap 'rm -f "$secret_export" "$pubkey_export"' EXIT
  # The container builds the source package unsigned (debuild -us
  # -uc) and signing happens on the host afterwards, so only the
  # public key goes into the container.  The secret key never leaves
  # the host keyring (exporting it also forces an extra passphrase
  # prompt, which times out in unattended runs).  The empty
  # /secret-key.gpg mount keeps the container's optional import step
  # a no-op.
  echo "==> Exporting public key for '$signkey' from host gpg"
  gpg --yes --export "$signkey" > "$pubkey_export"
  if ! [ -s "$pubkey_export" ]; then
    echo "==> gpg --export produced an empty file for '$signkey' — no such key?"
    exit 1
  fi

  # Resolve the Launchpad username from PPA_TARGET so the SFTP
  # login below matches your account.  Format: ppa:<user>/<archive>.
  ppa_target_default="${PPA_TARGET:-ppa:mbrassey/agtop}"
  lp_user="$(echo "$ppa_target_default" | sed 's/^ppa://;s|/.*||')"
  ssh_key_default="$HOME/.ssh/id_ed25519"
  [ -f "$ssh_key_default" ] || ssh_key_default="$HOME/.ssh/id_rsa"
  ssh_key="${PPA_SSH_KEY:-$ssh_key_default}"
  if [ ! -f "$ssh_key" ]; then
    cat >&2 <<EOF
==> No SSH private key found at $ssh_key.

Launchpad's PPA upload endpoint requires SFTP (anonymous FTP is
unreliable / blocked on many networks).  Generate a key:

  ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519

then upload the public half at
  https://launchpad.net/people/+me/+editsshkeys

and re-run.  Or override the path with PPA_SSH_KEY=/path/to/key.
EOF
    exit 1
  fi

  uid=$(id -u); gid=$(id -g)
  # Default to --net=host so the container shares the host's
  # network namespace — including IPv6 routing.  Docker's default
  # bridge has no IPv6, but Launchpad's PPA SSH endpoint is
  # responsive on IPv6 even when the IPv4 endpoint is shadowbanned
  # (different anti-abuse rate-limit per family).  PPA_NETWORK=bridge
  # to opt out (rare; only useful when host network has issues).
  net_flag=(--net=host)
  if [ "${PPA_NETWORK:-host}" = "bridge" ]; then
    net_flag=()
  fi
  # -t only when stdin is a TTY (interactive run).  CI / automation
  # invokes this with stdin redirected from /dev/null; -t in that
  # mode aborts with 'cannot attach stdin to a TTY-enabled container'.
  tty_flag=()
  [ -t 0 ] && tty_flag=(-it)
  # Run (don't exec) so we can sign + upload from the host after
  # the container exits.  Container output is unsigned because
  # forwarding gpg-agent into the docker namespace is fragile;
  # the host-side debsign below uses the host agent's cached
  # passphrase (no prompt, no env var).
  "$engine" run --rm "${tty_flag[@]}" \
    "${net_flag[@]}" \
    -v "$root":/work \
    -v "$secret_export":/secret-key.gpg:ro \
    -v "$pubkey_export":/public-key.gpg:ro \
    -v "$ssh_key":/lp-ssh-key:ro \
    -e DEBEMAIL="$email" \
    -e DEBFULLNAME="${DEBFULLNAME:-Matt Brassey}" \
    -e PPA_TARGET="$ppa_target_default" \
    -e PPA_REVISION="${PPA_REVISION:-1}" \
    -e LP_USER="$lp_user" \
    -e PPA_NO_UPLOAD=1 \
    -e GPG_PASSPHRASE="${GPG_PASSPHRASE:-}" \
    -e SSH_PASSPHRASE="${SSH_PASSPHRASE:-}" \
    -e IN_PPA_CONTAINER=1 \
    -e HOST_UID="$(id -u)" \
    -e HOST_GID="$(id -g)" \
    -w /work \
    "ubuntu:${series}" \
    bash -c "
      set -e
      apt-get update -qq >/dev/null
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        devscripts dput-ng debhelper lintian build-essential \
        gnupg ca-certificates git python3 curl >/dev/null
      # Ubuntu noble ships cargo 1.75; agtop's Cargo.lock is v4.
      # rustup gives us a current toolchain.
      curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --default-toolchain stable --profile minimal --no-modify-path >/dev/null
      export PATH=\"/root/.cargo/bin:\$PATH\"
      git config --global --add safe.directory /work
      # Fresh GPG homedir owned by root with loopback pinentry so
      # debsign can sign non-interactively (or interactively if
      # the key has a passphrase).
      mkdir -p /root/.gnupg
      chmod 700 /root/.gnupg
      cat > /root/.gnupg/gpg.conf <<'GPG'
pinentry-mode loopback
GPG
      cat > /root/.gnupg/gpg-agent.conf <<'AGENT'
allow-loopback-pinentry
allow-preset-passphrase
default-cache-ttl 7200
max-cache-ttl 7200
AGENT
      # Public-key import is unconditionally batch-clean.
      echo \"==> Importing public key\"
      gpg --batch --import /public-key.gpg
      # If GPG_PASSPHRASE was forwarded from the host, use it for
      # both import + every later signing op.  Otherwise fall back
      # to interactive loopback prompts.
      if [ -n \"\${GPG_PASSPHRASE:-}\" ]; then
        echo \"==> Importing signing key (passphrase from \$GPG_PASSPHRASE env)\"
        echo \"\$GPG_PASSPHRASE\" | gpg --batch --pinentry-mode loopback \
          --passphrase-fd 0 --import /secret-key.gpg || true
        # Cache the passphrase in gpg-agent for the rest of the
        # container lifetime so debsign never prompts.
        keygrip=\$(gpg --batch --with-colons --with-keygrip --list-secret-keys \
                       \"\$DEBEMAIL\" | awk -F: '/^grp:/{print \$10; exit}')
        if [ -n \"\$keygrip\" ]; then
          /usr/lib/gnupg/gpg-preset-passphrase --preset --passphrase \
            \"\$GPG_PASSPHRASE\" \"\$keygrip\" 2>/dev/null || true
        fi
      else
        echo \"==> Importing signing key into container gpg (passphrase prompt incoming)\"
        gpg --pinentry-mode loopback --import /secret-key.gpg || true
        gpgconf --kill gpg-agent 2>/dev/null || true
      fi
      echo \"==> Trust-marking imported key\"
      keyfp=\$(gpg --list-secret-keys --with-colons \"\$DEBEMAIL\" | awk -F: '/^fpr:/{print \$10; exit}')
      echo \"    fingerprint: \$keyfp\"
      if [ -n \"\$keyfp\" ]; then
        echo \"\$keyfp:6:\" | gpg --import-ownertrust 2>&1 || true
      fi
      gpg --list-secret-keys

      if [ \"\${PPA_NO_UPLOAD:-0}\" = \"1\" ]; then
        echo \"==> PPA_NO_UPLOAD=1 — skipping SSH / SFTP setup entirely\"
      else
      echo \"==> Setting up SSH for SFTP upload\"
      # SSH key for SFTP upload to Launchpad.  Copy the read-only
      # mounted private key into a writable, root-owned location
      # because ssh refuses keys with permissive permissions or
      # foreign uids.
      mkdir -p /root/.ssh
      echo \"    copying ssh key\"
      cp /lp-ssh-key /root/.ssh/id_ed25519
      chown -R root:root /root/.ssh
      chmod 700 /root/.ssh
      chmod 600 /root/.ssh/id_ed25519
      # apt installs openssh-client implicitly via dput-ng, but
      # ssh-keyscan needs to reach :22 on ppa.launchpad.net.
      # Bound to 10s so a firewalled network surfaces immediately
      # instead of hanging the whole script.
      echo \"    ssh-keyscan ppa.launchpad.net (10s timeout, IPv4-only)\"
      # -4 forces IPv4: docker's default bridge network has no IPv6
      # routing, but DNS still returns AAAA records for ppa.launchpad.net.
      # OpenSSH then tries the IPv6 address, hits no-route, and either
      # times out or silently drops to nothing (depending on glibc /
      # gai.conf order).  Pin to A records.
      # ssh-keyscan against ppa.launchpad.net is best-effort.
      # Launchpad's Twisted SSH frontend often closes during
      # version exchange (it's anti-abuse-aware), and our ssh
      # config below uses StrictHostKeyChecking=no anyway, so an
      # empty known_hosts is fine.  We still TRY because a
      # populated known_hosts is better than relying on TOFU,
      # but we don't make it fatal.
      timeout 10 ssh-keyscan -4 -t rsa,ecdsa,ed25519 ppa.launchpad.net \
          > /root/.ssh/known_hosts 2>/tmp/keyscan-err || true
      if [ -s /root/.ssh/known_hosts ]; then
        echo \"    known_hosts populated (\$(wc -l < /root/.ssh/known_hosts) lines)\"
      else
        echo \"    ssh-keyscan empty / failed — falling back to StrictHostKeyChecking=no for the upload\"
        if [ -s /tmp/keyscan-err ]; then
          sed 's/^/      /' /tmp/keyscan-err
        fi
      fi
      # Override the default ppa: target to use SFTP — anonymous
      # FTP to ppa.launchpad.net is firewalled on many networks
      # and Launchpad has been pushing users to SFTP for years.
      # dput-ng's scp uploader on noble is broken
      # (find_username() signature mismatch — TypeError raised
      # before any network call).  Use sftp method instead;
      # paramiko handles the upload reliably once Launchpad's
      # SSH banner is responding.
      apt-get install -y -qq openssh-client python3-paramiko >/dev/null 2>&1 || true
      # No /etc/hosts override anymore — the inline Python uploader
      # below tries v4 first, then v6, and accepts whichever returns
      # an SSH banner.  Letting glibc's getaddrinfo return both
      # families and picking the live one inside the script handles
      # the case where one family is shadowbanned + the other has
      # routing issues (or vice versa) without needing build-time
      # assumptions about which family is "good" today.
      true  # placeholder — removed pin lives here historically
      cat > /root/.dput.cf <<DPUT
[ppa]
fqdn = ppa.launchpad.net
method = sftp
incoming = ~%(ppa)s/ubuntu/
login = \${LP_USER}
allow_unsigned_uploads = 0
DPUT
      cat > /root/.ssh/config <<SSHCFG
Host ppa.launchpad.net
    User \${LP_USER}
    IdentityFile /root/.ssh/id_ed25519
    StrictHostKeyChecking no
    UserKnownHostsFile /root/.ssh/known_hosts
    ServerAliveInterval 30
    ServerAliveCountMax 60
    ConnectTimeout 30
    AddressFamily inet
SSHCFG
      chmod 600 /root/.ssh/config
      fi
      echo \"==> Re-entering build.sh inside container\"
      ./packages/ppa/build.sh '${series}'
      # Container ran as root → chown dist-ppa/ back to the host
      # uid:gid so the user can rm/inspect without sudo.
      if [ -d /work/dist-ppa ] && [ -n \"\${HOST_UID:-}\" ]; then
        chown -R \"\${HOST_UID}:\${HOST_GID:-\${HOST_UID}}\" /work/dist-ppa || true
      fi
    "

  container_status=$?
  if [ $container_status -ne 0 ]; then
    echo "==> Container build failed (exit $container_status)" >&2
    exit $container_status
  fi

  # The container only builds (PPA_NO_UPLOAD=1 is forced above): its
  # artefacts are unsigned, so uploading from inside it would always
  # be rejected.  It leaves unsigned dist-ppa/*.dsc and
  # *_source.changes, which are signed and uploaded here.
  # Sign on the host so we use the host gpg-agent's cached passphrase
  # (no second prompt, no GPG_PASSPHRASE env var, no agent socket
  # forwarding through docker).
  dsc_file="$(ls "$root"/dist-ppa/*.dsc 2>/dev/null | head -1 || true)"
  [ -n "$dsc_file" ] || { echo "==> no .dsc in $root/dist-ppa — container build failed" >&2; exit 1; }

  # Build the binary package from the source package in a clean
  # ubuntu:${series} container, the way Launchpad's builders do
  # (offline cargo, series toolchain, debian/rules clean first).
  # A source package that cannot build there is never uploaded.
  # PPA_SKIP_TEST_BUILD=1 skips this.
  if [ "${PPA_SKIP_TEST_BUILD:-0}" != "1" ]; then
    echo "==> Test-building $(basename "$dsc_file") in a clean ubuntu:${series} container"
    "$engine" run --rm -v "$root/dist-ppa":/src:ro "ubuntu:${series}" bash -c '
      set -e
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq >/dev/null
      apt-get install -y -qq --no-install-recommends dpkg-dev fakeroot build-essential >/dev/null
      cd /tmp && dpkg-source --no-check -x "/src/'"$(basename "$dsc_file")"'" b >/dev/null
      cd b && apt-get build-dep -y -qq . >/dev/null
      # Launchpad builds with no network; so does this.
      unshare -n true 2>/dev/null && net="unshare -n" || net=""
      $net dpkg-buildpackage -us -uc -b -rfakeroot >/tmp/build.log 2>&1 \
        || { tail -40 /tmp/build.log; exit 1; }
      ls ../*.deb
    ' || { echo "==> test build FAILED — not signing or uploading" >&2; exit 1; }
  fi

  echo "==> Signing source package on host (uses host gpg-agent)"
  python3 "$here/host-sign.py" --dir "$root/dist-ppa" --key "$signkey"

  if [ "${PPA_NO_UPLOAD:-0}" != "1" ]; then
    changes_file="$(ls "$root"/dist-ppa/*_source.changes | head -1)"
    # Never upload anything that is not validly signed by the key.
    gpg --verify "$changes_file" 2>/dev/null \
      || { echo "==> $changes_file is not validly signed — not uploading" >&2; exit 1; }
    echo "==> Uploading signed source pkg to ${ppa_target_default}"
    python3 "$here/host-upload.py" --target "$ppa_target_default" --changes "$changes_file"
  else
    echo "==> PPA_NO_UPLOAD=1 — skipping upload.  Sign + upload manually with:"
    echo "      python3 packages/ppa/host-upload.py"
  fi
  exit 0
fi

# Resolve current version from Cargo.toml so the PPA build always
# tracks the upstream tag, regardless of debian/changelog drift.
version="$(awk -F'"' '/^version[[:space:]]*=/{print $2; exit}' Cargo.toml)"
revision="${PPA_REVISION:-1}"
ppa_version="${version}-${revision}~${series}1"

echo "==> Building source-only PPA upload"
echo "    upstream version : ${version}"
echo "    debian revision  : ${revision}"
echo "    target series    : ${series}"
echo "    full version     : ${ppa_version}"
echo "    PPA              : ${ppa}"

# Prepare a build dir that contains an unpacked upstream tarball
# named agtop-<version>/ alongside the debian/ tree, exactly as
# debuild expects.
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
src_dir="${build_dir}/agtop-${version}"

echo "==> Staging upstream + debian/ into ${src_dir}"
git archive --format=tar HEAD | (mkdir -p "$src_dir" && cd "$src_dir" && tar -xf -)
# Pristine upstream tarball — must NOT contain debian/.
( cd "$src_dir" && rm -rf debian )

# Vendor every Cargo dep into the upstream tree.  Launchpad PPA
# build farms are network-isolated; without vendored crates the
# build fails with `cargo: failed to fetch` on the first dep.
# The `.cargo/config.toml` redirects all crate fetches to the
# vendor/ tree.  Both files are part of the orig.tar.gz so the
# PPA builder sees a fully self-contained source.
echo "==> Vendoring crates ($(grep -c '^\[\[package\]\]' Cargo.lock 2>/dev/null || echo '?') deps) into source"
# NOTE: do NOT use --quiet — it suppresses the config-toml output
# cargo vendor writes to stdout, which is exactly what we capture
# into .cargo/config.toml.  Stderr stays unredirected so a failure
# (old cargo, lockfile-version mismatch, network issue) shows the
# user the actual error instead of a silent script exit.
( cd "$src_dir" && \
    mkdir -p .cargo && \
    cargo vendor --locked vendor/ > .cargo/config.toml ) || {
  echo
  echo "==> cargo vendor failed.  Common causes:"
  echo "    - apt cargo is older than Cargo.lock's lockfile version"
  echo "      (containerised path now installs rustup; native path"
  echo "       needs cargo >= 1.78 on the host)."
  echo "    - no network access (cargo vendor must reach crates.io)."
  exit 1
}

# Prune vendored crate cruft that lintian flags as DFSG /
# source-is-missing violations:
#   - vendor/*/docs        — pre-rendered rustdoc HTML / JS without source
#   - vendor/*/target      — leftover build artefacts (rare but possible)
#   - vendor/*/benches     — same docs cruft pattern in some crates
#   - vendor/*/lib/lib*.a  — winapi precompiled import libs (binary
#                            archives lintian can't reverse to source)
# After pruning, every crate's .cargo-checksum.json still lists the
# now-deleted files; cargo build would fail integrity check.  Walk
# every checksum file and drop entries whose target no longer exists.
echo "==> Pruning vendored crate cruft + patching checksums"
( cd "$src_dir" && \
    find vendor -type d \( -name docs -o -name target -o -name benches \) -prune -exec rm -rf {} + 2>/dev/null
  # winapi-*-pc-windows-gnu/lib/*.a files are precompiled binary
  # import libraries — lintian rejects them in source packages.
  find vendor -type f -path '*/lib/lib*.a' -delete 2>/dev/null
  python3 "$root/packages/ppa/vendor-prune.py"
)

( cd "$build_dir" && tar --owner=0 --group=0 --numeric-owner -czf "agtop_${version}.orig.tar.gz" "agtop-${version}" )
# Now overlay debian/ for the package build.
git archive --format=tar HEAD debian | (cd "$src_dir" && tar -xf -)

# Mint a per-series changelog stanza so sequential uploads to
# noble + jammy + oracular don't collide.  `dch -v` adds a new top
# entry; we then rewrite the distribution to ${series}.
( cd "$src_dir" && \
  DEBEMAIL="${DEBEMAIL:-matt@brassey.io}" \
  DEBFULLNAME="${DEBFULLNAME:-Matt Brassey}" \
  dch --newversion "${ppa_version}" \
      --distribution "${series}" \
      --force-bad-version \
      "Build for ${series}." || true )

# Source-only build, sign with GPG.  -sa forces inclusion of the
# .orig.tar.gz on every upload (Launchpad rejects subsequent
# uploads that omit it for a brand-new ${ppa_version}).
# Warm gpg-agent's passphrase cache via a dummy sign right before
# debuild, so debsign's gpg invocation finds the cached passphrase
# instead of prompting (which then fails with 'Bad passphrase'
# under loopback when gpg-agent doesn't have it cached).
if [ -n "${GPG_PASSPHRASE:-}" ]; then
  echo "==> Warming gpg-agent passphrase cache"
  printf '%s' 'agtop-ppa-warmup' | \
    gpg --batch --yes --pinentry-mode loopback \
        --passphrase-fd 3 --local-user "${DEBEMAIL:-matt@brassey.io}" \
        --output /dev/null --sign - 3<<< "$GPG_PASSPHRASE" \
    && echo "    cache primed" \
    || echo "    warmup failed (debsign will prompt; if it fails, GPG_PASSPHRASE is wrong)"
fi
# Build unsigned in the container.  Signing happens on the host
# (after the container exits) using debsign + the host gpg-agent's
# cached passphrase — which means the container never needs the
# secret-key passphrase at all and we don't have to forward the
# agent socket through the docker namespace boundary.
( cd "$src_dir" && debuild -S -sa -us -uc -d )

changes="${build_dir}/agtop_${ppa_version}_source.changes"
[ -f "$changes" ] || { echo "expected $changes — debuild output mismatch"; ls "$build_dir"; exit 1; }

echo "==> Uploading to ${ppa}"
if [ "${PPA_NO_UPLOAD:-0}" = "1" ]; then
  echo "==> PPA_NO_UPLOAD=1 — skipping upload.  Signed source pkg artefacts:"
  ls "$build_dir" | sed 's/^/      /'
  # Persist artefacts to the host-visible /work mount so they
  # survive the container's --rm cleanup.
  mkdir -p /work/dist-ppa
  cp -av "$build_dir"/* /work/dist-ppa/ | sed 's/^/      /'
  echo "    Saved to /work/dist-ppa (host: \$ROOT/dist-ppa)."
  echo "    Upload from any host with v6 connectivity:"
  echo "      dput ${ppa} dist-ppa/agtop_*_source.changes"
else
  echo "==> Uploading via direct paramiko sftp (forces IPv6 socket)"
  # dput-ng's 'sftp' method calls paramiko via paramiko.Transport()
  # with the *hostname* string; paramiko then runs getaddrinfo which
  # picks v4 first by default, hitting Launchpad's banned v4
  # endpoint.  Override by giving paramiko a pre-connected v6
  # socket so it skips name resolution entirely.
  python3 - "${changes}" "${ppa}" <<'PY'
import os, sys, socket, paramiko, re, hashlib, time

changes_path, ppa_target = sys.argv[1], sys.argv[2]
# ppa_target = ppa:user/archive
m = re.match(r'^ppa:([^/]+)/([^/]+)$', ppa_target)
if not m:
    print(f"bad PPA target: {ppa_target}"); sys.exit(2)
user, archive = m.group(1), m.group(2)

# Parse the .changes file for the list of files to upload.
base_dir = os.path.dirname(os.path.abspath(changes_path))
with open(changes_path) as f:
    body = f.read()
files = []
in_files = False
for line in body.splitlines():
    if line.startswith("Files:"):
        in_files = True; continue
    if in_files:
        if line and not line.startswith(" "):
            in_files = False; continue
        toks = line.split()
        if len(toks) >= 5: files.append(toks[-1])
files.append(os.path.basename(changes_path))
files = sorted(set(files))
print("files:", files)

# Pre-resolve and try every address family / record we get back,
# in order: v4 first (more often routed correctly), then v6.  The
# first family that completes the SSH banner-read wins.  Pre-2.4.x
# we forced v6-only because v4 was shadowbanned at the time; that
# blocked uploads when v6 routing later went away on user's ISP.
host = "ppa.launchpad.net"
print(f"resolving {host}…")
candidates = []
for fam in (socket.AF_INET, socket.AF_INET6):
    try:
        for entry in socket.getaddrinfo(host, 22, fam, socket.SOCK_STREAM):
            candidates.append((fam, entry[4]))
    except socket.gaierror:
        pass
print(f"  candidates: {[c[1] for c in candidates]}")

sock = None
last_err = None
for fam, addr in candidates:
    try:
        s = socket.socket(fam, socket.SOCK_STREAM)
        s.settimeout(20)
        print(f"  trying {addr}…")
        s.connect(addr)
        # Confirm the SSH banner actually arrives before committing.
        # Some endpoints accept TCP then go silent (rate-limited).
        s.settimeout(15)
        peek = s.recv(20, socket.MSG_PEEK)
        if not peek.startswith(b"SSH-"):
            print(f"    no banner (peek={peek!r}), trying next")
            s.close()
            last_err = RuntimeError(f"no SSH banner from {addr}")
            continue
        print(f"    banner OK, using {addr}")
        sock = s
        break
    except (OSError, socket.timeout) as e:
        print(f"    {type(e).__name__}: {e}")
        last_err = e
        continue

if sock is None:
    print("==> No reachable Launchpad SSH endpoint.")
    print(f"    Last error: {last_err}")
    print("    Likely a transient routing or rate-limit issue.")
    print("    Build artefacts already signed — copy from /work/dist-ppa/")
    print("    and dput from a host with reachable :22 to ppa.launchpad.net.")
    sys.exit(4)
sock.settimeout(60)
print("  TCP connected, starting SSH transport")

t = paramiko.Transport(sock)
t.banner_timeout = 60
t.start_client(timeout=60)
print(f"  remote SSH version: {t.remote_version}")

# Auth via the user's private key (id_ed25519 was copied to /root/.ssh).
key_path = os.path.expanduser("~/.ssh/id_ed25519")
ssh_pp = os.environ.get("SSH_PASSPHRASE", "") or None
try:
    key = paramiko.Ed25519Key.from_private_key_file(key_path, password=ssh_pp)
except paramiko.ssh_exception.PasswordRequiredException:
    print("==> SSH key is passphrase-protected.")
    print("    Pass it via the SSH_PASSPHRASE env var:")
    print("      SSH_PASSPHRASE='<pass>' GPG_PASSPHRASE='<pass>' ./packages/ppa/build.sh noble")
    print("    Or strip the passphrase from the key once for unattended uploads:")
    print("      ssh-keygen -p -f ~/.ssh/id_ed25519 -P 'old' -N ''")
    sys.exit(3)
t.auth_publickey(user, key)
print("  authenticated")

sftp = paramiko.SFTPClient.from_transport(t)
remote_dir = f"~{user}/{archive}/ubuntu"
# SFTP doesn't expand ~, but Launchpad's home is the chroot root.
# Use the absolute incoming path we know: /<user>/<archive>/ubuntu/
# Actually Launchpad's sftpd lands you in the right pwd already.
print("  remote pwd:", sftp.normalize("."))

uploaded = 0
for f in files:
    local = os.path.join(base_dir, f)
    if not os.path.exists(local):
        print(f"  ! missing {local}"); continue
    print(f"  → {f} ({os.path.getsize(local)} bytes)")
    sftp.put(local, f)
    uploaded += 1
print(f"==> Uploaded {uploaded} file(s) to {ppa_target}")
sftp.close(); t.close(); sock.close()
PY
fi

echo "==> Done.  Watch the build at:"
echo "    https://launchpad.net/~mbrassey/+archive/ubuntu/agtop/+packages"
