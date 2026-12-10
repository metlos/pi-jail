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
}

config_cwd() { # config_cwd DIR ARGS...
	( cd "$1" && "$P" config "${@:2}" )
}

make_cli_project() {
	out="$T/env.out"
	mkproj "$T/env" "$out"
	literal='LITERAL= spaces = "quotes" $HOME $(touch env-payload) `touch env-backtick` '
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

@test "config set replaces volumes without changing globals or comments" {
	# given: existing config with globals and comments inside volumes
	mkrepo "$T/c1"
	adopt "$T/c1"
	mkdir -p "$T/c1/src"
	printf '# top\n[env]\nKEEP=value\n[path-prepend]\n/keep\n\n[volumes]\n# first note\n\n/old:/old\n# last note\n\n' \
		>"$T/c1/pi-jail.conf"
	# when: setting new project volumes
	run config_cwd "$T/c1" set -v "$T/c1/src:/work/x" -v /tmp:/mnt/tmp:z
	# then: other data and formatting survive
	assert_equals "set exit code" "0" "$status"
	assert_equals "set replaces section lines" \
		"$T/c1/src:/work/x
/tmp:/mnt/tmp:z" "$(config_cwd "$T/c1")"
	assert_equals "set preserves env section" "KEEP=value" "$(conf "$T/c1" env)"
	assert_equals "set preserves path section" "/keep" "$(conf "$T/c1" path-prepend)"
	assert_equals "set preserves comments including inside volumes" "# top
# first note
# last note" "$(grep '^#' "$T/c1/pi-jail.conf")"
	assert_equals "set preserves blank lines including inside volumes" "3" "$(grep -cx '' "$T/c1/pi-jail.conf")"
}

@test "config set and add create and extend volumes in a new file" {
	# given: adopted repo with no config
	mkrepo "$T/c2"
	adopt "$T/c2"
	mkdir -p "$T/c2/a" "$T/c2/c"
	# when: setting, then adding a source
	run config_cwd "$T/c2" set -v "$T/c2/a:/b"
	# then: section is created and additions preserve order
	assert_equals "set exit code (new file)" "0" "$status"
	assert_equals "set creates section" "$T/c2/a:/b" "$(conf "$T/c2" volumes)"
	run config_cwd "$T/c2" add -v "$T/c2/c:/d"
	assert_equals "add exit code" "0" "$status"
	assert_equals "add appends" "$T/c2/a:/b
$T/c2/c:/d" "$(conf "$T/c2" volumes)"
}

@test "config set and add create and extend hosts in a new file" {
	# given: adopted repo with no config
	mkrepo "$T/h1"
	adopt "$T/h1"
	# when: setting, then adding a host mapping
	run config_cwd "$T/h1" set -H a.b:1.2.3.4
	# then: section is created and additions preserve order
	assert_equals "set exit code (hosts)" "0" "$status"
	assert_equals "set creates hosts section" "a.b:1.2.3.4" "$(conf "$T/h1" hosts)"
	run config_cwd "$T/h1" add -H c.d:host.containers.internal
	assert_equals "add exit code (hosts)" "0" "$status"
	assert_equals "add appends hosts entry" "a.b:1.2.3.4
c.d:host.containers.internal" "$(conf "$T/h1" hosts)"
}

@test "config edits consolidate repeated volume headers without multiplying mounts" {
	# given: repeated headers around global sections
	while IFS='|' read -r mode first second; do
		R="$T/repeated-$mode"
		mkrepo "$R"
		adopt "$R"
		printf '[volumes]\n/tmp:/mnt/first\n# first note\n\n[env]\nKEEP=value\n' >"$R/pi-jail.conf"
		printf '[volumes]\n/tmp:/mnt/second\n# second note\n\n[path-prepend]\n/keep\n' >>"$R/pi-jail.conf"
		# when: replacing or appending, then appending again
		run config_cwd "$R" "$mode" -v /tmp:/mnt/new
		# then: one ordered list, one header, unchanged globals and comments
		assert_equals "$mode repeated volume sections succeeds" "0" "$status"
		expected="${first:+$first$'\n'}${second:+$second$'\n'}/tmp:/mnt/new"
		assert_equals "$mode repeated sections print exact ordered list once" "$expected" "$(config_cwd "$R")"
		assert_equals "$mode repeated sections emit one header" "1" "$(grep -cxF '[volumes]' "$R/pi-jail.conf")"
		assert_equals "$mode repeated sections preserve globals and comments" "[volumes]
$expected
# first note

[env]
KEEP=value
# second note

[path-prepend]
/keep" "$(<"$R/pi-jail.conf")"
		run config_cwd "$R" add -v /tmp:/mnt/after
		assert_equals "$mode repeated sections roundtrip add succeeds" "0" "$status"
		assert_equals "$mode repeated sections roundtrip does not multiply mounts" "$expected
/tmp:/mnt/after" "$(config_cwd "$R")"
	done <<'REPEATED'
set||
add|/tmp:/mnt/first|/tmp:/mnt/second
REPEATED
}

@test "config add creates missing volumes section and keeps other sections" {
	# given: global config without volumes
	mkrepo "$T/c3"
	adopt "$T/c3"
	mkdir -p "$T/c3/three"
	printf '# keep\n[env]\nKEEP=value\n[path-prepend]\n/keep\n' >"$T/c3/pi-jail.conf"
	# when: adding a volume
	run config_cwd "$T/c3" add -v "$T/c3/three:/4"
	# then: globals remain intact
	[ "$status" -eq 0 ]
	assert_equals "add creates section" "$T/c3/three:/4" "$(conf "$T/c3" volumes)"
	assert_equals "add keeps env section" "KEEP=value" "$(conf "$T/c3" env)"
	assert_equals "add keeps path section" "/keep" "$(conf "$T/c3" path-prepend)"
	assert_equals "add keeps comments" "1" "$(grep -c '^# keep' "$T/c3/pi-jail.conf")"
}

@test "bare config prints only project volumes and reports missing section" {
	# given: project with volumes
	mkrepo "$T/c2"
	adopt "$T/c2"
	printf '[volumes]\n%s/a:/b\n%s/c:/d\n' "$T/c2" "$T/c2" >"$T/c2/pi-jail.conf"
	# when: printing config from project root
	run config_cwd "$T/c2"
	# then: printed lines match volumes
	assert_equals "print exit code" "0" "$status"
	assert_equals "print lists lines" "$T/c2/a:/b
$T/c2/c:/d" "$output"
	# given: project with no volumes section
	mkrepo "$T/c3"
	adopt "$T/c3"
	printf '[env]\nKEEP=value\n' >"$T/c3/pi-jail.conf"
	run config_cwd "$T/c3"
	assert_equals "print missing section exit code" "1" "$status"
	assert_equals "print missing section explains project volumes" "1" \
		"$(printf '%s\n' "$output" | grep -c 'no project volumes')"
}

@test "config write rejects missing source before creating config" {
	# given: adopted repo without a config
	mkrepo "$T/c4"
	adopt "$T/c4"
	# when: source does not exist; keep stdout and stderr separate
	status=0
	( cd "$T/c4" && "$P" config set -v "$T/c4/no:/mnt" ) >"$T/c4/stdout" 2>"$T/c4/stderr" || status=$?
	# then: useful diagnostic, no config
	assert_equals "write rejects missing src" "1" "$status"
	assert_equals "write missing src names section and path" "1" \
		"$(grep -Fc "pi-jail.conf [volumes]: no such host path: $T/c4/no" "$T/c4/stderr")"
	assert_equals "invalid write creates no config" "0" "$([ -e "$T/c4/pi-jail.conf" ] && echo 1 || echo 0)"
}

@test "config set and add without entries preserve existing bytes" {
	# given: existing project config
	mkrepo "$T/c2"
	adopt "$T/c2"
	printf '[volumes]\n%s/a:/b\n%s/c:/d\n' "$T/c2" "$T/c2" >"$T/c2/pi-jail.conf"
	cp "$T/c2/pi-jail.conf" "$T/c2/original.conf"
	# when: either mutation has no entries
	for mode in set add; do
		run config_cwd "$T/c2" "$mode"
		# then: usage error without mutation
		assert_equals "config $mode needs entries" "2" "$status"
		assert_equals "config $mode without entries leaves config intact" "0" \
			"$(cmp -s "$T/c2/original.conf" "$T/c2/pi-jail.conf"; echo $?)"
	done
}

@test "config env and path flags retain literal order across open and debug" {
	# given: adopted project with user-wide env-file entries
	make_cli_project
	# when: setting and adding literal env and path values
	run project_pj config set --env "$literal" -e EMPTY= -e EQUALS=a=b=c -e DUP=first
	# then: no volume section is needed; duplicate env values stay ordered
	assert_equals "env-only set creates config without volumes" "0" "$status"
	assert_equals "env-only set preserves literal entries" "$literal
EMPTY=
EQUALS=a=b=c
DUP=first" "$(conf "$T/env" env)"
	run project_pj config add -e DUP=last --env AFTER=value
	assert_equals "env-only add succeeds" "0" "$status"
	assert_equals "env-only add keeps duplicate order" "$literal
EMPTY=
EQUALS=a=b=c
DUP=first
DUP=last
AFTER=value" "$(conf "$T/env" env)"
	run project_pj config
	assert_equals "bare config still prints volumes only" "1" "$status"
	run project_pj config set -p '/container/not-on-host:/container/with spaces' --path /last
	assert_equals "path-only set needs no host directories or volumes" "0" "$status"
	run project_pj config add --path /added:/final -p /tail
	assert_equals "path-only add succeeds" "0" "$status"
	assert_equals "path flags split and append in order" "/container/not-on-host
/container/with spaces
/last
/added
/final
/tail" "$(conf "$T/env" path-prepend)"
	for command in open debug; do
		: >"$out"
		run project_pj "$command" foo
		assert_equals "$command CLI-created config succeeds" "0" "$status"
		assert_equals "$command CLI-created env order and final carrier" "--env-file
$T/env/cfg/pi-jail/jail.env
--env
$literal
--env
EMPTY=
--env
EQUALS=a=b=c
--env
DUP=first
--env
DUP=last
--env
AFTER=value
--env
PI_JAIL_PATH_PREPEND=/container/not-on-host:/container/with spaces:/last:/added:/final:/tail
--env
PI_JAIL_HOME_SEEDED=1" "$(env_args)"
	done
	assert_equals "CLI payloads never execute" "1" \
		"$([ ! -e "$T/env/env-payload" ] && [ ! -e "$T/env/env-backtick" ] && echo 1 || echo 0)"
}

@test "config env set preserves untouched CRLF sections byte for byte" {
	# given: config with mixed line endings and missing final newline
	make_cli_project
	printf '# top\r\n[volumes]\r\n/tmp:/mnt/keep\r\n\r\n[env]\nOLD=value\n[path-prepend]\r\n/keep' \
		>"$T/env/pi-jail.conf"
	printf '# top\r\n[volumes]\r\n/tmp:/mnt/keep\r\n\r\n[env]\nNEW=value\n[path-prepend]\r\n/keep' \
		>"$T/env/expected.conf"
	# when: replacing env entries
	run project_pj config set -e NEW=value
	# then: untouched bytes are identical
	assert_equals "env set succeeds with untouched CRLF sections" "0" "$status"
	assert_equals "env set leaves untouched bytes exact" "0" \
		"$(cmp -s "$T/env/expected.conf" "$T/env/pi-jail.conf"; echo $?)"
}

@test "mixed config flags consolidate repeated sections and roundtrip" {
	make_cli_project
	# given: repeated env and path sections around volumes
	while IFS='|' read -r mode old_env old_paths old_volumes; do
		printf -v old_env '%b' "$old_env"
		printf -v old_paths '%b' "$old_paths"
		printf -v old_volumes '%b' "$old_volumes"
		printf '# top\n[env]\nOLD=first\n# env note\n\n[volumes]\n/tmp:/mnt/old\n' >"$T/env/pi-jail.conf"
		printf '[path-prepend]\n/old\n[env]\nOLD=last\n# repeat note\n[path-prepend]\n/second\n' \
			>>"$T/env/pi-jail.conf"
		# when: mixing set/add short and long flags
		run project_pj config "$mode" -p /one:/two -e A=first --volume /tmp:/mnt/new \
			--env A=last --path /three -v /tmp:/mnt/final -H api.test:1.2.3.4
		# then: entries consolidate once and retain their order
		assert_equals "mixed $mode accepts repeated short and long flags" "0" "$status"
		assert_equals "mixed $mode consolidates sections, preserves comments, orders lists" "# top
[env]
${old_env}A=first
A=last
# env note

[volumes]
${old_volumes}/tmp:/mnt/new
/tmp:/mnt/final
[path-prepend]
${old_paths}/one
/two
/three
# repeat note

[hosts]
api.test:1.2.3.4" "$(<"$T/env/pi-jail.conf")"
		run project_pj config add -e A=after -p /after --host e.f:9.9.9.9
		[ "$status" -eq 0 ]
		assert_equals "mixed $mode roundtrip env does not multiply entries" "${old_env}A=first
A=last
A=after" "$(conf "$T/env" env | grep -vE '^(#|$)')"
		assert_equals "mixed $mode roundtrip hosts does not drop entries" "api.test:1.2.3.4
e.f:9.9.9.9" "$(conf "$T/env" hosts)"
	done <<'MIXED'
set|||
add|OLD=first\nOLD=last\n|/old\n/second\n|/tmp:/mnt/old\n
MIXED
}

@test "config path updates preserve unknown sections and remaining bytes" {
	# given: unknown empty header, CRLF and unterminated last line
	make_cli_project
	printf '[path-prepend]\n/old\n# path note\n[env]\r\nKEEP=value\r\n[]\r\n# unknown\r\n' \
		>"$T/env/pi-jail.conf"
	printf '[volumes]\r\n/tmp:/mnt/keep' >>"$T/env/pi-jail.conf"
	# when: setting and appending paths; keep stderr separate
	status=0
	project_pj config set -p /new >"$T/env/stdout" 2>"$T/env/stderr" || status=$?
	# then: no errors, untouched data exact
	assert_equals "path set with empty unknown header succeeds" "0" "$status"
	assert_equals "path set with empty unknown header emits no errors" "" "$(<"$T/env/stderr")"
	run project_pj config add --path /next
	assert_equals "path add with untouched sections succeeds" "0" "$status"
	printf '[path-prepend]\n/new\n/next\n# path note\n[env]\r\nKEEP=value\r\n[]\r\n# unknown\r\n' \
		>"$T/env/expected.conf"
	printf '[volumes]\r\n/tmp:/mnt/keep' >>"$T/env/expected.conf"
	assert_equals "path set/add leaves other sections byte exact" "0" \
		"$(cmp -s "$T/env/expected.conf" "$T/env/pi-jail.conf"; echo $?)"
}

@test "invalid CLI entries and usage errors never partly commit mixed changes" {
	# given: valid config from which to detect any mutation
	make_cli_project
	printf '[path-prepend]\n/new\n/next\n# path note\n[env]\r\nKEEP=value\r\n[]\r\n# unknown\r\n' \
		>"$T/env/pi-jail.conf"
	printf '[volumes]\r\n/tmp:/mnt/keep' >>"$T/env/pi-jail.conf"
	# when: late bad entries, CR/newlines or invalid syntax follow valid flags
	for mode in set add; do
		while IFS='|' read -r flag bad; do
			cp "$T/env/pi-jail.conf" "$T/env/before.conf"
			run project_pj config "$mode" -v /tmp:/mnt/valid -e VALID=value -p /valid "$flag" "$bad"
			# then: reject without touching any section
			assert_equals "mixed $mode rejects $flag $bad" "1" "$status"
			assert_equals "invalid $mode $flag $bad leaves all bytes intact" "0" \
				"$(cmp -s "$T/env/before.conf" "$T/env/pi-jail.conf"; echo $?)"
		done <<'INVALID_CLI'
-e|NO_EQUALS
-e|1BAD=value
-e|BAD-NAME=value
-e|BAD NAME=value
-e|=value
-e|PATH=/replacement
-e|PI_JAIL_PATH_PREPEND=/hijack
-p|
-p|relative/bin
-p|~/bin
-p|$HOME/bin
-p|/one:
-p|:/two
-p|/one::/two
-p|/one:relative
-v|/no-such-pj-host-directory:/mnt
-H|nocolon
-H|:1.2.3.4
-H|a.b:
INVALID_CLI
		for flag in -v --volume -e --env -p --path -H --host; do
			for bad in $'A=x\n[volumes]\n/tmp:/injected' $'/valid\r\n[env]\nA=injected' $'/valid\r'; do
				run project_pj config "$mode" -v /tmp:/mnt/valid -e VALID=value -p /valid "$flag" "$bad"
				assert_equals "$mode $flag rejects CR/newline before serialization/splitting" "1" "$status"
				assert_equals "$mode $flag CR/newline keeps config intact" "0" \
					"$(cmp -s "$T/env/before.conf" "$T/env/pi-jail.conf"; echo $?)"
			done
			run project_pj config "$mode" -e VALID=value "$flag"
			assert_equals "$mode $flag missing value is usage error" "2" "$status"
			run project_pj config "$mode" "$flag" --env VALID=value
			assert_equals "$mode $flag missing value before next flag is usage error" "2" "$status"
		done
		for flag in --unknown bare; do
			run project_pj config "$mode" -e VALID=value "$flag"
			assert_equals "$mode rejects unknown argument $flag" "2" "$status"
		done
		assert_equals "$mode usage errors keep config intact" "0" \
			"$(cmp -s "$T/env/before.conf" "$T/env/pi-jail.conf"; echo $?)"
	done
}

@test "config add rejects invalid retained entries without mutation" {
	make_cli_project
	# given: invalid existing entry in each selected section
	while IFS='|' read -r section bad; do
		printf '[%s]\n%s\n' "$section" "$bad" >"$T/env/pi-jail.conf"
		cp "$T/env/pi-jail.conf" "$T/env/before.conf"
		# when: adding valid entries to all four sections
		run project_pj config add -v /tmp:/mnt/valid -e VALID=value -p /valid -H a.b:1.2.3.4
		# then: invalid retained entry blocks any update
		assert_equals "add rejects retained invalid $section" "1" "$status"
		assert_equals "add retains invalid $section without mutation" "0" \
			"$(cmp -s "$T/env/before.conf" "$T/env/pi-jail.conf"; echo $?)"
	done <<'INVALID_RETAINED'
env|BAD-NAME=value
path-prepend|relative
volumes|/no-such-pj-host-directory:/mnt
hosts|badnocolon
INVALID_RETAINED
}

@test "mixed config updates make one final rename and survive rename failures" {
	# given: intercepted mv which logs attempts and optionally fails
	make_cli_project
	real_mv=$(command -v mv)
	printf '#!/bin/sh\nprintf "rename\\n" >>"$MV_LOG"\n[ "${FAIL_MV:-0}" = 0 ] || exit 1\nexec "%s" "$@"\n' \
		"$real_mv" >"$T/env/bin/mv"
	chmod +x "$T/env/bin/mv"
	export MV_LOG="$T/env/mv.log"
	: >"$MV_LOG"
	# when: creating a mixed config
	run project_pj config set -v /tmp:/mnt/valid -e VALID=value -p /valid
	# then: one rename replaces all sections
	assert_equals "mixed update succeeds through rename stub" "0" "$status"
	assert_equals "mixed update performs one final rename" "1" "$(wc -l <"$MV_LOG")"
	cp "$T/env/pi-jail.conf" "$T/env/before.conf"
	# when: rename fails for an existing config
	export FAIL_MV=1
	run project_pj config set -v /tmp:/mnt/new -e NEW=value -p /new
	# then: original bytes remain
	assert_equals "rename failure fails mixed update" "1" "$status"
	assert_equals "rename failure preserves config bytes" "0" \
		"$(cmp -s "$T/env/before.conf" "$T/env/pi-jail.conf"; echo $?)"
	rm "$T/env/pi-jail.conf"
	run project_pj config add -v /tmp:/mnt/new -e NEW=value -p /new
	assert_equals "new config rename failure fails mixed update" "1" "$status"
	assert_equals "failed mixed creation leaves no config or temp" "" \
		"$(printf '%s\n' "$T/env"/{pi-jail.conf,.pi-jail.conf.tmp*} | while IFS= read -r f; do
			[ ! -e "$f" ] || printf '%s\n' "$f"
		done)"
	rm "$T/env/bin/mv"
	unset MV_LOG FAIL_MV
}

