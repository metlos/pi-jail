load helpers

inj_pj() {
	( cd "$INJ" && XDG_CONFIG_HOME="$INJ/cfg" PATH="$INJ/bin:$PATH" "$P" inject "$@" )
}

exec_pj() {
	( cd "$T/exec" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" \
		"$P" exec "${@}" )
}

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
	P="$BATS_TEST_TMPDIR/pj-installed"
	cp "$BATS_TEST_DIRNAME/../pj" "$BATS_TEST_TMPDIR/pj-installed"
}

@test "pj inject: recipe library dispatch" {
	# given: recipe scripts in the user's recipe dir (~/.config/pi-jail/recipes)
	# when: pj inject runs them or lists them
	# then: recipes are found by name, run at the project root with free args,
	# and --verify <ws> is passed via PI_JAIL_VERIFY_WS
	mkrepo "$T/inj"
	adopt "$T/inj"
	INJ="$T/inj"
	mkdir -p "$INJ/cfg/pi-jail/recipes" "$INJ/bin"
	cat >"$INJ/cfg/pi-jail/recipes/upper.sh" <<'EOF'
#!/bin/sh
printf 'cwd=%s\n' "$(basename "$PWD")"
printf 'verify=%s\n' "${PI_JAIL_VERIFY_WS-unset}"
for a in "$@"; do printf 'arg=%s\n' "$a"; done
printf 'args_done\n'
EOF
	chmod +x "$INJ/cfg/pi-jail/recipes/upper.sh"
	r=$(inj_pj)
	assert_equals "bare inject lists recipe names" "upper" "$r"
	cat >"$INJ/cfg/pi-jail/recipes/notexec.sh" <<'EOF'
#!/bin/sh
true
EOF
	r=$(inj_pj)
	assert_equals "bare inject lists only executable recipes" "upper" "$r"
	r=$(inj_pj notexec 2>&1) && code=0 || code=$?
	assert_equals "inject non-executable recipe fails" "1" "$code"
	assert_equals "inject non-executable names it" "1" "$(printf '%s\n' "$r" | grep -c 'notexec.sh')"
	rm "$INJ/cfg/pi-jail/recipes/notexec.sh"
	r=$(inj_pj upper one two)
	assert_equals "inject runs recipe and passes args" "cwd=inj
verify=unset
arg=one
arg=two
args_done" "$r"
	r=$(inj_pj upper --verify ws/foo extra)
	assert_equals "inject exports PI_JAIL_VERIFY_WS" "cwd=inj
verify=ws/foo
arg=extra
args_done" "$r"
	r=$(inj_pj upper --verify) && code=0 || code=$?
	assert_equals "inject --verify without value is usage error" "2" "$code"
	r=$(inj_pj nope 2>&1) && code=0 || code=$?
	assert_equals "inject unknown recipe fails" "1" "$code"
	assert_equals "inject unknown recipe names it and the dir" "1" \
		"$(printf '%s\n' "$r" | grep -c "nope.*$INJ/cfg/pi-jail/recipes")"

	# given: a recipe is a library, not a one-shot config writer
	# when: inject runs it
	# then: pj stays usable inside (recipes call pj config add themselves)
	cat >"$INJ/cfg/pi-jail/recipes/cfgw.sh" <<EOF
#!/bin/sh
"$P" config add -v "$INJ/src:/mnt/x"
EOF
	chmod +x "$INJ/cfg/pi-jail/recipes/cfgw.sh"
	mkdir -p "$INJ/src" "$INJ/cfg/pi-jail/recipes"
	printf '[volumes]\n/tmp:/mnt/keep\n' >"$INJ/pi-jail.conf"
	run inj_pj cfgw
	assert_equals "recipe can call pj config add" "0" "$status"
	assert_equals "recipe config lands in project pi-jail.conf" \
		"/tmp:/mnt/keep
$INJ/src:/mnt/x" "$(conf "$INJ" volumes)"
}

@test "pj exec: non-interactive jail run" {
	# given: a stubbed podman
	# when: pj exec runs a command in a workspace's jail
	# then: the same mounts as open/debug but no -it flags
	out="$T/exec.out"
	mkproj "$T/exec" "$out"
	exec_pj foo go version >/dev/null 2>&1
	assert_equals "exec runs podman" "1" "$([ -s "$out" ] && echo 1 || echo 0)"
	assert_equals "exec has no -it flags" "0" "$(grep -cE '^-(i|t)+$' "$out")"
	assert_equals "exec runs the given command" "go
version" "$(grep -A2 '^pi-jail:latest$' "$out" | tail -2)"
	run exec_pj
	assert_equals "exec without args is usage error" "2" "$status"
}

@test "open/debug are interactive; exec is not" {
	# given: a stubbed podman
	# when: pj open or pj debug runs
	# then: both pass -it - without a tty, pi and bash exit immediately
	out="$T/tty.out"
	mkproj "$T/tty" "$out"
	for command in open debug; do
		: >"$out"
		( cd "$T/tty" && HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/cfg" PATH="$PWD/bin:$PATH" \
			"$P" "$command" foo ) >/dev/null 2>&1
		assert_equals "$command attaches -it" "1" "$(grep -c '^-it$' "$out")"
	done
}
