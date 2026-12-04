load ../helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

mk_go_stub() { # mk_go_stub DIR VERSION [GOROOT_TO_REPORT]
	mkdir -p "$1/bin" "$1/pkg" "$1/src"
	cat >"$1/bin/go" <<EOF
#!/bin/sh
case "\$*" in
"env GOROOT") printf '%s\n' "${3:-$1}" ;;
"env GOVERSION") printf '$2\n' ;;
"env GOHOSTOS") printf 'linux\n' ;;
"env GOHOSTARCH") printf 'amd64\n' ;;
esac
EOF
	chmod +x "$1/bin/go"
}

go_single() { # go_single -- runs the go recipe at the project root with one candidate
	( cd "$GOREC" && env HOME="$T/gohome" PATH="$GOREC/bin:$GOROOT_FAKE/bin:$PATH" \
		PI_JAIL_GO_ROOTS="$T/nosuch" "$BATS_TEST_DIRNAME/../../recipes/go.sh" )
}

go_multi() { # go_multi -- runs the go recipe at the project root with multiple candidates
	( cd "$GOREC" && env HOME="$T/gohome" PATH="$GOREC/bin:$GOROOT_FAKE/bin:$PATH" \
		PI_JAIL_GO_ROOTS="$GOROOT_NEW $GOROOT_OLD" "$BATS_TEST_DIRNAME/../../recipes/go.sh" )
}

