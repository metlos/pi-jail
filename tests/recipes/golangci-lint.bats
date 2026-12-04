load ../helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

gl_recipe() { # gl_recipe -- runs the golangci-lint recipe at the project root
	( cd "$GLREC" && PATH="$GLREC/bin:$(dirname "$GL_BIN"):$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/golangci-lint.sh" )
}

@test "golangci-lint recipe discovery, adoption and verification" {
	# given: fake host golangci-lint, a static-binary file stub, and a stubbed pj.
	GL_BIN="$T/golangci-lint"
	cat >"$GL_BIN" <<EOF
#!/bin/sh
[ "\$*" = "version --short" ] && printf '2.9.9\n'
EOF
	chmod +x "$GL_BIN"
	GOROOT_FAKE="$T/goroot"
	mkdir -p "$GOROOT_FAKE"
	mkrepo "$T/glrec"
	adopt "$T/glrec"
	GLREC="$T/glrec"
	mkdir -p "$GLREC/bin"
	ln -s "$(command -v grep)" "$GLREC/bin/grep"
	cat >"$GLREC/bin/file" <<EOF
#!/bin/sh
# fake binaries are scripts; report them as static so the recipe accepts them
printf 'ELF 64-bit LSB executable, statically linked\n'
EOF
	chmod +x "$GLREC/bin/file"
	mk_pj_stub "$GLREC/bin"

	# when: no host binary is on PATH; then: fail and point at the install docs.
	status=0
	( cd "$GLREC" && PATH="$GLREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/golangci-lint.sh" ) \
		</dev/null >"$T/glrec.stdout" 2>&1 || status=$?
	assert_equals "gl recipe fails without host tool" "1" "$status"
	assert_equals "gl recipe failure names the tool" "1" "$(grep -c 'golangci-lint' "$T/glrec.stdout")"

	# when: Go is not adopted yet; then: refuse and name its prerequisite recipe.
	status=0
	PATH="$GLREC/bin:$(dirname "$GL_BIN"):$PATH" gl_recipe \
		</dev/null >"$T/glrec.stdout" 2>&1 || status=$?
	assert_equals "gl recipe requires go adoption" "1" "$status"
	assert_equals "gl recipe names the go recipe" "1" "$(grep -c 'pj inject go' "$T/glrec.stdout")"

	# when: Go is adopted but adoption is declined; then: prompt without writing config.
	printf '[volumes]\n%s:/opt/go:ro\n' "$GOROOT_FAKE" >"$GLREC/pi-jail.conf"
	status=0
	gl_recipe </dev/null >"$T/glrec.stdout" 2>&1 || status=$?
	assert_equals "gl recipe prompts before writing" "1" "$(grep -c 'Adopt' "$T/glrec.stdout")"
	assert_equals "gl recipe declined writes no config" "0" "$(grep -c 'pj config' "$T/glrec.stdout")"
	assert_equals "gl recipe declined exits 0" "0" "$status"
	gl_recipe <<<"y" >"$T/glrec.stdout" 2>&1
	assert_equals "gl recipe accepted calls pj config add" "1" \
		"$(grep -q "pj config called with: config add -v "\
"$GL_BIN:/opt/golangci-lint/golangci-lint:ro,z -p /opt/golangci-lint" \
			"$T/glrec.stdout" && echo 1 || echo 0)"

	# when: already adopted; then: rerun succeeds without writing config again.
	printf '[volumes]\n%s:/opt/go:ro\n%s:/opt/golangci-lint/golangci-lint:ro,z\n' \
		"$GOROOT_FAKE" "$GL_BIN" >"$GLREC/pi-jail.conf"
	status=0
	gl_recipe <<<"y" >"$T/glrec.stdout" 2>&1 || status=$?
	assert_equals "gl recipe rerun exits 0" "0" "$status"
	assert_equals "gl recipe rerun skips config write" "0" "$(grep -c 'pj config' "$T/glrec.stdout")"

	# when: verification is requested; then: pj exec runs in the requested workspace.
	( cd "$GLREC" && PATH="$GLREC/bin:$(dirname "$GL_BIN"):$PATH" \
		PI_JAIL_VERIFY_WS=ws/foo "$BATS_TEST_DIRNAME/../../recipes/golangci-lint.sh" ) \
		<<<"y" >"$T/glrec.stdout" 2>&1
	assert_equals "gl recipe verifies via pj exec" "1" \
		"$(grep -q 'pj exec called with: ws/foo' "$T/glrec.stdout" && echo 1 || echo 0)"

	# when: binary is symlinked; then: adopt the real binary, not the alias.
	printf '[volumes]\n%s:/opt/go:ro\n' "$GOROOT_FAKE" >"$GLREC/pi-jail.conf"
	mkdir -p "$T/gl-alias-bin"
	ln -s "$GL_BIN" "$T/gl-alias-bin/golangci-lint"
	( cd "$GLREC" && PATH="$GLREC/bin:$T/gl-alias-bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/golangci-lint.sh" ) \
		<<<"y" >"$T/glrec.stdout" 2>&1
	assert_equals "gl recipe resolves symlink to real binary" "1" \
		"$(grep -q "config add -v $GL_BIN:/opt/golangci-lint/golangci-lint:ro,z" \
			"$T/glrec.stdout" && echo 1 || echo 0)"

	# when: alias resolves to a mutable version path; then: refuse and name that path.
	mkdir -p "$T/gl-mutable/current/bin"
	GL_MUTABLE="$T/gl-mutable/current/bin/golangci-lint"
	cp "$GL_BIN" "$GL_MUTABLE"
	chmod +x "$GL_MUTABLE"
	mkdir -p "$T/gl-mutable-bin"
	ln -s "$GL_MUTABLE" "$T/gl-mutable-bin/golangci-lint"
	status=0
	( cd "$GLREC" && PATH="$GLREC/bin:$T/gl-mutable-bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/golangci-lint.sh" ) \
		<<<"y" >"$T/glrec.stdout" 2>&1 || status=$?
	assert_equals "gl recipe refuses mutable alias" "1" "$status"
	assert_equals "gl recipe mutable failure names the path" "1" \
		"$(grep -q "$GL_MUTABLE" "$T/glrec.stdout" && echo 1 || echo 0)"

	# when: binary is dynamically linked; then: refuse and name that binary.
	mkdir -p "$T/gl-dyn-tool" "$T/gl-dyn-bin"
	cat >"$T/gl-dyn-tool/golangci-lint" <<'EOF'
#!/bin/sh
printf '2.9.9\n'
EOF
	chmod +x "$T/gl-dyn-tool/golangci-lint"
	printf 'ELF 64-bit LSB executable, dynamically linked' >"$T/gl-dyn-file"
	cat >"$T/gl-dyn-bin/file" <<EOF
#!/bin/sh
[ "\$2" = "$T/gl-dyn-tool/golangci-lint" ] && cat "$T/gl-dyn-file" && exit 0
exit 1
EOF
	chmod +x "$T/gl-dyn-bin/file"
	status=0
	( cd "$GLREC" && PATH="$T/gl-dyn-bin:$GLREC/bin:$T/gl-dyn-tool:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/golangci-lint.sh" ) \
		<<<"y" >"$T/glrec.stdout" 2>&1 || status=$?
	assert_equals "gl recipe refuses dynamic binary" "1" "$status"
	assert_equals "gl recipe dynamic failure names the binary" "1" \
		"$(grep -q "$T/gl-dyn-tool/golangci-lint" "$T/glrec.stdout" && echo 1 || echo 0)"
}
