#!/bin/sh
# pi-jail recipe: adopt the host's Rust toolchain.
#
# Mounts the host's RUSTUP_HOME read-only at /opt/rustup (every installed
# toolchain visible; the host default, `cargo +<toolchain>` and project
# rust-toolchain.toml files all dispatch as on the host), and the host's
# CARGO_HOME writable at /opt/cargo so the registry, git checkouts and the
# package-cache lock are shared with the host and every other jail. Two
# read-only shadows keep the jail from poisoning the host: cargo's bin/
# (rustup shims and host-installed tools) and config.toml when it exists.
# Toolchain management (rustup update, component add) stays host-side.
# Prompts before writing config; verifies in a workspace's jail when run via
# `pj inject rust --verify <ws/name>` (PI_JAIL_VERIFY_WS).
set -u

die() {
	echo "rust recipe: $*" >&2
	exit 1
}

note() {
	echo "rust recipe: $*"
}

# A mutable name (current/latest/...) is a version-manager alias: host
# upgrades would change the toolchain under running builds.
refuse_mutable() { # refuse_mutable PATH WHAT
	case $1 in
	*/current | */current/* | */latest | */latest/* | */stable | */stable/*)
		die "$2 resolves to a mutable version-manager alias: $1
mount an immutable version path instead (see your version manager's store path)"
		;;
	esac
}

realpath_of() { # realpath_of PATH
	command -v realpath >/dev/null 2>&1 && realpath "$1" || echo "$1"
}

# ---------------------------------------------------------------- rustup host

# The rustup case: shims on PATH, RUSTUP_HOME holding every toolchain. One
# adoption covers all of them; nothing is pinned, rust-toolchain.toml works.
rustup_home=""
cargo_home=""
if command -v rustup >/dev/null 2>&1; then
	shim=$(command -v rustup)
	shim_dir=$(dirname "$shim")
	# rustup's shims live in CARGO_HOME/bin.
	guess_cargo=${CARGO_HOME:-}
	[ -n "$guess_cargo" ] || guess_cargo="$shim_dir/.."
	guess_cargo=$(cd -- "$guess_cargo" 2>/dev/null && pwd -P) ||
		die "cannot resolve CARGO_HOME from $shim_dir"
	cargo_home=$guess_cargo
	rustup_home=${RUSTUP_HOME:-$HOME/.rustup}
	[ -d "$rustup_home/toolchains" ] ||
		die "no toolchains in $rustup_home - run 'rustup toolchain install stable' on the host first"
	# A toolchain must actually resolve; a broken rustup state must not adopt.
	rustup which rustc >/dev/null 2>&1 ||
		die "rustup cannot resolve a rustc in $rustup_home - run 'rustup toolchain install stable' on the host first"
	# the rustc shim (not `rustup rustc` - rustup proxies no subcommands): it
	# dispatches to the default toolchain exactly like an in-jail cargo build
	[ -x "$shim_dir/rustc" ] || die "no rustc shim next to rustup in $shim_dir - a broken rustup install"
	version=$("$shim_dir/rustc" --version 2>/dev/null) ||
		die "the host rustc shim failed: $shim_dir/rustc --version"
	version=$(printf '%s\n' "$version" | cut -d' ' -f2)
	[ -n "$version" ] || die "rustup reported no rustc version"
	toolchains=$("$shim" toolchain list 2>/dev/null | wc -l | tr -d ' ')
	[ "${toolchains:-0}" -ge 1 ] || toolchains=1
	rustup_home=$(realpath_of "$rustup_home")
	cargo_home=$(realpath_of "$cargo_home")
	refuse_mutable "$rustup_home" "RUSTUP_HOME"
	refuse_mutable "$cargo_home" "CARGO_HOME"
	# a host cargo config is shared with the jail; shadow it read-only so the
	# jail cannot rewrite it (the rw parent still allows creating it when the
	# host has none - accepted residual)
	cargo_config=
	[ -f "$cargo_home/config.toml" ] && cargo_config=1

	# Idempotent rerun and conflict checks before any prompt.
	adopted=
	if grep -q "^$rustup_home:/opt/rustup:ro" pi-jail.conf 2>/dev/null &&
		grep -q "^$cargo_home:/opt/cargo:rw" pi-jail.conf 2>/dev/null; then
		note "rustup at $rustup_home is already adopted; nothing to do"
		adopted=1
	elif grep -q ':/opt/rustup' pi-jail.conf 2>/dev/null; then
		die "a different toolchain is already mounted at /opt/rustup - remove its volume from pi-jail.conf first (pj config, [volumes])"
	elif grep -q ':/opt/cargo' pi-jail.conf 2>/dev/null; then
		die "a different cargo home is already mounted at /opt/cargo - remove its volume from pi-jail.conf first (pj config, [volumes])"
	fi

	if [ -z "$adopted" ]; then
		echo
		echo "Adopt the host rustup ($toolchains toolchains, default rustc $version):
  $rustup_home -> /opt/rustup (read-only, all host toolchains)
  $cargo_home -> /opt/cargo (writable registry shared with the host)
  $cargo_home/bin and config.toml shadowed read-only (host binaries protected)"
		printf 'Write the project config? [y/N] '
		read -r answer || answer=
		case $answer in
		y | Y | yes) ;;
		*) note "declined; no config written" && exit 0 ;;
		esac
		# Mount order matters: the rw cargo home first, then the ro shadows
		# inside it; volumes are mounted in listed order, later ones shadow.
		if ! pj config add \
			-v "$rustup_home:/opt/rustup:ro,z" \
			-v "$cargo_home:/opt/cargo:rw,z" \
			-v "$cargo_home/bin:/opt/cargo/bin:ro,z" \
			${cargo_config:+-v "$cargo_home/config.toml:/opt/cargo/config.toml:ro,z"} \
			-e RUSTUP_HOME=/opt/rustup \
			-e CARGO_HOME=/opt/cargo \
			-p /opt/cargo/bin; then
			die "pj config add failed; no config written"
		fi
		note "adopted rustup: $rustup_home -> /opt/rustup (read-only), registry shared at /opt/cargo"
	fi

	# Verification (skip unless asked): resolve cargo in the jail, confirm the
	# shared registry and toolchains, and compile+run a scratch crate.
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
		check "cargo resolves to the rustup shim" \
			sh -c 'x=$(command -v cargo) && [ "$x" = /opt/cargo/bin/cargo ]'
		check "rustc runs the host default toolchain" \
			sh -c 'rustc --version | grep -q "rustc '"$version"'"'
		check "RUSTUP_HOME and CARGO_HOME point at the mounts" \
			sh -c '[ "$RUSTUP_HOME" = /opt/rustup ] && [ "$CARGO_HOME" = /opt/cargo ]'
		check "the registry is the shared host registry" \
			sh -c '[ -d "$CARGO_HOME/registry" ]'
		check "compile, link and run a scratch crate" \
			sh -c 'd=$(mktemp -d) && cd "$d" &&
				cargo init --name scratch -q &&
				cargo run -q'
		if [ "$ok" -eq 1 ]; then
			note "verification passed in $ws"
		else
			note "verification failed in $ws; the config was written, fix and re-verify:
  - check the mounts in pj config output
  - inspect the jail by hand: pj debug $ws
  - SELinux denials on the mount: see the pi-jail README's volume section"
			exit 1
		fi
	fi
	exit 0
fi

# ------------------------------------------------------- plain rustc install

# No rustup: a distro-style rustc/cargo pair. Adopt the directory holding
# them read-only; no registry sharing (there is no host registry home), so
# CARGO_HOME stays in the jail home.
command -v rustc >/dev/null 2>&1 ||
	die "no rustup and no rustc on the host PATH - install rustup first (https://rustup.rs)"

rustc=$(command -v rustc)
rustc_real=$(realpath_of "$rustc")
refuse_mutable "$rustc_real" "rustc"
[ -x "$rustc_real" ] || die "resolved rustc is not executable: $rustc_real"
bindir=$(dirname "$rustc_real")
[ -x "$bindir/cargo" ] ||
	die "no cargo next to rustc in $bindir - a split install cannot be adopted; install rustup instead (https://rustup.rs)"
toolroot=$(cd -- "$bindir/.." && pwd -P) || die "cannot resolve $bindir/.."
version=$("$rustc_real" --version 2>/dev/null) || die "rustc --version failed: $rustc_real"
version=$(printf '%s\n' "$version" | cut -d' ' -f2)
[ -n "$version" ] || die "rustc reported no version: $rustc_real"

adopted=
if grep -q "^$toolroot:/opt/rust:ro" pi-jail.conf 2>/dev/null; then
	note "rust $version at $toolroot is already adopted; nothing to do"
	adopted=1
elif grep -q ':/opt/rust' pi-jail.conf 2>/dev/null; then
	die "a different toolchain is already mounted at /opt/rust - remove its volume from pi-jail.conf first (pj config, [volumes])"
fi

if [ -z "$adopted" ]; then
	echo
	echo "Adopt rust $version at $toolroot (mounted read-only at /opt/rust, PATH prepended; no rustup - the registry stays in the jail home)?"
	printf 'Write the project config? [y/N] '
	read -r answer || answer=
	case $answer in
	y | Y | yes) ;;
	*) note "declined; no config written" && exit 0 ;;
	esac
	if ! pj config add \
		-v "$toolroot:/opt/rust:ro,z" \
		-e RUSTUP_HOME=/opt/rust \
		-e CARGO_HOME=/opt/cargo \
		-p /opt/rust/bin; then
		die "pj config add failed; no config written"
	fi
	note "adopted rust $version: $toolroot -> /opt/rust (read-only)"
fi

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
	check "rustc and cargo resolve to the mounted toolchain" \
		sh -c 'x=$(command -v rustc) && [ "$x" = /opt/rust/bin/rustc ] &&
			y=$(command -v cargo) && [ "$y" = /opt/rust/bin/cargo ]'
	check "compile, link and run a scratch crate" \
		sh -c 'd=$(mktemp -d) && cd "$d" &&
			cargo init --name scratch -q &&
			cargo run -q'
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
