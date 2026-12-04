#!/usr/bin/env bats

load helpers

prep_pj() { # prep_pj -- runs pj prepare from outside any project root
	( cd "$T" && HOME="$PREP/home" XDG_CONFIG_HOME="$PREP/cfg" PATH="$PREP/bin:$PATH" \
		"$P" prepare "${@}" )
}

given_root_prepare() { # given_root_prepare ARGS... -- prepare with stubbed podman, capture output
	: >"$out"
	( cd "$T" && HOME="$PREP/home" XDG_CONFIG_HOME="$PREP/cfg" PATH="$PREP/bin:$PATH" \
		"$P" prepare "$@" ) >/dev/null 2>&1
}

setup() {
	T="$BATS_TEST_TMPDIR"
	P="$BATS_TEST_TMPDIR/pj-installed"
	cp "$BATS_TEST_DIRNAME/../pj" "$BATS_TEST_TMPDIR/pj-installed"
	out="$T/prep.out"
	mkdir -p "$T/prep/src"
	PREP="$T/prep"
	mkdir -p "$PREP/home" "$PREP/cfg/pi-jail" "$PREP/bin"
	for f in jail.env models.json settings.json mcp.json; do : >"$PREP/cfg/pi-jail/$f"; done
	cat >"$PREP/bin/podman" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >>"$out"
EOF
	chmod +x "$PREP/bin/podman"
}

# given: a stubbed podman and no adopted project root
# when: pj prepare runs a command with user mounts
# then: it runs a throwaway container with only the given mounts, no jail
# context (workspace, env-file, models.json, loopback mapping), no -it
@test "prepare runs an ephemeral container outside any project" {
	run prep_pj -v "$PREP/src:/opt/x:z" env FOO=bar uv tool install yamllint
	assert_equals "prepare runs podman" "1" "$([ -s "$out" ] && echo 1 || echo 0)"
	assert_equals "prepare has no -it flags" "0" "$(grep -cE '^-(i|t)+$' "$out")"
	assert_equals "prepare sets --rm" "1" "$(grep -c '^--rm$' "$out")"
	assert_equals "prepare sets --userns=keep-id" "1" "$(grep -c '^--userns=keep-id$' "$out")"
	assert_equals "prepare gives the container a throwaway HOME" "1" "$(grep -c '^HOME=/tmp$' "$out")"
	assert_equals "prepare mounts only the given volume" "1" "$([ "$(vols "$out" | wc -l)" -eq 1 ] && echo 1 || echo 0)"
	assert_equals "prepare mounts the given spec" "$PREP/src:/opt/x:z" "$(vols "$out")"
	assert_equals "prepare runs the image" "1" "$(grep -c '^pi-jail:latest$' "$out")"
	assert_equals "prepare passes the command through" "env
FOO=bar
uv
tool
install
yamllint" \
		"$(grep -A6 '^pi-jail:latest$' "$out" | tail -6)"
	assert_equals "prepare maps no host loopback" "0" \
		"$(grep -cE 'pasta|169\.254\.1\.3|host\.containers\.internal' "$out")"
	assert_equals "prepare passes no env-file" "0" "$(grep -c '^--env-file$' "$out")"
	assert_equals "prepare mounts no jail home" "0" "$(grep -c ':/home' "$out")"
}

# given: a path that does not exist
# when: pj prepare mounts it
# then: validation fails and names the missing source on stderr
@test "prepare reports a missing source" {
	: >"$out"
	run prep_pj -v "/no-such-src:/opt/x" true
	assert_equals "prepare fails on missing source" "1" "$status"
	assert_equals "prepare missing source names the path" "1" \
		"$(prep_pj -v "/no-such-src:/opt/x" true 2>&1 >/dev/null | grep -c 'no-such-src')"
}

# given: a stubbed podman outside any project root
# when: pj prepare receives no mounts or no command
# then: zero mounts work, but a missing command is a usage error
@test "prepare handles zero mounts and a missing command" {
	run prep_pj true
	assert_equals "prepare accepts zero mounts" "0" "$status"
	run prep_pj -v "$PREP/src:/opt/x:z"
	assert_equals "prepare without a command is usage error" "2" "$status"
}

