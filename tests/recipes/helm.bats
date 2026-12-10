load ../helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

helm_recipe() { # helm_recipe -- runs the helm recipe at the project root
	( cd "$HELMREC" && PATH="$HELMREC/bin:$(dirname "$HELM_BIN"):$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/helm.sh" )
}

@test "helm recipe discovery, adoption and verification" {
	# given: fake host helm, a static-binary file stub, and a stubbed pj.
	HELM_BIN="$T/helm"
	cat >"$HELM_BIN" <<EOF
#!/bin/sh
[ "\$*" = "version --short" ] && printf 'v3.19.4+abcdef\n'
EOF
	chmod +x "$HELM_BIN"
	mkrepo "$T/helmrec"
	adopt "$T/helmrec"
	HELMREC="$T/helmrec"
	mkdir -p "$HELMREC/bin"
	ln -s "$(command -v grep)" "$HELMREC/bin/grep"
	cat >"$HELMREC/bin/file" <<EOF
#!/bin/sh
# fake binaries are scripts; report them as static so the recipe accepts them
printf 'ELF 64-bit LSB executable, statically linked\n'
EOF
	chmod +x "$HELMREC/bin/file"
	mk_pj_stub "$HELMREC/bin"

	# when: no host helm is on PATH; then: fail and name the tool + install docs.
	status=0
	( cd "$HELMREC" && PATH="$HELMREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/helm.sh" ) \
		</dev/null >"$T/helmrec.stdout" 2>&1 || status=$?
	assert_equals "helm recipe fails without host tool" "1" "$status"
	assert_equals "helm recipe failure names the tool" "1" "$(grep -c 'helm' "$T/helmrec.stdout")"

	# when: adoption is declined; then: prompt without writing config.
	status=0
	helm_recipe </dev/null >"$T/helmrec.stdout" 2>&1 || status=$?
	assert_equals "helm recipe prompts before writing" "1" "$(grep -c 'Adopt' "$T/helmrec.stdout")"
	assert_equals "helm recipe declined writes no config" "0" "$(grep -c 'pj config' "$T/helmrec.stdout")"
	assert_equals "helm recipe declined exits 0" "0" "$status"
	helm_recipe <<<"y" >"$T/helmrec.stdout" 2>&1
	assert_equals "helm recipe accepted calls pj config add" "1" \
		"$(grep -q "pj config called with: config add -v "\
"$HELM_BIN:/opt/helm/helm:ro,z -p /opt/helm" \
			"$T/helmrec.stdout" && echo 1 || echo 0)"

	# when: already adopted; then: rerun succeeds without writing config again.
	printf '[volumes]\n%s:/opt/helm/helm:ro,z\n' "$HELM_BIN" >"$HELMREC/pi-jail.conf"
	status=0
	helm_recipe <<<"y" >"$T/helmrec.stdout" 2>&1 || status=$?
	assert_equals "helm recipe rerun exits 0" "0" "$status"
	assert_equals "helm recipe rerun skips config write" "0" "$(grep -c 'pj config' "$T/helmrec.stdout")"

	# when: verification is requested; then: pj exec runs in the requested workspace.
	( cd "$HELMREC" && PATH="$HELMREC/bin:$(dirname "$HELM_BIN"):$PATH" \
		PI_JAIL_VERIFY_WS=ws/foo "$BATS_TEST_DIRNAME/../../recipes/helm.sh" ) \
		<<<"y" >"$T/helmrec.stdout" 2>&1
	assert_equals "helm recipe verifies via pj exec" "1" \
		"$(grep -q 'pj exec called with: ws/foo' "$T/helmrec.stdout" && echo 1 || echo 0)"

	# when: binary is symlinked; then: adopt the real binary, not the alias.
	rm "$HELMREC/pi-jail.conf"
	mkdir -p "$T/helm-alias-bin"
	ln -s "$HELM_BIN" "$T/helm-alias-bin/helm"
	( cd "$HELMREC" && PATH="$HELMREC/bin:$T/helm-alias-bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/helm.sh" ) \
		<<<"y" >"$T/helmrec.stdout" 2>&1
	assert_equals "helm recipe resolves symlink to real binary" "1" \
		"$(grep -q "config add -v $HELM_BIN:/opt/helm/helm:ro,z" \
			"$T/helmrec.stdout" && echo 1 || echo 0)"

	# when: binary is dynamically linked; then: refuse and name that binary.
	mkdir -p "$T/helm-dyn-tool" "$T/helm-dyn-bin"
	cat >"$T/helm-dyn-tool/helm" <<'EOF'
#!/bin/sh
printf 'v3.19.4+abcdef\n'
EOF
	chmod +x "$T/helm-dyn-tool/helm"
	printf 'ELF 64-bit LSB executable, dynamically linked' >"$T/helm-dyn-file"
	cat >"$T/helm-dyn-bin/file" <<EOF
#!/bin/sh
[ "\$2" = "$T/helm-dyn-tool/helm" ] && cat "$T/helm-dyn-file" && exit 0
exit 1
EOF
	chmod +x "$T/helm-dyn-bin/file"
	status=0
	( cd "$HELMREC" && PATH="$T/helm-dyn-bin:$HELMREC/bin:$T/helm-dyn-tool:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/helm.sh" ) \
		<<<"y" >"$T/helmrec.stdout" 2>&1 || status=$?
	assert_equals "helm recipe refuses dynamic binary" "1" "$status"
	assert_equals "helm recipe dynamic failure names the binary" "1" \
		"$(grep -q "$T/helm-dyn-tool/helm" "$T/helmrec.stdout" && echo 1 || echo 0)"
}
