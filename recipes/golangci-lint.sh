#!/bin/sh
# pi-jail recipe: adopt the host's golangci-lint into this project's jail.
#
# Mounts the realpath-resolved host binary read-only at
# /opt/golangci-lint/golangci-lint and prepends that directory to the jail
# PATH (the image's default PATH does not cover /usr/local/bin). Requires
# the go recipe first: golangci-lint drives the adopted /opt/go toolchain
# for package loading. Prompts before writing config; verifies in a
# workspace's jail when run via `pj inject golangci-lint --verify <ws/name>`
# (PI_JAIL_VERIFY_WS).
set -u

die() {
  echo "golangci-lint recipe: $*" >&2
  exit 1
}

note() {
  echo "golangci-lint recipe: $*"
}

command -v golangci-lint >/dev/null 2>&1 ||
  die "no golangci-lint on the host PATH - install it first (https://golangci-lint.run/welcome/install/)"

found=$(command -v golangci-lint)

# The jail drives golangci-lint with the adopted /opt/go toolchain; without
# the go recipe the binary cannot load packages. Check before any mutation.
if ! grep -q ':/opt/go:ro' pi-jail.conf 2>/dev/null; then
  die "the go toolchain is not adopted in pi-jail.conf - run 'pj inject go' first"
fi

# Adopt the realpath-resolved binary: version managers put mutable symlinks
# on the PATH, and mounting the symlink would pin nothing.
real=$(command -v realpath >/dev/null 2>&1 && realpath "$found" || echo "$found")
[ -n "$real" ] || die "cannot resolve $found to a real path"

# A mutable version-manager alias is not an immutable version path: host
# upgrades swap the binary under running jails. Same refusal as the go
# recipe.
case $real in
*/current | */current/* | */latest | */latest/* | */stable | */stable/*)
  die "golangci-lint resolves to a mutable version-manager alias: $real
mount an immutable version path instead (see your version manager's store path)"
  ;;
esac

[ -f "$real" ] || die "resolved path is not a regular file: $real"
[ -x "$real" ] || die "resolved path is not executable: $real"

version=$("$real" version --short 2>/dev/null) || die "golangci-lint version failed: $real"
[ -n "$version" ] || die "golangci-lint reported no version: $real"

# The jail image is Fedora and may lack the libc a dynamically linked host
# binary needs; only a static binary is portable across the boundary.
file=$(command -v file >/dev/null 2>&1 && file -b "$real" || true)
case $file in
*statically*) ;;
*)
  die "golangci-lint is not a static binary: $real
install the static release build (https://golangci-lint.run/welcome/install/)"
  ;;
esac

# Idempotent rerun: the binary is already adopted.
if grep -q "^$real:/opt/golangci-lint/golangci-lint:ro,z$" pi-jail.conf 2>/dev/null; then
  note "golangci-lint $version at $real is already adopted; nothing to do"
else
  echo
  echo "Adopt golangci-lint $version at $real (mounted read-only at /opt/golangci-lint/golangci-lint, PATH prepended)?"
  printf 'Write the project config? [y/N] '
  read -r answer || answer=
  case $answer in
  y | Y | yes) ;;
  *) note "declined; no config written" && exit 0 ;;
  esac
  if ! pj config add -v "$real:/opt/golangci-lint/golangci-lint:ro,z" -p /opt/golangci-lint; then
    die "pj config add failed; no config written"
  fi
  note "adopted golangci-lint $version: $real -> /opt/golangci-lint/golangci-lint (read-only)"
fi

# Verification (skip unless asked): resolve the binary in the jail, confirm
# the version, and lint a scratch module to exercise the full pipeline
# (config, package loading via the adopted /opt/go, analysis).
if [ -n "${PI_JAIL_VERIFY_WS:-}" ]; then
  ws=$PI_JAIL_VERIFY_WS
  note "verifying in jail workspace $ws"
  ok=1
  check() { # check DESC CMD...
    desc=$1
    shift
    if out=$(pj exec "$ws" "$@" 2>&1); then
      echo "  ok: $desc ($out)"
    else
      echo "  FAIL: $desc ($out)" >&2
      ok=0
    fi
  }
  check "golangci-lint resolves to the mounted binary" \
    sh -c 'x=$(command -v golangci-lint) && [ "$x" = /opt/golangci-lint/golangci-lint ]'
  check "golangci-lint version reports the adopted binary" \
    sh -c '[ "$(golangci-lint version --short)" = "'"$version"'" ]'
  check "lint a scratch module through the adopted go toolchain" \
    sh -c 'd=$(mktemp -d) && cd "$d" &&
      printf "module scratch\n\ngo 1.24\n" >go.mod &&
      printf "package main\n\nfunc main() {}\n" >main.go &&
      golangci-lint run'
  if [ "$ok" -eq 1 ]; then
    note "verification passed in $ws"
  else
    note "verification failed in $ws; the config was written, fix and re-verify:
  - check the mount in pj config output
  - inspect the jail by hand: pj debug $ws
  - SELinux denials on the mount: see the pi-jail README's volume section"
    exit 1
  fi
fi
