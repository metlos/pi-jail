load ../helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

yl_recipe() { # yl_recipe -- runs the yamllint recipe at the project root
	( cd "$YLREC" && HOME="$YL_HOME" PATH="$YLREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/yamllint.sh" )
}

@test "yamllint recipe prepares, adopts and verifies the shared store" {
	# given: a shared tool store, a stubbed pj, and no host yamllint involvement.
	YL_HOME="$T/ylhome"
	mkdir -p "$YL_HOME"
	YL_STORE="$YL_HOME/.local/share/pi-jail/tools/yamllint"
	mkrepo "$T/ylrec"
	adopt "$T/ylrec"
	YLREC="$T/ylrec"
	mkdir -p "$YLREC/bin"
	cat >"$YLREC/bin/pj" <<EOF
#!/bin/sh
case "\$1" in
prepare)
	printf 'pj prepare called with: %s\n' "\$*"
	# fake a successful install: create the venv launcher the recipe checks
	# (bin/ holds only a jail-absolute symlink, dangling on the host)
	case "\$*" in
	*yamllint*) mkdir -p "$YL_STORE/tools/yamllint/bin" && printf '#!/bin/sh\n' \
		>"$YL_STORE/tools/yamllint/bin/yamllint" && chmod +x "$YL_STORE/tools/yamllint/bin/yamllint" ;;
	esac
	;;
config) printf 'pj config called with: %s\n' "\$*" ;;
exec) printf 'pj exec called with: %s\n' "\$2" ;;
esac
EOF
	chmod +x "$YLREC/bin/pj"

	# when: store is missing and prepare is declined; then: exit cleanly without pj calls.
	status=0
	yl_recipe </dev/null >"$T/ylrec.stdout" 2>&1 || status=$?
	assert_equals "yl recipe prepare-declined exits 0" "0" "$status"
	assert_equals "yl recipe prepare-declined calls nothing" "0" "$(grep -c 'pj ' "$T/ylrec.stdout")"

	# when: prepare is accepted and adoption declined; then: prepare runs but config is untouched.
	status=0
	yl_recipe <<<"y" >"$T/ylrec.stdout" 2>&1 || status=$?
	assert_equals "yl recipe prepares the store" "1" \
		"$(grep -q "pj prepare called with: prepare -v $YL_STORE:/opt/yamllint:z "\
"env UV_PYTHON_INSTALL_DIR=/opt/yamllint/python UV_TOOL_DIR=/opt/yamllint/tools "\
"UV_TOOL_BIN_DIR=/opt/yamllint/bin uv tool install yamllint" \
			"$T/ylrec.stdout" && echo 1 || echo 0)"
	assert_equals "yl recipe prompts before writing" "1" "$(grep -c 'Adopt' "$T/ylrec.stdout")"
	assert_equals "yl recipe adopt-declined writes no config" "0" \
		"$(grep -c 'pj config' "$T/ylrec.stdout")"
	assert_equals "yl recipe adopt-declined exits 0" "0" "$status"

	# when: prepared store is adopted; then: pj config add mounts the read-only store.
	yl_recipe <<<"y" >"$T/ylrec.stdout" 2>&1
	assert_equals "yl recipe accepted calls pj config add" "1" \
		"$(grep -q "pj config called with: config add -v $YL_STORE:/opt/yamllint:ro,z "\
"-p /opt/yamllint/bin" "$T/ylrec.stdout" && echo 1 || echo 0)"

	# when: already adopted; then: rerun skips both prepare and config write.
	printf '[volumes]\n%s:/opt/yamllint:ro,z\n' "$YL_STORE" >"$YLREC/pi-jail.conf"
	status=0
	yl_recipe <<<"y" >"$T/ylrec.stdout" 2>&1 || status=$?
	assert_equals "yl recipe rerun exits 0" "0" "$status"
	assert_equals "yl recipe rerun skips prepare" "0" "$(grep -c 'pj prepare' "$T/ylrec.stdout")"
	assert_equals "yl recipe rerun skips config write" "0" "$(grep -c 'pj config' "$T/ylrec.stdout")"

	# when: verification is requested; then: pj exec runs in the requested workspace.
	( cd "$YLREC" && HOME="$YL_HOME" PATH="$YLREC/bin:$PATH" \
		PI_JAIL_VERIFY_WS=ws/foo "$BATS_TEST_DIRNAME/../../recipes/yamllint.sh" ) \
		<<<"y" >"$T/ylrec.stdout" 2>&1
	assert_equals "yl recipe verifies via pj exec" "1" \
		"$(grep -q 'pj exec called with: ws/foo' "$T/ylrec.stdout" && echo 1 || echo 0)"

	# when: first run uses real pj prepare; then: store source exists before mount validation.
	P="$BATS_TEST_DIRNAME/../../pj"
	mkdir -p "$YLREC/e2e-bin"
	cat >"$YLREC/e2e-bin/podman" <<EOF
#!/bin/sh
mkdir -p "$YL_STORE/tools/yamllint/bin"
printf '#!/bin/sh\n' >"$YL_STORE/tools/yamllint/bin/yamllint"
chmod +x "$YL_STORE/tools/yamllint/bin/yamllint"
EOF
	chmod +x "$YLREC/e2e-bin/podman"
	cat >"$YLREC/e2e-bin/pj" <<EOF
#!/bin/sh
case "\$1" in
prepare) exec "$P" "\$@" ;;
config) printf 'pj config called with: %s\n' "\$*" ;;
exec) printf 'pj exec called with: %s\n' "\$2" ;;
esac
EOF
	chmod +x "$YLREC/e2e-bin/pj"
	rm -rf "$YL_STORE"
	printf '[volumes]\n' >"$YLREC/pi-jail.conf"
	status=0
	( cd "$YLREC" && HOME="$YL_HOME" PATH="$YLREC/e2e-bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/yamllint.sh" ) <<<"y
y" >"$T/ylrec.stdout" 2>&1 || status=$?
	assert_equals "yl recipe e2e passes real prepare validation" "0" "$status"
	assert_equals "yl recipe e2e adopts via config add" "1" \
		"$(grep -c 'pj config called with: config add -v' "$T/ylrec.stdout")"
}
