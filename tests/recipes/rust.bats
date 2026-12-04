load ../helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

# A fake rustup-managed host install: RUSTUP_HOME with two toolchains and a
# CARGO_HOME whose bin carries the rustup shims. The rustup stub understands
# only real rustup subcommands (toolchain list, which); the rustc shim is a
# separate binary next to it, like a real rustup install.
mk_rustup_stub() { # mk_rustup_stub RUSTUP CARGO
	mkdir -p "$1/toolchains/stable-x86_64-unknown-linux-gnu/bin" \
		"$1/toolchains/nightly-x86_64-unknown-linux-gnu/bin" \
		"$2/bin" "$2/registry"
	for tc in stable nightly; do
		cat >"$1/toolchains/$tc-x86_64-unknown-linux-gnu/bin/rustc" <<'EOF'
#!/bin/sh
[ "$1" = --version ] && printf 'rustc 1.99.0\n'
exit 0
EOF
		chmod +x "$1/toolchains/$tc-x86_64-unknown-linux-gnu/bin/rustc"
	done
	cat >"$2/bin/rustup" <<EOF
#!/bin/sh
case "\$1 \$2" in
"toolchain list")
	printf 'stable-x86_64-unknown-linux-gnu (default)\n'
	printf 'nightly-x86_64-unknown-linux-gnu\n'
	;;
"which rustc")
	printf '%s/toolchains/stable-x86_64-unknown-linux-gnu/bin/rustc\n' "$1"
	;;
esac
exit 0
EOF
	chmod +x "$2/bin/rustup"
	# the tool shims dispatch like real rustup shims: any tool name runs the
	# default toolchain's binary
	for shim in cargo rustc rustfmt cargo-clippy; do
		cat >"$2/bin/$shim" <<EOF
#!/bin/sh
exec "$1/toolchains/stable-x86_64-unknown-linux-gnu/bin/rustc" "\$@"
EOF
		chmod +x "$2/bin/$shim"
	done
}

rust_recipe() { # rust_recipe -- runs the rust recipe at the project root
	( cd "$RUSTREC" && env HOME="$T/rusthome" PATH="$RUSTREC/bin:$CARGO/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/rust.sh" )
}

