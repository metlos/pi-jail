#!/bin/sh
# pi-jail recipe: adopt yamllint into this project's jail from a shared store.
#
# yamllint is a Python program bound to its interpreter's site-packages, so a
# host binary cannot be mounted across the jail boundary. Instead the recipe
# prepares a self-contained store once - uv-managed Python plus the yamllint
# venv under ~/.local/share/pi-jail/tools/yamllint - via pj prepare (an
# ephemeral container; no project or jail context). Every project then mounts
# the store read-only at the fixed path /opt/yamllint, so the absolute
# shebangs inside it resolve. Prompts before writing config; verifies in a
# workspace's jail when run via `pj inject yamllint --verify <ws/name>`
# (PI_JAIL_VERIFY_WS).
set -u

die() {
  echo "yamllint recipe: $*" >&2
  exit 1
}

note() {
  echo "yamllint recipe: $*"
}

store="${XDG_DATA_HOME:-$HOME/.local/share}/pi-jail/tools/yamllint"
target=/opt/yamllint
# uv's bin/ launcher is a symlink to an absolute /opt/yamllint/... path: it
# resolves only inside jails that mount the store at $target. Host-side
# checks must look at the real venv binary the launcher points at.
prepared=$store/tools/yamllint/bin/yamllint

# Prepare once, share across projects: the store carries its own
# uv-managed Python interpreter, so it is independent of the image's Python
# and of any single jail. A partial store (failed prepare) re-runs prepare.
if [ -x "$prepared" ]; then
  note "store already prepared at $store; nothing to prepare"
else
  echo
  echo "Prepare the shared yamllint store at $store (downloads Python and yamllint into it)?"
  printf 'Prepare now? [y/N] '
  read -r answer || answer=
  case $answer in
  y | Y | yes) ;;
  *) note "declined; nothing prepared" && exit 0 ;;
  esac
  # Writable only for this throwaway container; adoption below mounts the
  # store read-only. Pre-create the store: pj prepare validates that mount
  # sources exist (a missing source would fail before podman runs).
  mkdir -p "$store" || die "cannot create the store directory: $store"
  if ! pj prepare -v "$store:$target:z" \
    env UV_PYTHON_INSTALL_DIR=$target/python \
      UV_TOOL_DIR=$target/tools UV_TOOL_BIN_DIR=$target/bin \
      uv tool install yamllint; then
    die "pj prepare failed; the store may be partial, re-run to retry"
  fi
  [ -x "$prepared" ] || die "prepare left no yamllint in $store/tools/yamllint/bin; re-run to retry"
  note "prepared shared yamllint store: $store"
fi

# Idempotent rerun: this project already mounts the store.
if grep -q "^$store:$target:ro,z$" pi-jail.conf 2>/dev/null; then
  note "$store is already adopted; nothing to do"
else
  echo
  echo "Adopt yamllint into this project (store mounted read-only at $target, PATH prepended)?"
  printf 'Write the project config? [y/N] '
  read -r answer || answer=
  case $answer in
  y | Y | yes) ;;
  *) note "declined; no config written" && exit 0 ;;
  esac
  if ! pj config add -v "$store:$target:ro,z" -p "$target/bin"; then
    die "pj config add failed; no config written"
  fi
  note "adopted yamllint: $store -> $target (read-only)"
fi

# Verification (skip unless asked): resolve the tool in the jail, confirm it
# runs off the mounted store, and lint a scratch YAML file.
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
  check "yamllint resolves to the mounted store" \
    sh -c 'x=$(command -v yamllint) && [ "$x" = /opt/yamllint/bin/yamllint ]'
  check "yamllint runs off the store interpreter" \
    sh -c 'head -1 "$(command -v yamllint)" | grep -q "^#!/opt/yamllint/"'
  check "yamllint --version reports a version" \
    sh -c 'yamllint --version >/dev/null 2>&1'
  check "lint a scratch YAML file" \
    sh -c 'd=$(mktemp -d) && printf "a: 1\n" >"$d/x.yaml" && yamllint -d relaxed "$d/x.yaml"'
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
