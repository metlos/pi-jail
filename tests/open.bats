#!/usr/bin/env bats

load helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

@test "open baseline mounts" {
	# Given an adopted project without pi-jail.conf, when opening its workspace,
	# then the initialized jj config and fixed mounts are present.
	out="$T/base.out"
	mkproj "$T/base" "$out"
	( cd "$T/base" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" open foo ) >/dev/null 2>&1
	assert_equals "baseline includes initialized jj parent and repo mounts" "9" "$(vols "$out" | wc -l)"
	assert_equals "baseline home mount last" \
		"$T/base/shared/home:/home:z" "$(vols "$out" | tail -1)"
	assert_equals "baseline mounts newly initialized jj config read-only" "1" \
		"$(vols "$out" | grep -cE ':(/home/.config/jj|/home/.gitconfig|/home/.config/git):ro,z$')"
}

@test "open vcs config ro mounts" {
	# Given host jj and git user config, when opening a workspace,
	# then all host config mounts are read-only.
	out="$T/vcs.out"
	mkproj "$T/vcs" "$out"
	mkdir -p "$T/vcs/home" "$T/vcs/cfg/jj" "$T/vcs/cfg/git"
	touch "$T/vcs/home/.gitconfig"
	( cd "$T/vcs" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" open foo ) >/dev/null 2>&1
	assert_equals "vcs config gets 3 ro mounts" "3" \
		"$(vols "$out" | grep -cE ':(/home/.config/jj|/home/.gitconfig|/home/.config/git):ro,z$')"
	assert_equals "jj config dir mounted" "$T/vcs/cfg/jj:/home/.config/jj:ro,z" \
		"$(vols "$out" | grep -m1 '/home/.config/jj:ro,z')"
	assert_equals "gitconfig mounted" "$T/vcs/home/.gitconfig:/home/.gitconfig:ro,z" \
		"$(vols "$out" | grep -m1 '/home/.gitconfig:ro,z')"
	assert_equals "git config dir mounted" "$T/vcs/cfg/git:/home/.config/git:ro,z" \
		"$(vols "$out" | grep -m1 '/home/.config/git:ro,z')"
}

@test "open configured volumes" {
	# Given volumes and env in pi-jail.conf, when opening the workspace,
	# then only volumes append after fixed mounts (even shadowing ones).
	out="$T/vols.out"
	mkproj "$T/vols" "$out"
	cat >"$T/vols/pi-jail.conf" <<EOF
# comment

[volumes]
$T/vols/shared/project:/work/shared/project
/tmp:/mnt/tmp:z
$T/vols/shared/home:/home

[env]
KEEP=value
EOF
	( cd "$T/vols" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" open foo ) >"$T/vols/stdout" 2>&1
	assert_equals "3 extra mounts appended" "12" "$(vols "$out" | wc -l)"
	assert_equals "extra mount after fixed ones" \
		"$T/vols/shared/project:/work/shared/project" "$(vols "$out" | head -10 | tail -1)"
	assert_equals "env section not mounted" "0" "$(vols "$out" | grep -c 'KEEP=value')"
	assert_equals "shadowing mount allowed" "1" "$(vols "$out" | grep -c ':/home$')"
	assert_equals "startup line lists mounts" "1" \
		"$(grep -c 'extra mounts: .*/work/shared/project /tmp:/mnt/tmp:z .*/home)' "$T/vols/stdout")"
}

@test "open spaced volume specs" {
	# Given a volume source with spaces, when opening a workspace,
	# then the spec is passed to Podman as one argument.
	out="$T/ws.out"
	mkproj "$T/ws" "$out"
	mkdir -p "$T/ws/my dir"
	printf '[volumes]\n%s/my dir:/mnt/dir\n' "$T/ws/" >"$T/ws/pi-jail.conf"
	( cd "$T/ws" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" open foo ) >/dev/null 2>&1
	assert_equals "spaced spec mounted" "1" \
		"$(vols "$out" | grep -c 'my dir:/mnt/dir')"
}

@test "open missing volume source" {
	# Given a nonexistent bind source, when opening a workspace,
	# then validation rejects it before starting Podman.
	out="$T/miss.out"
	mkproj "$T/miss" "$out"
	printf '[volumes]\n%s:/mnt/nope\n' "$T/miss/no-such-src" >"$T/miss/pi-jail.conf"
	exit_status=0
	( cd "$T/miss" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" open foo ) >"$T/miss/stdout" 2>"$T/miss/stderr" || exit_status=$?
	assert_equals "missing src exit code" "1" "$exit_status"
	assert_equals "missing src never runs podman" "0" "$([ -e "$out" ] && wc -l <"$out" || echo 0)"
	assert_equals "missing src error names path" "1" \
		"$(grep -c 'no-such-src' "$T/miss/stderr")"
	assert_equals "missing src error names global section" "1" \
		"$(grep -Fc 'pi-jail.conf [volumes]' "$T/miss/stderr")"
}
