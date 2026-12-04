load helpers

@test "entrypoint preserves PATH, environment, settings, and literal payloads" {
	# given: a seeded home, user settings, and baseline and project commands
	# when: the real POSIX entrypoint runs with prefix, empty, or unset carrier
	# then: child environment and arguments survive literally; settings merge and payloads do not execute
	entrypoint="$BATS_TEST_DIRNAME/../scripts/entrypoint.sh"
	T="$BATS_TEST_TMPDIR"
	mkdir -p "$T/seed/.pi/agent" "$T/baseline" "$T/project tools"
	printf '{"packages": ["seed-package"]}\n' >"$T/seed/.pi/agent/settings.json"
	printf '%s\n' '#!/bin/sh' 'touch "$GRAPH_INVOKED"' >"$T/baseline/code-review-graph"
	printf '#!/bin/sh\nprintf "%%s\\n" "$PATH" "${PI_JAIL_PATH_PREPEND-unset}" "$PROJECT_VALUE" "$@"\n' \
		>"$T/baseline/inspect-env"
	chmod +x "$T/baseline/code-review-graph" "$T/baseline/inspect-env"
	cp "$T/baseline/code-review-graph" "$T/project tools/"
	printf '#!/bin/sh\nprintf "project-command\\n"\nexec "%s/baseline/inspect-env" "$@"\n' "$T" \
		>"$T/project tools/inspect-env"
	chmod +x "$T/project tools/inspect-env"
	baseline="$T/baseline:/usr/bin:/bin"
	payload='$HOME/$(touch path-payload)/`touch path-backtick`'
	prefix="$T/project tools:/container/$payload:/missing container dir"
	for mode in prefix empty unset; do
		rm -f "$T/graph-invoked"
		mkdir -p "$T/$mode/.pi/agent"
		printf '{"packages": ["user-package"]}\n' >"$T/$mode/.pi/agent/settings.json"
		(
			cd "$T"
			export HOME="$T/$mode" HOME_SEED_DIR="$T/seed" PATH="$baseline"
			export GRAPH_INVOKED="$T/graph-invoked"
			export PROJECT_VALUE=' literal = "quotes" $HOME $(touch env-payload) '
			case $mode in
			prefix) export PI_JAIL_PATH_PREPEND="$prefix" ;;
			empty) export PI_JAIL_PATH_PREPEND= ;;
			unset) unset PI_JAIL_PATH_PREPEND ;;
			esac
			/bin/sh "$entrypoint" inspect-env 'argument with spaces' 'equals=a=b'
		) >"$T/output" 2>"$T/stderr" && code=0 || code=$?
		assert_equals "$mode entrypoint executes command" "0" "$code"
		expected_path=$baseline
		mapfile -t actual <"$T/output"
		assert_equals "$mode graph not invoked" "0" "$([ -e "$T/graph-invoked" ] && echo 1 || echo 0)"
		if [ "$mode" = prefix ]; then
			expected_path="$prefix:$baseline"
			assert_equals "$mode command resolves from prepended directory" "project-command" "${actual[0]-}"
			actual=("${actual[@]:1}")
		fi
		assert_equals "$mode child PATH preserves inherited baseline" "$expected_path" "${actual[0]-}"
		assert_equals "$mode child cannot propagate carrier" "unset" "${actual[1]-}"
		assert_equals "$mode env inherited literally" ' literal = "quotes" $HOME $(touch env-payload) ' "${actual[2]-}"
		assert_equals "$mode command receives spaced argument" 'argument with spaces' "${actual[3]-}"
		assert_equals "$mode command receives equals argument" 'equals=a=b' "${actual[4]-}"
		assert_equals "$mode settings still seeded and merged" '["seed-package","user-package"]' \
			"$(jq -c .packages "$T/$mode/.pi/agent/settings.json")"
	done
	assert_equals "shell payloads never execute" "1" \
		"$([ ! -e "$T/path-payload" ] && [ ! -e "$T/path-backtick" ] && [ ! -e "$T/env-payload" ] && echo 1 || echo 0)"
}
