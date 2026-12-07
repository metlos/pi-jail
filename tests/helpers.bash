# Shared helpers for the pj bats test suite. Loaded via `load helpers`.
# Provides per-file jj fixtures and assertions; tests bring their own
# project state (each file re-creates what it needs).

# Assertions -------------------------------------------------------------

# assert_equals NAME EXPECTED ACTUAL -- check() from the old smoke suite
assert_equals() {
	if [ "$2" != "$3" ]; then
		echo "# NAME:     $1" >&2
		echo "# expected: $2" >&2
		echo "# actual:   $3" >&2
		return 1
	fi
}

# assert_output_equals EXPECTED -- compare against multi-line $output
assert_output_equals() {
	if [ "$1" != "$output" ]; then
		echo "# expected: $1" >&2
		echo "# actual:   $output" >&2
		return 1
	fi
}

# Fixtures ---------------------------------------------------------------

# Guard for fixtures that need jj (colocated repos, adoption layout).
require_jj() {
	command -v jj >/dev/null 2>&1 || skip "jj is required"
}

# jq is required for the settings.json package merge during home seeding.
require_jq() {
	command -v jq >/dev/null 2>&1 || skip "jq is required"
}

# Per-test fake bin dir: tests put their own podman (and other stubs) here.
# Re-created by every test file's setup() unless it has its own BIN handling.
reset_bin() {
	BIN="$BATS_TEST_TMPDIR/bin"
	rm -rf "$BIN"
	mkdir -p "$BIN"
}

# A fake adopted project: jj repo, ws/, podman stub appending argv to PODMAN_OUT.
# Files are created after adoption, when the narrowed pattern keeps jj's
# auto-tracking from absorbing and deleting them.
mkproj() { # mkproj DIR PODMAN_OUT
	mkdir "$1"
	(cd "$1" && jj git init --colocate) >/dev/null 2>&1
	adopt "$1"
	# seed/base saved for the fixed image id below: pj open's base refresh
	# matches the marker and never needs the (stubbed) podman to extract
	mkdir -p "$1/bin" "$1/home" "$1/shared/home" "$1/shared/project" \
		"$1/cfg/pi-jail/seed/base" "$1/cfg/pi-jail/seed/overlay" "$1/ws/foo"
	: >"$1/cfg/pi-jail/jail.env"
	for f in models.json mcp.json settings.json; do : >"$1/cfg/pi-jail/$f"; done
	printf 'sha256:test-image\n' >"$1/cfg/pi-jail/seed/.base-id"
	cat >"$1/bin/podman" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >>"$2"
case " \$* " in
*' inspect pi-jail:latest '*) printf 'sha256:test-image\n'; exit 0 ;;
esac
exit 0
EOF
	chmod +x "$1/bin/podman"
}

# A fresh colocated jj repo.
mkrepo() { # mkrepo DIR
	mkdir "$1"
	(cd "$1" && jj git init --colocate) >/dev/null 2>&1
}

# What pj init leaves behind: ws/ + a narrowed root, so cd_root detects it.
adopt() { # adopt DIR
	mkdir -p "$1/ws"
	(cd "$1" && jj sparse set --clear --add ws) >/dev/null 2>&1
}

# Volume specs of the stubbed podman run, in order (one arg per line).
vols() { # vols PODMAN_OUT
	awk 'p=="-v"{print} {p=$0}' "$1"
}

# Body of a pi-jail.conf section (empty when file or section is missing).
conf() { # conf PROJ SECTION
	awk -v s="[$2]" '$0==s{f=1;next} /^\[/{f=0} f' "$1/pi-jail.conf" 2>/dev/null
}

# Write a logging-only pj stub into DIR; store-faking recipes supply their own.
mk_pj_stub() { # mk_pj_stub DIR
	cat >"$1/pj" <<'EOF'
#!/bin/sh
case "$1" in
prepare) printf 'pj prepare called with: %s\n' "$*" ;;
config) printf 'pj config called with: %s\n' "$*" ;;
exec) printf 'pj exec called with: %s\n' "$2" ;;
esac
EOF
	chmod +x "$1/pj"
}
