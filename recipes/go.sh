#!/bin/sh
# pi-jail recipe: adopt one of the locally installed Go toolchains.
#
# Collects candidates (the go on PATH plus well-known install locations,
# overridable via PI_JAIL_GO_ROOTS), lets the user pick from a menu when
# there is more than one, mounts the chosen GOROOT read-only at /opt/go and
# prepends its bin to the jail PATH. Prompts before writing config; verifies
# in a workspace's jail when run via `pj inject go --verify <ws/name>`
# (PI_JAIL_VERIFY_WS).
set -u

die() {
	echo "go recipe: $*" >&2
	exit 1
}

note() {
	echo "go recipe: $*"
}

# One validated candidate: real (realpath-resolved) GOROOT plus its version.
# Reports problems to stderr but returns success; invalid candidates are
# skipped by the caller, not fatal.
validate() { # validate GOROOT
	root=$1
	# A usable installation carries the toolchain binaries and
	# standard-library sources; a split distro layout cannot be covered by
	# one GOROOT mount.
	[ -x "$root/bin/go" ] || { echo "go recipe: skipping $root: no go binary" >&2; return 0; }
	[ -d "$root/pkg" ] || { echo "go recipe: skipping $root: no pkg tree" >&2; return 0; }
	[ -d "$root/src" ] || { echo "go recipe: skipping $root: no standard-library sources" >&2; return 0; }
	# A mutable name (current/latest/...) is a version-manager alias: host
	# upgrades would change the toolchain under running builds.
	case $root in
	*/current | */current/* | */latest | */latest/* | */stable | */stable/*)
		echo "go recipe: skipping $root: mutable version-manager alias" >&2
		return 0
		;;
	esac
	version=$(GOTOOLCHAIN=local "$root/bin/go" env GOVERSION 2>/dev/null) ||
		{ echo "go recipe: skipping $root: go env failed" >&2; return 0; }
	hostos=$(GOTOOLCHAIN=local "$root/bin/go" env GOHOSTOS 2>/dev/null) ||
		{ echo "go recipe: skipping $root: go env failed" >&2; return 0; }
	hostarch=$(GOTOOLCHAIN=local "$root/bin/go" env GOHOSTARCH 2>/dev/null) ||
		{ echo "go recipe: skipping $root: go env failed" >&2; return 0; }
	[ "$hostos" = linux ] || { echo "go recipe: skipping $root: targets $hostos, not linux" >&2; return 0; }
	case $hostarch in
	amd64 | arm64) ;;
	*) echo "go recipe: skipping $root: unsupported architecture $hostarch" >&2; return 0 ;;
	esac
	# realpath: a version-manager shim on PATH reports an alias GOROOT; the
	# immutable store directory behind it is the mountable truth.
	real=$(command -v realpath >/dev/null 2>&1 && realpath "$root" || echo "$root")
	printf '%s\t%s\n' "$real" "$version"
}

# Candidate sources: the go on PATH (via its reported GOROOT), then the
# well-known install locations (or PI_JAIL_GO_ROOTS when set: space-
# separated roots and glob patterns).
roots=""
if command -v go >/dev/null 2>&1; then
	pathroot=$(GOTOOLCHAIN=local go env GOROOT 2>/dev/null) &&
		roots="$roots $pathroot"
fi
if [ -n "${PI_JAIL_GO_ROOTS:-}" ]; then
	patterns=$PI_JAIL_GO_ROOTS
else
	patterns="${XDG_DATA_HOME:-$HOME/.local/share}/mise/installs/go/*
$HOME/.asdf/installs/golang/*
$HOME/sdk/go*
/usr/local/go
/usr/lib/golang"
fi
for pattern in $patterns; do
	for root in $pattern; do
		[ -d "$root" ] && roots="$roots $root"
	done
done

# Validate, dedupe by realpath, and collect "root<TAB>version" lines.
entries=
for root in $roots; do
	entry=$(validate "$root") || exit 1
	[ -n "$entry" ] || continue
	case "$(printf '\n%s\n' "$entries")" in
	*"$(printf '\n%s\t' "$entry" | cut -f1)"*) continue ;;
	esac
	entries="$entries$entry
"
done
[ -n "$entries" ] || die "no usable Go installation found - install Go first (https://go.dev/doc/install)"

# Newest first; the menu preselects it for an empty Enter.
entries=$(printf '%s' "$entries" | sort -t "$(printf '\t')" -k2,2 -rV)
count=$(printf '%s' "$entries" | grep -c .)

# Idempotent rerun and conflict checks run before any menu: an already
# adopted default (newest) toolchain, or a conflicting /opt/go mount,
# needs no selection.
default=$(printf '%s' "$entries" | head -1)
goroot=$(printf '%s' "$default" | cut -f1)
version=$(printf '%s' "$default" | cut -f2)
adopted=
if grep -q "^$goroot:/opt/go:ro$" pi-jail.conf 2>/dev/null; then
	note "$version at $goroot is already adopted; nothing to do"
	adopted=1
elif grep -q ':/opt/go:ro' pi-jail.conf 2>/dev/null; then
	die "a different toolchain is already mounted at /opt/go - remove its volume from pi-jail.conf first (pj config, [volumes])"
fi

# Selection: with one candidate (or an already adopted default) there is no
# menu; with several, a numbered list preselecting the newest (empty Enter
# takes it).
if [ -n "$adopted" ]; then
	choice=$default
elif [ "$count" -eq 1 ]; then
	choice=$(printf '%s' "$entries" | head -1)
else
	echo "Locally installed Go toolchains:"
	printf '%s\n' "$entries" | awk -F '\t' '{printf "  %d) %s (%s)\n", NR, $2, $1}'
	printf 'Select a toolchain [1]: '
	read -r answer || answer=
	case $answer in
	"") choice=$(printf '%s' "$entries" | head -1) ;;
	*[!0-9]*) die "invalid selection: $answer" ;;
	*) [ "$answer" -ge 1 ] && [ "$answer" -le "$count" ] || die "selection out of range: $answer"
		choice=$(printf '%s' "$entries" | sed -n "${answer}p")
		;;
	esac
fi
goroot=$(printf '%s' "$choice" | cut -f1)
version=$(printf '%s' "$choice" | cut -f2)

if [ -z "$adopted" ]; then
	echo
	echo "Adopt $version at $goroot (mounted read-only at /opt/go, PATH prepended, GOTOOLCHAIN=local)?"
	printf 'Write the project config? [y/N] '
	read -r answer || answer=
	case $answer in
	y | Y | yes) ;;
	*) note "declined; no config written" && exit 0 ;;
	esac
	if ! pj config add -v "$goroot:/opt/go:ro" -p /opt/go/bin -e GOTOOLCHAIN=local; then
		die "pj config add failed; no config written"
	fi
	note "adopted $version: $goroot -> /opt/go (read-only)"
fi

# Verification (skip unless asked): resolve go in the jail, confirm it is the
# adopted installation, and exercise compile+link+run past `go version`.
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
	check "go resolves to the mounted installation" sh -c 'x=$(command -v go) && [ "$x" = /opt/go/bin/go ]'
	check "go version reports the adopted toolchain" sh -c 'go version | grep -qF "$(GOTOOLCHAIN=local go env GOVERSION)"'
	check "GOROOT is the mount, GOTOOLCHAIN local, caches in the jail home" \
		sh -c '[ "$(go env GOROOT)" = /opt/go ] && [ "$(go env GOTOOLCHAIN)" = local ] &&
			case "$(go env GOCACHE)$(go env GOMODCACHE)" in /home/*) exit 0 ;; esac; exit 1'
	check "compile, link and run a standard-library test binary" \
		go test -run '^$' fmt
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
