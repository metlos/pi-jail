#!/bin/sh
# pi-jail recipe: adopt the host's oc (OpenShift CLI) into this project's
# jail, plus a kubeconfig scoped to CRC (OpenShift Local) alone.
#
# The composed kubeconfig is prepared ONCE into a user-wide store
# (${XDG_DATA_HOME:-$HOME/.local/share}/pi-jail/tools/crc/config, shared by
# every adopting project) and mounted read-only at /home/.kube in each
# project's jail, so oc's default lookup ($HOME/.kube/config there) finds
# it with no KUBECONFIG env needed. Read-only means `oc login` / `oc
# config` inside the jail fail by design - the store on the host is the
# only writer, and refreshing credentials means re-running this recipe
# (host-side), not editing the jail's copy. The project itself gets
# nothing but pi-jail.conf entries; uninstalling means removing those
# lines, and the store stays put, ready for other projects or a future
# re-adopt.
#
# The store is composed ONLY from CRC's own machine kubeconfig -
# ~/.crc/machines/crc/kubeconfig, via `oc config view --raw --minify -o
# json`, minified to its crc-admin/kubeadmin context - never from
# ~/.kube/config, which may hold unrelated clusters and credentials this
# recipe has no business touching.
#
# The realpath-resolved host oc is mounted read-only at /opt/oc/oc with
# /opt/oc prepended to the jail PATH. CRC forwards its API
# (https://api.crc.testing:6443) on host loopback, which pj already maps
# into the jail at 169.254.1.3 and repoints host.containers.internal to -
# but podman also copies the host's own /etc/hosts entry for
# api.crc.testing into the jail, poisoning the name at the jail's own
# loopback instead. `pj config add -H` adds a project host mapping
# (api.crc.testing -> host.containers.internal) to unpoison it.
#
# Prompts once before preparing the store and once before writing the
# project config; verifies in a workspace's jail when run via `pj inject
# crc --verify <ws/name>` (PI_JAIL_VERIFY_WS).
set -u

die() {
  echo "crc recipe: $*" >&2
  exit 1
}

note() {
  echo "crc recipe: $*"
}

store="${XDG_DATA_HOME:-$HOME/.local/share}/pi-jail/tools/crc"

# Locate oc: CRC's own bundled copy first - the version CRC manages for
# the cluster it runs - then the host PATH as a fallback.
if [ -x "$HOME/.crc/bin/oc/oc" ]; then
  found="$HOME/.crc/bin/oc/oc"
elif command -v oc >/dev/null 2>&1; then
  found=$(command -v oc)
else
  die "no oc in CRC's bundle (\$HOME/.crc/bin/oc/oc) and none on the host PATH -