@test "go recipe discovery, selection, adoption and verification" {
	# given: fake host Go installations and a stubbed pj; real host installs stay out of the menu.
	GOROOT_OLD="$T/goroot-old"
	mk_go_stub "$GOROOT_OLD" go1.98.0
	GOROOT_NEW="$T/goroot-new"
	mk_go_stub "$GOROOT_NEW" go1.99.2
	GOROOT_FAKE="$T/goroot"
	# PATH toolchain is goroot-new reached another way: the recipe must dedupe it.
	mk_go_stub "$GOROOT_FAKE" go1.99.2 "$GOROOT_NEW"
	mkrepo "$T/gorec"
	adopt "$T/gorec"
	GOREC="$T/gorec"
	mkdir -p "$GOREC/bin" "$T/gohome"
	ln -s "$(command -v grep)" "$GOREC/bin/grep"
	mk_pj_stub "$GOREC/bin"

	# when: no toolchain is found anywhere; then: fail and point at the install docs.
	status=0
	( cd "$GOREC" && env HOME="$T/gohome" PATH="$GOREC/bin:$PATH" \
		PI_JAIL_GO_ROOTS="$T/nosuch" "$BATS_TEST_DIRNAME/../../recipes/go.sh" ) \
		</dev/null >"$T/gorec.stdout" 2>&1 || status=$?
	assert_equals "go recipe fails without any go" "1" "$status"
	assert_equals "go recipe no-go failure names go" "1" "$(grep -c 'go' "$T/gorec.stdout")"

	# when: PATH provides one candidate; then: no menu, straight to the write prompt.
	status=0
	go_single </dev/null >"$T/gorec.stdout" 2>&1 || status=$?
	assert_equals "go recipe single candidate needs no selection" "0" "$status"
	assert_equals "go recipe single-candidate prompts before writing" "1" \
		"$(grep -c 'Adopt' "$T/gorec.stdout")"
	assert_equals "go recipe declined exits 0" "0" "$status"
	assert_equals "go recipe declined writes no config" "0" "$(grep -c 'pj config' "$T/gorec.stdout")"

	# when: multiple candidates are found; then: newest is preselected and selection is numbered.
	printf '\ny\n' | go_multi >"$T/gorec.stdout" 2>&1
	assert_equals "go recipe empty selection takes newest" "1" \
		"$(grep -q "pj config called with: config add -v $GOROOT_NEW:/opt/go:ro -p /opt/go/bin "\
"-e GOTOOLCHAIN=local" "$T/gorec.stdout" && echo 1 || echo 0)"
	assert_equals "go recipe menu lists every candidate" "2" \
		"$(grep -c '^ *[0-9]) go' "$T/gorec.stdout")"
	printf '2\ny\n' | go_multi >"$T/gorec.stdout" 2>&1
	assert_equals "go recipe numeric selection adopts the chosen toolchain" "1" \
		"$(grep -q "pj config called with: config add -v $GOROOT_OLD:/opt/go:ro -p /opt/go/bin "\
"-e GOTOOLCHAIN=local" "$T/gorec.stdout" && echo 1 || echo 0)"
	status=0
	go_multi <<<"3" >"$T/gorec.stdout" 2>&1 || status=$?
	assert_equals "go recipe out-of-range selection fails" "1" "$status"
	status=0
	go_multi <<<"x" >"$T/gorec.stdout" 2>&1 || status=$?
	assert_equals "go recipe non-numeric selection fails" "1" "$status"

	# when: already adopted; then: idempotent rerun skips menu and config write.
	printf '[volumes]\n%s:/opt/go:ro\n' "$GOROOT_NEW" >"$GOREC/pi-jail.conf"
	status=0
	go_multi <<<"y" >"$T/gorec.stdout" 2>&1 || status=$?
	assert_equals "go recipe rerun exits 0" "0" "$status"
	assert_equals "go recipe rerun skips config write" "0" "$(grep -c 'pj config' "$T/gorec.stdout")"

	# when: another toolchain is mounted; then: refuse and name pj config.
	printf '[volumes]\n%s:/opt/go:ro\n' "$GOROOT_OLD" >"$GOREC/pi-jail.conf"
	status=0
	go_multi <<<"y" >"$T/gorec.stdout" 2>&1 || status=$?
	assert_equals "go recipe refuses second toolchain at /opt/go" "1" "$status"
	assert_equals "go recipe conflict names pj config" "1" "$(grep -c 'pj config' "$T/gorec.stdout")"

	# when: verification is requested; then: pj exec runs in the requested workspace.
	printf '[volumes]\n%s:/opt/go:ro\n' "$GOROOT_NEW" >"$GOREC/pi-jail.conf"
	( cd "$GOREC" && env HOME="$T/gohome" PATH="$GOREC/bin:$GOROOT_FAKE/bin:$PATH" \
		PI_JAIL_GO_ROOTS="$GOROOT_NEW $GOROOT_OLD" \
		PI_JAIL_VERIFY_WS=ws/foo "$BATS_TEST_DIRNAME/../../recipes/go.sh" ) \
		<<<"" >"$T/gorec.stdout" 2>&1
	assert_equals "go recipe verifies via pj exec" "1" \
		"$(grep -q 'pj exec called with: ws/foo' "$T/gorec.stdout" && echo 1 || echo 0)"

	# when: GOROOT is a version-manager symlink; then: mount the immutable real path.
	ln -s "$GOROOT_FAKE" "$T/go-alias"
	rm -f "$GOREC/pi-jail.conf"
	mkdir -p "$T/aliased-bin"
	cat >"$T/aliased-bin/go" <<EOF
#!/bin/sh
case "\$*" in
"env GOROOT") printf '%s\n' "$T/go-alias" ;;
"env GOVERSION") printf 'go1.99.1\n' ;;
"env GOHOSTOS") printf 'linux\n' ;;
"env GOHOSTARCH") printf 'amd64\n' ;;
esac
EOF
	chmod +x "$T/aliased-bin/go"
	( cd "$GOREC" && env HOME="$T/gohome" PATH="$GOREC/bin:$T/aliased-bin:$PATH" \
		PI_JAIL_GO_ROOTS="$T/nosuch" "$BATS_TEST_DIRNAME/../../recipes/go.sh" ) \
		<<<"y" >"$T/gorec.stdout" 2>&1
	assert_equals "go recipe resolves alias GOROOT to the real path" "1" \
		"$(grep -q "config add -v $GOROOT_FAKE:/opt/go:ro" "$T/gorec.stdout" && echo 1 || echo 0)"
}
