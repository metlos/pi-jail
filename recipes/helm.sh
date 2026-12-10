#!/bin/sh
# pi-jail recipe: adopt the host's helm into this project's jail.
#
# Helm is a single executable: the recipe mounts the realpath-resolved host
# binary read-only at /opt/helm/helm and prepends that directory to the jail
# PATH (the image's default PATH does not cover /usr/local/bin). Upstream
# release builds are static (CGO_ENABLED=0), so they cross the jail
# boundary; a distro-packaged binary is dynamic and refused. Prompts before
# writing config; verifies in a workspace's jail when run via
# `pj inject helm --verify <ws/name>` (PI_JAIL_VERIFY_WS).
set -u

die() {
  echo "helm recipe: $*" >&2
  exit 1
}

note() {
  echo "helm recipe: $*"
}

command -v helm >/dev/null 2>&1 ||
  die "no helm on the host PATH - install it first (https://helm.sh/docs/intro/install/)"

found=$(command -v helm)

# Adopt the realpath-resolved binary: version managers put mutable symlinks
# on the PATH, and mounting the symlink would pin nothing.
real=$(command -v realpath >/dev/null 2>&1 && realpath "$found" || echo "$found")
[ -n "$real" ] || die "cannot resolve $found to a real path"

[ -f "$real" ] || die "resolved path is not a regular file: $real"
[ -x "$real" ] || die "resolved path is not executable: $real"

version=$("$real" version --short 2>/dev/null) || die "helm version failed: $real"
[ -n "$version" ] || die "helm reported no version: $real"

# The jail image is Fedora and may lack the libc a dynamically linked host
# binary needs; only a static binary is portable across the boundary.
file=$(command -v file >/dev/null 2>&1 && file -b "$real" || true)
case $file in
*statically*) ;;
*)
  die "helm is not a static binary: $real
install the static release build (https://helm.sh/docs/intro/install/)"
  ;;
esac

# Idempotent rerun: the binary is already adopted.
if grep -q "^$real:/opt/helm/helm:ro,z$" pi-jail.conf 2>/dev/null; then
  note "helm $version at $real is already adopted; nothing to do"
else
  echo
  echo "Adopt helm $version at $real (mounted read-only at /opt/helm/helm, PATH prepended)?"
  printf 'Write the project config? [y/N] '
  read -r answer || answer=
  case $answer in
  y | Y | yes) ;;
  *) note "declined; no config written" && exit 0 ;;
  esac
  if ! pj config add -v "$real:/opt/helm/helm:ro,z" -p /opt/helm; then
    die "pj config add failed; no config written"
  fi
  note "adopted helm $version: $real -> /opt/helm/helm (read-only)"
fi

# Verification (skip unless asked): resolve the binary in the jail, confirm
# the version, and lint plus template a scratch chart to exercise the full
# pipeline (config, template engine with sprig functions).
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
  check "helm resolves to the mounted binary" \
    sh -c 'x=$(command -v helm) && [ "$x" = /opt/helm/helm ]'
  check "helm version reports the adopted binary" \
    sh -c '[ "$(helm version --short)" = "'"$version"'" ]'
  check "lint a scratch chart" \
    sh -c 'd=$(mktemp -d) && printf "apiVersion: v2\nname: scratch\nversion: 0.1.0\n" \
>"$d/Chart.yaml" && printf "msg: {{ .Values.m }}\n" >"$d/templates/cm.yaml" &&
      helm lint "$d"'
  check "template a scratch chart" \
    sh -c 'd=$(mktemp -d) && printf "apiVersion: v2\nname: scratch\nversion: 0.1.0\n" \
>"$d/Chart.yaml" && printf "msg: {{ upper .Values.m }}\n" >"$d/templates/cm.yaml" &&
      helm template "$d" | grep -qx "  msg: HELM"'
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