# given: a caller that pre-creates its store directory (like the yamllint recipe)
# when: pj prepare mounts it
# then: validation passes and podman runs with the mount
@test "prepare mounts a caller-created source directory" {
	mkdir -p "$PREP/store"
	: >"$out"
	run prep_pj -v "$PREP/store:/opt/store:z" true
	assert_equals "prepare accepts caller-created source dir" "0" "$status"
	assert_equals "prepare ran podman with the store mount" "$PREP/store:/opt/store:z" "$(vols "$out")"
}

# given: a path that does not exist and is not created
# when: pj prepare mounts it
# then: it fails before podman without creating root-owned junk
@test "prepare rejects a missing source before podman" {
	: >"$out"
	run prep_pj -v "$PREP/nosuch:/opt/nosuch" true
	assert_equals "prepare rejects missing source" "1" "$status"
	assert_equals "prepare missing source runs no podman" "0" "$([ -s "$out" ] && echo 1 || echo 0)"
}

# given: a stubbed podman
# when: pj prepare --root runs a command
# then: the container keeps every prepare property (throwaway HOME, only the
# given mounts, no jail context, no loopback, no -it) but maps the default
# user namespace instead of keep-id, so package managers (dnf --installroot)
# can chown as root; container root still maps to the host user
@test "prepare --root keeps isolation but drops keep-id" {
	mkdir -p "$PREP/store"
	run given_root_prepare --root -v "$PREP/store:/opt/store:z" true
	assert_equals "prepare --root succeeds" "0" "$status"
	assert_equals "prepare --root drops keep-id userns" "0" "$(grep -c '^--userns=keep-id$' "$out")"
	assert_equals "prepare --root sets --rm" "1" "$(grep -c '^--rm$' "$out")"
	assert_equals "prepare --root keeps throwaway HOME" "1" "$(grep -c '^HOME=/tmp$' "$out")"
	assert_equals "prepare --root mounts only the given volume" "1" \
		"$([ "$(vols "$out" | wc -l)" -eq 1 ] && echo 1 || echo 0)"
	assert_equals "prepare --root runs the image" "1" "$(grep -c '^pi-jail:latest$' "$out")"
	assert_equals "prepare --root passes the command through" "true" \
		"$(grep -A1 '^pi-jail:latest$' "$out" | tail -1)"
	assert_equals "prepare --root maps no host loopback" "0" \
		"$(grep -cE 'pasta|169\\.254\\.1\\.3|host\\.containers\\.internal' "$out")"
	assert_equals "prepare --root passes no env-file" "0" "$(grep -c '^--env-file$' "$out")"
	assert_equals "prepare --root mounts no jail home" "0" "$(grep -c ':/home' "$out")"
	assert_equals "prepare --root has no -it flags" "0" "$(grep -cE '^-(i|t)+$' "$out")"
}

# given: a stubbed podman and the default prepare mode
# when: pj prepare runs a command
# then: keep-id stays
@test "prepare default keeps keep-id userns" {
	mkdir -p "$PREP/store"
	: >"$out"
	run given_root_prepare -v "$PREP/store:/opt/store:z" true
	assert_equals "prepare default keeps keep-id userns" "1" "$(grep -c '^--userns=keep-id$' "$out")"
}

# given: a --root invocation without a command
# when: pj prepare validates its arguments
# then: it reports a usage error
@test "prepare --root requires a command" {
	run given_root_prepare --root
	assert_equals "prepare --root without a command is usage error" "2" "$status"
}

# given: --root before or after a -v mount
# when: pj prepare parses its flags
# then: both flag orders work
@test "prepare parses --root in either flag order" {
	mkdir -p "$PREP/store"
	for flagorder in "--root -v $PREP/store:/opt/store:z true" "-v $PREP/store:/opt/store:z --root true"; do
		run given_root_prepare $flagorder
		assert_equals "prepare parses flag order: $flagorder" "0" "$status"
	done
}