@test "rust recipe discovery, adoption and verification" {
	# given: a fake rustup-managed host install and a stubbed pj.
	RUSTUP="$T/rusthome/.rustup"
	CARGO="$T/rusthome/.cargo"
	mk_rustup_stub "$RUSTUP" "$CARGO"
	mkrepo "$T/rustrec"
	adopt "$T/rustrec"
	RUSTREC="$T/rustrec"
	mkdir -p "$RUSTREC/bin"
	ln -s "$(command -v grep)" "$RUSTREC/bin/grep"
	mk_pj_stub "$RUSTREC/bin"

	# when: no rustup and no rustc anywhere; then: fail and point at rustup.
	status=0
	( cd "$RUSTREC" && env HOME="$T/rusthome" PATH="$RUSTREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/rust.sh" ) \
		</dev/null >"$T/rustrec.stdout" 2>&1 || status=$?
	assert_equals "rust recipe fails without any rust" "1" "$status"
	assert_equals "rust recipe no-rust failure names rustup" "1" \
		"$(grep -c 'rustup' "$T/rustrec.stdout")"

	# when: one rustup install; then: no menu, prompt before writing.
	status=0
	rust_recipe </dev/null >"$T/rustrec.stdout" 2>&1 || status=$?
	assert_equals "rust recipe prompts before writing" "1" "$(grep -c 'Adopt' "$T/rustrec.stdout")"
	assert_equals "rust recipe declined writes no config" "0" "$(grep -c 'pj config' "$T/rustrec.stdout")"
	assert_equals "rust recipe declined exits 0" "0" "$status"

	# when: accepted; then: config add carries rustup ro, cargo rw, bin ro shadow,
	# env vars and the PATH prepend - in the shadow-correct mount order.
	printf 'y\n' | rust_recipe >"$T/rustrec.stdout" 2>&1
	assert_equals "rust recipe accepted calls pj config add" "1" \
		"$(grep -q "pj config called with: config add -v $RUSTUP:/opt/rustup:ro,z "\
"-v $CARGO:/opt/cargo:rw,z -v $CARGO/bin:/opt/cargo/bin:ro,z "\
"-e RUSTUP_HOME=/opt/rustup -e CARGO_HOME=/opt/cargo -p /opt/cargo/bin" \
			"$T/rustrec.stdout" && echo 1 || echo 0)"

	# when: host config.toml exists; then: it is shadowed read-only too.
	printf '[build]\n' >"$CARGO/config.toml"
	printf 'y\n' | rust_recipe >"$T/rustrec.stdout" 2>&1
	assert_equals "rust recipe shadows host config.toml read-only" "1" \
		"$(grep -q "config add -v $RUSTUP:/opt/rustup:ro,z -v $CARGO:/opt/cargo:rw,z "\
"-v $CARGO/bin:/opt/cargo/bin:ro,z -v $CARGO/config.toml:/opt/cargo/config.toml:ro,z " \
			"$T/rustrec.stdout" && echo 1 || echo 0)"

	# when: already adopted; then: idempotent rerun writes nothing.
	printf '[volumes]\n%s:/opt/rustup:ro,z\n%s:/opt/cargo:rw,z\n' "$RUSTUP" "$CARGO" \
		>"$RUSTREC/pi-jail.conf"
	status=0
	printf 'y\n' | rust_recipe >"$T/rustrec.stdout" 2>&1 || status=$?
	assert_equals "rust recipe rerun exits 0" "0" "$status"
	assert_equals "rust recipe rerun skips config write" "0" "$(grep -c 'pj config' "$T/rustrec.stdout")"

	# when: something else is mounted at /opt/rustup; then: refuse and name pj config.
	printf '[volumes]\n/somewhere/else:/opt/rustup:ro,z\n' >"$RUSTREC/pi-jail.conf"
	status=0
	printf 'y\n' | rust_recipe >"$T/rustrec.stdout" 2>&1 || status=$?
	assert_equals "rust recipe refuses conflicting /opt/rustup mount" "1" "$status"
	assert_equals "rust recipe conflict names pj config" "1" "$(grep -c 'pj config' "$T/rustrec.stdout")"

	# when: verification is requested; then: pj exec runs in the requested workspace.
	rm -f "$RUSTREC/pi-jail.conf"
	( cd "$RUSTREC" && env HOME="$T/rusthome" PATH="$RUSTREC/bin:$CARGO/bin:$PATH" \
		PI_JAIL_VERIFY_WS=ws/foo "$BATS_TEST_DIRNAME/../../recipes/rust.sh" ) \
		<<<"y" >"$T/rustrec.stdout" 2>&1
	assert_equals "rust recipe verifies via pj exec" "1" \
		"$(grep -q 'pj exec called with: ws/foo' "$T/rustrec.stdout" && echo 1 || echo 0)"

	# when: RUSTUP_HOME is a symlink; then: mount the immutable real path behind it.
	ln -s "$RUSTUP" "$T/rustup-alias"
	( cd "$RUSTREC" && env HOME="$T/rusthome" RUSTUP_HOME="$T/rustup-alias" \
		PATH="$RUSTREC/bin:$CARGO/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/rust.sh" ) \
		<<<"y" >"$T/rustrec.stdout" 2>&1
	assert_equals "rust recipe resolves alias RUSTUP_HOME to the real path" "1" \
		"$(grep -q "config add -v $RUSTUP:/opt/rustup:ro,z" "$T/rustrec.stdout" && echo 1 || echo 0)"

	# when: the store really lives at a mutable version-manager path; then: refuse it.
	MUTABLE="$T/mstore/current/.rustup"
	mkdir -p "$MUTABLE/toolchains"
	status=0
	( cd "$RUSTREC" && env HOME="$T/rusthome" RUSTUP_HOME="$MUTABLE" \
		PATH="$RUSTREC/bin:$CARGO/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/rust.sh" ) \
		<<<"y" >"$T/rustrec.stdout" 2>&1 || status=$?
	assert_equals "rust recipe refuses mutable store path" "1" "$status"
	assert_equals "rust recipe mutable failure names the path" "1" \
		"$(grep -q "$MUTABLE" "$T/rustrec.stdout" && echo 1 || echo 0)"
}

@test "rust recipe adopts a plain rustc install without rustup" {
	# given: a distro-style rustc/cargo on PATH, no rustup anywhere.
	PLAIN="$T/plain/bin"
	mkdir -p "$PLAIN"
	for tool in rustc cargo; do
		cat >"$PLAIN/$tool" <<'EOF'
#!/bin/sh
[ "$1" = --version ] && printf 'rust 1.98.0\n'
exit 0
EOF
		chmod +x "$PLAIN/$tool"
	done
	mkrepo "$T/plainrec"
	adopt "$T/plainrec"
	PLAINREC="$T/plainrec"
	mkdir -p "$PLAINREC/bin" "$T/plainhome"
	ln -s "$(command -v grep)" "$PLAINREC/bin/grep"
	mk_pj_stub "$PLAINREC/bin"

	# when: run with the plain toolchain on PATH; then: prompt and adopt it.
	status=0
	( cd "$PLAINREC" && env HOME="$T/plainhome" PATH="$PLAINREC/bin:$PLAIN:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/rust.sh" ) \
		<<<"y" >"$T/plainrec.stdout" 2>&1 || status=$?
	assert_equals "plain rust recipe accepted exits 0" "0" "$status"
	assert_equals "plain rust recipe adopts the toolchain dir" "1" \
		"$(grep -q "config add -v $T/plain:/opt/rust:ro,z -e RUSTUP_HOME=/opt/rust "\
"-e CARGO_HOME=/opt/cargo -p /opt/rust/bin" "$T/plainrec.stdout" && echo 1 || echo 0)"
}
