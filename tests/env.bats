#!/usr/bin/env bats
load helpers

setup_file() {
	require_jj
	# BATS_TEST_TMPDIR exists only inside individual tests.
	export P="$BATS_FILE_TMPDIR/pj-installed"
	cp "$BATS_TEST_DIRNAME/../pj" "$P"
}

setup() {
	T="$BATS_TEST_TMPDIR"
	out="$T/env.out"
	mkproj "$T/env" "$out"
	mkdir -p "$T/env/ws/bar"
	literal='LITERAL= spaces = "quotes" $HOME $(touch env-payload) `touch env-backtick` '
	printf '[env]\r\n# ignored\r\n\r\nEMPTY=\r\nEQUALS=a=b=c\r\n%s\r\nDUP=first\r\nDUP=last\r\n' \
		"$literal" >"$T/env/pi-jail.conf"
	printf '[path-prepend]\r\n/container/not-on-host\r\n/container/with spaces\r\n' >>"$T/env/pi-jail.conf"
	printf '[volumes]\r\n# shared mounts\r\n\r\n/tmp:/mnt/all\r\n/tmp:/mnt/last' >>"$T/env/pi-jail.conf"
	expected_env="--env-file
$T/env/cfg/pi-jail/jail.env
--env
EMPTY=
--env
EQUALS=a=b=c
--env
$literal
--env
DUP=first
--env
DUP=last
--env
PI_JAIL_PATH_PREPEND=/container/not-on-host:/container/with spaces
--env
PI_JAIL_HOME_SEEDED=1"
	printf 'DUP=user\nPI_JAIL_PATH_PREPEND=/hijack\n' >"$T/env/cfg/pi-jail/jail.env"
}

project_pj() {
	( cd "$T/env" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" "$P" "$@" )
}

# Extract actual argument pairs, not substrings that could hide ordering bugs.
env_args() {
	local arg previous=
	while IFS= read -r arg; do
		case $previous in --env | --env-file) printf '%s\n%s\n' "$previous" "$arg" ;; esac
		previous=$arg
	done <"$out"
}

@test "project env, paths and volumes are literal and shared by every jail" {
	# given: globals with literal shell syntax, duplicates, CRLF and user-wide overrides
	# when: opening or debugging either workspace
	for invocation in 'open foo' 'debug foo' 'open bar' 'debug bar'; do
		: >"$out"
		read -r command workspace <<<"$invocation"
		run project_pj "$command" "$workspace"
		# then: ordered project env and mounts reach every jail
		assert_equals "$invocation accepts global env and paths" "0" "$status"
		assert_equals "$invocation env-file precedes literal ordered overrides" "$expected_env" "$(env_args)"
		assert_equals "$invocation shares ordered project mounts" "/tmp:/mnt/all
/tmp:/mnt/last" "$(vols "$out" | grep '/mnt/')"
	done
	assert_equals "config payloads never execute" "1" \
		"$([ ! -e "$T/env/env-payload" ] && [ ! -e "$T/env/env-backtick" ] && echo 1 || echo 0)"
	assert_equals "project config not mounted" "0" "$(vols "$out" | grep -c 'pi-jail.conf')"
}