@test "mixed config updates survive real write errors without partial replacements" {
	# given: mktemp stub pointing writes at /dev/full
	make_cli_project
	printf '#!/bin/sh\nln -s /dev/full .pi-jail.conf.tmp.full\nprintf ".pi-jail.conf.tmp.full\\n"\n' \
		>"$T/env/bin/mktemp"
	chmod +x "$T/env/bin/mktemp"
	printf '[env]\nKEEP=value\n' >"$T/env/pi-jail.conf"
	cp "$T/env/pi-jail.conf" "$T/env/before.conf"
	# when: writing over an existing config fails
	run project_pj config set -v /tmp:/mnt/new -e NEW=value -p /new
	# then: no partial replacement or leftover temp
	assert_equals "existing config write failure fails mixed update" "1" "$status"
	assert_equals "existing config write failure cleans temp" "0" \
		"$([ -L "$T/env/.pi-jail.conf.tmp.full" ] && echo 1 || echo 0)"
	assert_equals "write failure preserves existing config bytes" "0" \
		"$(cmp -s "$T/env/before.conf" "$T/env/pi-jail.conf"; echo $?)"
	rm "$T/env/pi-jail.conf"
	run project_pj config set -v /tmp:/mnt/new -e NEW=value -p /new
	assert_equals "new config write failure fails mixed update" "1" "$status"
	assert_equals "new config write failure cleans temp" "0" \
		"$([ -L "$T/env/.pi-jail.conf.tmp.full" ] && echo 1 || echo 0)"
	assert_equals "write failure creates no config" "0" "$([ -e "$T/env/pi-jail.conf" ] && echo 1 || echo 0)"
	rm "$T/env/bin/mktemp"
}

@test "pj help lists every config update flag" {
	# given: installed pj copy
	# when: requesting help
	for flag in '-v' '--volume' '-e' '--env' '-p' '--path' '-H' '--host'; do
		"$P" >"$T/help.out" 2>&1 || :
		# then: each flag is documented
		assert_equals "help lists $flag" "1" "$(grep -qF -- "$flag" "$T/help.out" && echo 1 || echo 0)"
	done
}