install CRC first (https://crc.dev/docs/installing/)"
fi

# Adopt the realpath-resolved binary: version managers put mutable symlinks
# on the PATH, and mounting the symlink would pin nothing.
real=$(command -v realpath >/dev/null 2>&1 && realpath "$found" || echo "$found")
[ -n "$real" ] || die "cannot resolve $found to a real path"

# A mutable version-manager alias is not an immutable version path: host
# upgrades swap the binary under running jails. Same refusal as the
# golangci-lint recipe.
case $real in
*/current | */current/* | */latest | */latest/* | */stable | */stable/*)
  die "oc resolves to a mutable version-manager alias: $real
mount an immutable version path instead (see your version manager's store path)"
  ;;
esac

[ -f "$real" ] || die "resolved path is not a regular file: $real"
[ -x "$real" ] || die "resolved path is not executable: $real"

# Pure client-side check: KUBECONFIG=/dev/null keeps it from touching any
# ambient kubeconfig, host default or otherwise.
KUBECONFIG=/dev/null "$real" version --client >/dev/null 2>&1 || die "oc version failed: $real"

# Portability needs only a native Linux ELF executable: oc's official
# builds are glibc-linked (CGO for GSSAPI/krb5), targeting the RHEL8
# compatibility envelope - which the jail's Fedora image satisfies
# (krb5-libs is in the base image; Fedora glibc >= RHEL8 glibc). Anything
# else here (scripts, foreign formats) is a build the jail cannot run.
file=$(command -v file >/dev/null 2>&1 && file -b "$real" || true)
case $file in
ELF*) ;;
*)
  die "oc is not a Linux ELF binary: $real
install the official oc (https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/)"
  ;;
esac

# Two independent facts drive what happens next: whether this project's
# pi-jail.conf already carries both mounts, and whether the user-wide store
# already has a kubeconfig. Keeping them independent is what lets a failed
# "pj config add" retry without recomposing, and what lets a second project
# adopt a store some other project already prepared.
conf_done=
if grep -qx "$real:/opt/oc/oc:ro,z" pi-jail.conf 2>/dev/null &&
  grep -qx "$store:/home/.kube:ro,z" pi-jail.conf 2>/dev/null; then
  conf_done=1
fi
store_ready=
[ -f "$store/config" ] && store_ready=1

if [ -n "$conf_done" ] && [ -n "$store_ready" ]; then
  note "oc at $real is already adopted; nothing to do"
else
  # PREPARE phase: only when the store has no kubeconfig yet. CRC may not
  # even be running when only the project side needs (re)doing, and
  # recomposing would wrongly demand that it is.
  if [ -z "$store_ready" ]; then
    command -v jq >/dev/null 2>&1 || die "jq is required to sanity-check the composed kubeconfig - install it first"

    crc_kubeconfig="$HOME/.crc/machines/crc/kubeconfig"
    [ -f "$crc_kubeconfig" ] ||
      die "no running CRC cluster: $crc_kubeconfig not found - start it first (crc start)"

    # --minify keeps only the current-context's cluster/user/context. CRC's
    # own kubeconfig defaults current-context to crc-admin, the kubeadmin
    # context whose client cert stays valid across crc start/stop (unlike
    # the developer context's short-lived token).
    raw=$(KUBECONFIG="$crc_kubeconfig" "$real" config view --raw --minify -o json 2>/dev/null) ||
      die "oc config view failed against $crc_kubeconfig"

    printf '%s' "$raw" | jq -e '
        (.clusters | length) == 1 and
        (.users | length) == 1 and
        (.contexts | length) == 1 and
        ((.clusters[0].cluster.server // "") | length > 0)
      ' >/dev/null 2>&1 ||
      die "composed kubeconfig failed its sanity check: expected exactly one cluster, one user and
  one context with a nonempty server URL - refusing to write it"

    echo
    echo "Prepare the CRC kubeconfig for the jail store ($store/config), composed from CRC's"
    echo "own kubeconfig alone (the crc-admin context, never ~/.kube/config)?"
    printf 'Write it? [y/N] '
    read -r answer || answer=
    case $answer in
    y | Y | yes) ;;
    *) note "declined; nothing prepared" && exit 0 ;;
    esac

    mkdir -p "$store" || die "cannot create the store directory: $store"
    if ! printf '%s' "$raw" >"$store/config"; then
      rm -f "$store/config"
      die "cannot write $store/config"
    fi
    if ! chmod 600 "$store/config"; then
      rm -f "$store/config"
      die "cannot chmod $store/config"
    fi
    note "prepared the store kubeconfig: $store/config"
  else
    note "reusing the prepared store kubeconfig at $store/config (rm it or the whole store to recompose)"
  fi

  # ADOPT phase: only when this project isn't configured yet.
  if [ -z "$conf_done" ]; then
    echo
    echo "Adopt oc at $real (mounted read-only at /opt/oc/oc, PATH prepended) and mount the"
    echo "store read-only at /home/.kube (api.crc.testing mapped to host.containers.internal)?"
    printf 'Write the project config? [y/N] '
    read -r answer || answer=
    case $answer in
    y | Y | yes) ;;
    *) note "declined; no config written" && exit 0 ;;
    esac

    # The store write above and this pi-jail.conf write are separate
    # phases: a failed pj config add leaves store_ready true, so a rerun
    # comes straight back here instead of recomposing the kubeconfig.
    if ! pj config add -v "$real:/opt/oc/oc:ro,z" -v "$store:/home/.kube:ro,z" \
      -p /opt/oc -H "api.crc.testing:host.containers.internal"; then
      die "pj config add failed; the store at $store was already written -
rerun to retry adoption, it will not recompose"
    fi
    note "adopted oc: $real -> /opt/oc/oc (read-only); store -> /home/.kube (read-only)"
  fi
fi

# Verification (skip unless asked): the host mapping unpoisons api.crc.testing
# inside the jail, and oc then reaches the real CRC API through it.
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
  check "api.crc.testing resolves like host.containers.internal" \
    sh -c 'a=$(getent hosts api.crc.testing | cut -d" " -f1) &&
      b=$(getent hosts host.containers.internal | cut -d" " -f1) &&
      [ -n "$a" ] && [ "$a" = "$b" ]'
  check "oc whoami succeeds against the CRC API" oc whoami
  check "oc reaches the CRC API version endpoint" \
    sh -c 'out=$(oc get --raw /version) && [ -n "$out" ]'
  if [ "$ok" -eq 1 ]; then
    note "verification passed in $ws"
  else
    note "verification failed in $ws; the config was written, fix and re-verify:
  - check the mounts in pj config output
  - inspect the jail by hand: pj debug $ws
  - SELinux denials on the mount: see the pi-jail README's volume section
  - stale credentials after a CRC VM recreation: remove the store dir ($store) and rerun the recipe"
    exit 1
  fi
fi