@test "mount edits and workspace drop leave global config intact" {
	# given: globals, mount edits must leave both sections alone
	for edit_case in 'set 1' 'add 2'; do
		read -r mode count <<<"$edit_case"
		# when: editing mounts, then launching the jail
		run project_pj config "$mode" -v /tmp:/mnt/new
		assert_equals "config $mode with globals succeeds" "0" "$status"
		: >"$out"
		run project_pj open foo
		[ "$status" -eq 0 ]
		# then: globals and mount behavior remain
		assert_equals "config $mode preserves globals" "$expected_env" "$(env_args)"
		assert_equals "config $mode retains mount semantics" "$count" "$(vols "$out" | grep -c '/mnt/new')"
	done
	# when: dropping a workspace (jj snapshots can remove the empty bar fixture)
	if [ -d "$T/env/ws/bar" ]; then rmdir "$T/env/ws/bar"; fi
	( cd "$T/env" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" jj workspace add --colocate ws/bar ) \
		>/dev/null 2>&1
	cp "$T/env/pi-jail.conf" "$T/env/original.conf"
	run project_pj drop --force bar
	assert_equals "drop with globals succeeds" "0" "$status"
	: >"$out"
	run project_pj open foo
	[ "$status" -eq 0 ]
	# then: global env and every config byte survive
	assert_equals "drop preserves globals" "$expected_env" "$(env_args)"
	assert_equals "drop preserves all global config" "0" \
		"$(cmp -s "$T/env/original.conf" "$T/env/pi-jail.conf"; echo $?)"
}

@test "invalid global env and path entries fail before Podman with useful diagnostics" {
	# given: bad entries between valid ones
	while IFS='|' read -r section bad diagnostic; do
		printf '[%s]\n' "$section" >"$T/env/pi-jail.conf"
		if [ "$section" = env ]; then
			printf 'VALID=before\n%s\nAFTER=after\n' "$bad" >>"$T/env/pi-jail.conf"
		else
			printf '/valid\n%s\n/after\n' "$bad" >>"$T/env/pi-jail.conf"
		fi
		: >"$out"
		# when: launching; keep stdout/stderr files separate for diagnostic assertions
		status=0
		project_pj open foo >"$T/env/stdout" 2>"$T/env/stderr" || status=$?
		# then: reject before Podman and name section, entry, reason
		assert_equals "[$section] rejects $bad" "1" "$status"
		assert_equals "[$section] $bad never invokes Podman" "0" "$(wc -l <"$out")"
		assert_equals "[$section] diagnostic names section" "1" \
			"$(grep -Fc "[$section]" "$T/env/stderr")"
		assert_equals "[$section] diagnostic names entry" "1" "$(grep -Fc "$bad" "$T/env/stderr")"
		assert_equals "[$section] helpful diagnostic for $bad" "1" \
			"$(grep -Fc "$diagnostic" "$T/env/stderr")"
	done <<'INVALID'
env|NO_EQUALS|assignment
env|1BAD=value|name
env|BAD-NAME=value|name
env|BAD NAME=value|name
env|=value|name
env|PATH=/replacement|[path-prepend]
env|PI_JAIL_PATH_PREPEND=/hijack|reserved
env|[BROKEN|assignment
env|[env]junk|assignment
path-prepend|[BROKEN|absolute
path-prepend|[env]junk|absolute
path-prepend|relative/bin|absolute
path-prepend|~/bin|absolute
path-prepend|$HOME/bin|absolute
path-prepend|/one:/two|colon
path-prepend|/one:|colon
path-prepend|:/two|colon
INVALID
}

@test "missing path section sends empty carrier despite user-wide value" {
	# given: no globals and user-wide carrier with a value
	printf '[volumes]\n/tmp:/mnt/all\n' >"$T/env/pi-jail.conf"
	: >"$out"
	# when: opening the jail
	run project_pj open foo
	[ "$status" -eq 0 ]
	# then: an empty project carrier overrides user env-file
	assert_equals "missing path section sends empty carrier" "--env-file
$T/env/cfg/pi-jail/jail.env
--env
PI_JAIL_PATH_PREPEND=
--env
PI_JAIL_HOME_SEEDED=1" "$(env_args)"
}

@test "section names are ordinary workspace names independent of global config" {
	# given: env and path sections alongside volumes
	printf '[env]\nKEEP=value\n[path-prepend]\n/keep\n[volumes]\n/tmp:/mnt/all\n' >"$T/env/pi-jail.conf"
	cp "$T/env/pi-jail.conf" "$T/env/original.conf"
	for workspace in env path-prepend volumes; do
		# when: creating, filling, opening, debugging and dropping a namesake workspace
		run project_pj new "$workspace"
		assert_equals "new accepts workspace $workspace" "0" "$status"
		run project_pj fill "$workspace"
		assert_equals "fill accepts workspace $workspace" "0" "$status"
		for command in open debug; do
			: >"$out"
			status=0
			project_pj "$command" "$workspace" >"$T/env/stdout" 2>"$T/env/stderr" || status=$?
			# then: project config governs every command and workspace
			assert_equals "$command accepts workspace $workspace" "0" "$status"
			assert_equals "$command $workspace keeps project volumes" "/tmp:/mnt/all" \
				"$(vols "$out" | grep '/mnt/')"
			assert_equals "$command $workspace keeps global env" "KEEP=value" \
				"$(env_args | grep '^KEEP=')"
			assert_equals "$command $workspace keeps global paths" "PI_JAIL_PATH_PREPEND=/keep" \
				"$(env_args | grep '^PI_JAIL_PATH_PREPEND=')"
		done
		run project_pj drop --force "$workspace"
		assert_equals "drop accepts workspace $workspace" "0" "$status"
		assert_equals "drop $workspace leaves config intact" "0" \
			"$(cmp -s "$T/env/original.conf" "$T/env/pi-jail.conf"; echo $?)"
	done
}
