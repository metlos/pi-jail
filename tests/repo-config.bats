#!/usr/bin/env bats

load helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

@test "repo_config real host jj mounts" {
	# Given existing, absent, or foreign repo config metadata, when open/debug/exec launch,
	# then host jj selects only this repo's writable config child under a read-only parent.
	REAL_JJ=$(command -v jj)
	for state in existing absent foreign; do
		out="$T/repo-config-$state.out"
		R="$T/repo-config-$state"
		mkproj "$R" "$out"
		# With ordinary metadata, host jj should keep this sibling behind the read-only parent.
		mkrepo "$R/other"
		other_config=$(cd "$R/other" && HOME="$R/home" XDG_CONFIG_HOME="$R/cfg" "$REAL_JJ" config path --repo)
		if [ "$state" = existing ]; then
			config=$(cd "$R" && HOME="$R/home" XDG_CONFIG_HOME="$R/cfg" "$REAL_JJ" config path --repo)
			expected_id=$(<"$R/.jj/repo/config-id")
			printf '[signing]\nbehavior = "drop"\n' >"$config"
		elif [ "$state" = foreign ]; then
			other_id=${other_config%/config.toml}
			other_id=${other_id##*/}
			printf '%s' "$other_id" >"$R/.jj/repo/config-id"
		else
			assert_equals "absent repo starts without config-id" "0" \
				"$([ -e "$R/.jj/repo/config-id" ] && echo 1 || echo 0)"
		fi
		for command in open debug exec; do
			rm -f "$out"
			args=("$command" foo)
			[ "$command" != exec ] || args+=(true)
			exit_status=0
			(cd "$R/shared" && HOME="$R/home" XDG_CONFIG_HOME="$R/cfg" PATH="$R/bin:$PATH" \
				"$BATS_TEST_DIRNAME/../pj" "${args[@]}") >"$R/stdout" 2>"$R/stderr" || exit_status=$?
			assert_equals "$state $command succeeds" "0" "$exit_status"
			id=$([ ! -f "$R/.jj/repo/config-id" ] || printf '%s' "$(<"$R/.jj/repo/config-id")")
			assert_equals "$state $command initializes valid config-id" "1" \
				"$([[ "$id" =~ ^[0-9a-f]{20}$ ]] && echo 1 || echo 0)"
			assert_equals "$state $command has repo metadata" "1" \
				"$([ -f "$R/cfg/jj/repos/$id/metadata.binpb" ] && echo 1 || echo 0)"
			assert_equals "$state $command mounts jj parent read-only" "$R/cfg/jj:/home/.config/jj:ro,z" \
				"$(vols "$out" | grep -F ':/home/.config/jj:ro,z')"
			assert_equals "$state $command mounts only host-resolved repo-config directory writable" \
				"$R/cfg/jj/repos/$id:/home/.config/jj/repos/$id:rw,z" \
				"$(vols "$out" | grep ':rw,z$')"
			assert_equals "$state $command never mounts all repos writable" "0" \
				"$(vols "$out" | grep -cF ':/home/.config/jj/repos:rw,z')"
			assert_equals "$state $command does not mount other repo writable" "0" \
				"$(vols "$out" | grep -Fc "${other_config%/config.toml}:/home/.config/jj/repos/")"
		done
		case "$state" in
		existing) assert_equals "launches preserve existing config-id" "$expected_id" "$id" ;;
		foreign)
			assert_equals "host jj repairs foreign config-id with ordinary writable metadata" "1" \
				"$([ "$id" != "$other_id" ] && echo 1 || echo 0)"
			;;
		absent)
			assert_equals "launches need no actual repo config file" "0" \
				"$([ -e "$R/cfg/jj/repos/$id/config.toml" ] && echo 1 || echo 0)"
			;;
		esac
	done
}

@test "repo_config rejects invalid jj lookup" {
	# Given a jj wrapper intercepting only repo-config path lookup, when the path is invalid,
	# then every failure leaves Podman stopped and the lookup runs at the project root.
	REAL_JJ=$(command -v jj)
	R="$T/repo-config-invalid"
	out="$T/repo-config-invalid.out"
	mkproj "$R" "$out"
	{
		printf '#!/bin/bash\nREAL_JJ=%q\n' "$REAL_JJ"
		cat <<'JJ_WRAPPER'
if [ "$*" = "config path --repo" ]; then
	printf '%s\n' "$PWD" >"$TEST_JJ_CWD"
	[ "$TEST_JJ_MODE" != failure ] || exit 42
	printf '%s\n' "$TEST_JJ_PATH"
else
	exec "$REAL_JJ" "$@"
fi
JJ_WRAPPER
	} >"$R/bin/jj"
	chmod +x "$R/bin/jj"
	id=0123456789abcdef0123
	mkdir -p "$R/cfg/jj/repos" "$R/outside/$id" "$R/cfg/jj/repos-escape/$id"
	ln -s "$R/cfg/jj/repos-escape/$id" "$R/cfg/jj/repos/$id"
	mkdir -p "$R/cfg/jj/repos/33333333333333333333"
	ln -s "$R/cfg/jj/repos/33333333333333333333" "$R/cfg/jj/repos/22222222222222222222"
	for mode in failure empty malformed outside missing nested traversal symlink alias; do
		case "$mode" in
		failure|empty) config= ;;
		malformed) config="$R/cfg/jj/repos/not-an-id/config.toml" ;;
		outside) config="$R/outside/$id/config.toml" ;;
		missing) config="$R/cfg/jj/repos/11111111111111111111/config.toml" ;;
		nested) config="$R/cfg/jj/repos/$id/extra/config.toml" ;;
		traversal) config="$R/cfg/jj/repos/$id/../$id/config.toml" ;;
		symlink) config="$R/cfg/jj/repos/$id/config.toml" ;;
		alias) config="$R/cfg/jj/repos/22222222222222222222/config.toml" ;;
		esac
		rm -f "$out" "$R/lookup-cwd"
		exit_status=0
		(cd "$R/shared" && HOME="$R/home" XDG_CONFIG_HOME="$R/cfg" PATH="$R/bin:$PATH" \
			TEST_JJ_MODE="$mode" TEST_JJ_PATH="$config" TEST_JJ_CWD="$R/lookup-cwd" \
			"$BATS_TEST_DIRNAME/../pj" open foo) >"$R/stdout" 2>"$R/stderr" || exit_status=$?
		assert_equals "$mode repo path fails" "1" "$exit_status"
		assert_equals "$mode repo path never starts Podman" "0" "$([ -e "$out" ] && echo 1 || echo 0)"
		assert_equals "$mode lookup runs at project root" "$R" \
			"$([ ! -f "$R/lookup-cwd" ] || printf '%s' "$(<"$R/lookup-cwd")")"
	done
}
