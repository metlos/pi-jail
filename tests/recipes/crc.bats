load ../helpers

setup_file() {
	require_jj
	require_jq
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

crc_recipe() { # crc_recipe -- runs the crc recipe at the project root (HOME/PATH preset by the caller)
	( cd "$CRCREC" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" PATH="$CRCREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" )
}

@test "crc recipe discovery, store preparation, adoption and verification" {
	# given: an adopted project, a stubbed pj, a static-file stub, and a private HOME for CRC fixtures.
	mkrepo "$T/crcrec"
	adopt "$T/crcrec"
	CRCREC="$T/crcrec"
	mkdir -p "$CRCREC/bin"
	cat >"$CRCREC/bin/file" <<'EOF'
#!/bin/sh
# fake binaries are real files; report benign ELF info so the recipe accepts them
printf 'ELF 64-bit LSB executable, x86-64 ( stripped), dynamically linked\n'
EOF
	chmod +x "$CRCREC/bin/file"
	mk_pj_stub "$CRCREC/bin"
	CRC_HOME="$T/crchome"
	mkdir -p "$CRC_HOME"
	STORE="$CRC_HOME/.local/share/pi-jail/tools/crc"

	# canned minified-kubeconfig JSON the fake oc's "config view" emits: one
	# cluster, one user, one context, server https://api.crc.testing:6443.
	OC_JSON='{
  "kind": "Config",
  "apiVersion": "v1",
  "clusters": [
    {
      "name": "api-crc-testing:6443",
      "cluster": { "server": "https://api.crc.testing:6443", "insecure-skip-tls-verify": true }
    }
  ],
  "users": [
    { "name": "kube:admin/api-crc-testing:6443", "user": { "token": "sha256~test-admin-token" } }
  ],
  "contexts": [
    {
      "name": "crc-admin",
      "context": {
        "cluster": "api-crc-testing:6443", "user": "kube:admin/api-crc-testing:6443", "namespace": "default"
      }
    }
  ],
  "current-context": "crc-admin"
}'

	# when: oc is nowhere (not on PATH, no CRC bundle); then: fail naming oc and CRC's install docs.
	status=0
	crc_recipe </dev/null >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe fails without any oc" "1" "$status"
	assert_equals "crc recipe failure names oc" "1" "$(grep -c 'no oc' "$T/crcrec.stdout")"
	assert_equals "crc recipe failure points at CRC install docs" "1" \
		"$(grep -c 'crc.dev/docs/installing' "$T/crcrec.stdout")"

	# given: CRC's bundled oc (not on PATH - exercises the $HOME/.crc/bin/oc/oc fallback).
	mkdir -p "$CRC_HOME/.crc/bin/oc"
	OC_BIN="$CRC_HOME/.crc/bin/oc/oc"
	cat >"$OC_BIN" <<EOF
#!/bin/sh
case "\$1" in
version) printf 'Client Version: 4.99.0\n' ;;
config) [ "\$2" = view ] && printf '%s\n' '$OC_JSON' ;;
whoami) printf 'kube:admin\n' ;;
get) [ "\$2" = --raw ] && [ "\$3" = /version ] && printf '{"major":"1"}\n' ;;
esac
EOF
	chmod +x "$OC_BIN"

	# when: oc is found but no CRC cluster and no store exist; then: fail naming the missing cluster.
	status=0
	crc_recipe </dev/null >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe requires a running CRC cluster to prepare the store" "1" "$status"
	assert_equals "crc recipe failure names the missing CRC kubeconfig" "1" \
		"$(grep -c 'no running CRC cluster' "$T/crcrec.stdout")"
	assert_equals "crc recipe no-cluster failure writes no store config" "0" \
		"$([ -e "$STORE/config" ] && echo 1 || echo 0)"

	# given: a running CRC cluster's own kubeconfig (two contexts, current-context crc-admin).
	mkdir -p "$CRC_HOME/.crc/machines/crc"
	cat >"$CRC_HOME/.crc/machines/crc/kubeconfig" <<'EOF'
apiVersion: v1
kind: Config
current-context: crc-admin
clusters:
- name: api-crc-testing:6443
  cluster:
    server: https://api.crc.testing:6443
    insecure-skip-tls-verify: true
contexts:
- name: crc-admin
  context:
    cluster: api-crc-testing:6443
    user: kube:admin/api-crc-testing:6443
    namespace: default
- name: crc-developer
  context:
    cluster: api-crc-testing:6443
    user: developer/api-crc-testing:6443
    namespace: default
users:
- name: kube:admin/api-crc-testing:6443
  user:
    token: sha256~test-admin-token
- name: developer/api-crc-testing:6443
  user:
    token: sha256~test-developer-token
EOF

	# when: a valid bundled oc exists AND the PATH holds an oc that would fail the
	# static check; then: the bundle wins - the recipe proceeds to the prepare prompt
	# (declined here), proving the PATH copy was never picked.
	mkdir -p "$T/crc-path-bin"
	cp "$OC_BIN" "$T/crc-path-bin/oc"
	chmod +x "$T/crc-path-bin/oc"
	cat >"$T/crc-path-bin/file" <<EOF
#!/bin/sh
# PATH puts this stub first: answer "dynamic" only for the PATH oc, and keep
# reporting ELF info for everything else (the bundled oc included) so the
# preference case tests discovery, not the info guard
case "\$2" in
"$T/crc-path-bin/oc") printf 'ELF 64-bit LSB executable, x86-64, dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2\n' ;;
*) printf 'ELF 64-bit LSB executable, x86-64 ( stripped), dynamically linked\n' ;;
esac
EOF
	chmod +x "$T/crc-path-bin/file"
	status=0
	( cd "$CRCREC" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" \
		PATH="$T/crc-path-bin:$CRCREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) \
		</dev/null >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe prefers the bundled oc over a PATH oc" "0" "$status"
	assert_equals "crc recipe preference case reaches the prepare prompt" "1" \
		"$(grep -c 'Write it?' "$T/crcrec.stdout")"
	assert_equals "crc recipe preference case declined writes no store" "0" \
		"$([ -e "$STORE/config" ] && echo 1 || echo 0)"
	rm -rf "$T/crc-path-bin"

	# when: no bundled oc exists (set aside) and the PATH oc resolves through a mutable
	# version-manager alias; then: the fallback refuses and names the real path.
	mv "$OC_BIN" "$T/oc-bundle-aside"
	mkdir -p "$T/crc-mutable/current/bin"
	CRC_MUTABLE="$T/crc-mutable/current/bin/oc"
	mv "$T/oc-bundle-aside" "$CRC_MUTABLE"
	chmod +x "$CRC_MUTABLE"
	mkdir -p "$T/crc-mutable-bin"
	ln -s "$CRC_MUTABLE" "$T/crc-mutable-bin/oc"
	status=0
	( cd "$CRCREC" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" \
		PATH="$T/crc-mutable-bin:$CRCREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) \
		</dev/null >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe refuses mutable alias" "1" "$status"
	assert_equals "crc recipe mutable failure names the real path" "1" \
		"$(grep -q "$CRC_MUTABLE" "$T/crcrec.stdout" && echo 1 || echo 0)"
	mv "$CRC_MUTABLE" "$OC_BIN"

	# when: no bundled oc exists (set aside) and the PATH oc is not ELF (a
	# script[ or[0m a foreign binary); then: the fallback refuses it as a
	# non-portable build and names the binary.
	mkdir -p "$T/crc-dyn-tool" "$T/crc-dyn-bin"
	mv "$OC_BIN" "$T/crc-dyn-tool/oc"
	chmod +x "$T/crc-dyn-tool/oc"
	printf 'a shell script, ASCII text executable\n' >"$T/crc-dyn-file"
	cat >"$T/crc-dyn-bin/file" <<EOF
#!/bin/sh
[ "\$2" = "$T/crc-dyn-tool/oc" ] && cat "$T/crc-dyn-file" && exit 0
exit 1
EOF
	chmod +x "$T/crc-dyn-bin/file"
	status=0
	( cd "$CRCREC" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" \
		PATH="$T/crc-dyn-bin:$CRCREC/bin:$T/crc-dyn-tool:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) \
		</dev/null >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe refuses a non-ELF binary" "1" "$status"
	assert_equals "crc recipe non-ELF failure names the binary" "1" \
		"$(grep -q "$T/crc-dyn-tool/oc" "$T/crcrec.stdout" && echo 1 || echo 0)"
	mv "$T/crc-dyn-tool/oc" "$OC_BIN"

	# when: no bundled oc exists (set aside) and the PATH oc emits a kubeconfig
	# failing the sanity check (two clusters); then: the fallback dies, writes
	# nothing, calls pj for nothing.
	mkdir -p "$T/crc-badjson-bin"
	cat >"$T/crc-badjson-bin/oc" <<'EOF'
#!/bin/sh
case "$1" in
version) printf 'Client Version: 4.99.0\n' ;;
config)
	[ "$2" = view ] && cat <<'JSON'
{"clusters":[{"name":"a","cluster":{"server":"https://api.crc.testing:6443"}},
{"name":"b","cluster":{"server":"https://other:6443"}}],
"users":[{"name":"u","user":{"token":"t"}}],
"contexts":[{"name":"crc-admin","context":{"cluster":"a","user":"u"}}]}
JSON
	;;
esac
EOF
	chmod +x "$T/crc-badjson-bin/oc"
	mv "$OC_BIN" "$T/oc-bundle-aside"
	status=0
	( cd "$CRCREC" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" \
		PATH="$T/crc-badjson-bin:$CRCREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) \
		</dev/null >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe refuses a kubeconfig failing its sanity check" "1" "$status"
	assert_equals "crc recipe sanity failure names the problem" "1" "$(grep -c 'sanity check' "$T/crcrec.stdout")"
	assert_equals "crc recipe sanity failure calls no pj" "0" "$(grep -c 'pj config' "$T/crcrec.stdout")"
	assert_equals "crc recipe sanity failure writes no store config" "0" \
		"$([ -e "$STORE/config" ] && echo 1 || echo 0)"
	mv "$T/oc-bundle-aside" "$OC_BIN"

	# when: preparing the store is declined; then: exit cleanly, nothing written, pj untouched.
	status=0
	crc_recipe </dev/null >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe prepare-declined exits 0" "0" "$status"
	assert_equals "crc recipe prepare-declined writes no store config" "0" \
		"$([ -e "$STORE/config" ] && echo 1 || echo 0)"
	assert_equals "crc recipe prepare-declined calls no pj" "0" "$(grep -c 'pj config' "$T/crcrec.stdout")"

	# when: preparing is accepted but adoption is declined; then: the store is written (mode 600,
	# the exact composed JSON) and pi-jail.conf and pj stay untouched - the two prompts fire in
	# order, prepare before adopt.
	status=0
	crc_recipe <<<"y
n" >"$T/crcrec.stdout" 2>&1 || status=$?
	assert_equals "crc recipe adopt-declined exits 0" "0" "$status"
	assert_equals "crc recipe adopt-declined writes the store config" "$OC_JSON" "$(cat "$STORE/config")"
	assert_equals "crc recipe adopt-declined store config mode is 600" "600" "$(stat -c '%a' "$STORE/config")"
	assert_equals "crc recipe adopt-declined writes no pi-jail.conf" "0" \
		"$([ -e "$CRCREC/pi-jail.conf" ] && echo 1 || echo 0)"
	assert_equals "crc recipe adopt-declined calls no pj config" "0" "$(grep -c 'pj config' "$T/crcrec.stdout")"
	prepare_line=$(grep -n 'Prepare the CRC kubeconfig' "$T/crcrec.stdout" | head -1 | cut -d: -f1)
	adopt_line=$(grep -n 'Adopt oc' "$T/crcrec.stdout" | head -1 | cut -d: -f1)
	assert_equals "crc recipe prompts prepare before adopt" "1" \
		"$([ -n "$prepare_line" ] && [ -n "$adopt_line" ] && [ "$prepare_line" -lt "$adopt_line" ] \
			&& echo 1 || echo 0)"

	# when: both prompts are accepted (store reset first so prepare runs fresh again); then: one
	# pj config add call carries the oc mount, the store mount, the PATH prepend and the host
	# mapping, and the store is (re)written with the exact composed JSON at mode 600.
	rm -f "$STORE/config"
	crc_recipe <<<"y
y" >"$T/crcrec.stdout" 2>&1
	assert_equals "crc recipe accepted emits exactly one pj config call" "1" \
		"$(grep -c 'pj config called with:' "$T/crcrec.stdout")"
	assert_equals "crc recipe accepted config call carries oc mount, store mount, PATH and host mapping" "1" \
		"$(grep -q "pj config called with: config add -v $OC_BIN:/opt/oc/oc:ro,z -v $STORE:/home/.kube:ro,z "\
"-p /opt/oc -H api.crc.testing:host.containers.internal" "$T/crcrec.stdout" && echo 1 || echo 0)"
	assert_equals "crc recipe writes the store config" "$OC_JSON" "$(cat "$STORE/config")"
	assert_equals "crc recipe store config mode is 600" "600" "$(stat -c '%a' "$STORE/config")"

	# given: a second, unrelated project (own pi-jail.conf, own bin stubs) sharing the same
	# CRC_HOME/store, and no running CRC cluster at all.
	mkrepo "$T/crcrec2"
	adopt "$T/crcrec2"
	CRCREC2="$T/crcrec2"
	mkdir -p "$CRCREC2/bin"
	cp "$CRCREC/bin/file" "$CRCREC2/bin/file"
	mk_pj_stub "$CRCREC2/bin"
	mkdir -p "$STORE"
	printf '%s' "$OC_JSON" >"$STORE/config"
	chmod 600 "$STORE/config"
	rm -f "$CRC_HOME/.crc/machines/crc/kubeconfig"

	# when: the store is already prepared and CRC isn't running; then: this project still adopts,
	# reusing the store instead of recomposing it.
	status=0
	( cd "$CRCREC2" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" PATH="$CRCREC2/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) <<<"y
y" >"$T/crcrec2.stdout" 2>&1 || status=$?
	assert_equals "crc recipe reuse adopts without a running cluster" "0" "$status"
	assert_equals "crc recipe reuse mentions reusing the store" "1" "$(grep -c 'reusing' "$T/crcrec2.stdout")"
	assert_equals "crc recipe reuse calls pj config add" "1" "$(grep -c 'pj config called with:' "$T/crcrec2.stdout")"

	# when: pi-jail.conf already carries both mount lines and the store is present; then: skip
	# everything, even with no CRC cluster at all.
	printf '[volumes]\n%s:/opt/oc/oc:ro,z\n%s:/home/.kube:ro,z\n' "$OC_BIN" "$STORE" >"$CRCREC2/pi-jail.conf"
	status=0
	( cd "$CRCREC2" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" PATH="$CRCREC2/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) </dev/null >"$T/crcrec2.stdout" 2>&1 || status=$?
	assert_equals "crc recipe idempotent rerun exits 0" "0" "$status"
	assert_equals "crc recipe idempotent rerun reports already adopted" "1" \
		"$(grep -c 'already adopted' "$T/crcrec2.stdout")"
	assert_equals "crc recipe idempotent rerun calls no pj" "0" "$(grep -c 'pj config' "$T/crcrec2.stdout")"

	# given: a running cluster again (a refresh needs to recompose), but the store file is gone.
	cat >"$CRC_HOME/.crc/machines/crc/kubeconfig" <<'EOF'
apiVersion: v1
kind: Config
current-context: crc-admin
clusters:
- name: api-crc-testing:6443
  cluster:
    server: https://api.crc.testing:6443
    insecure-skip-tls-verify: true
contexts:
- name: crc-admin
  context:
    cluster: api-crc-testing:6443
    user: kube:admin/api-crc-testing:6443
    namespace: default
users:
- name: kube:admin/api-crc-testing:6443
  user:
    token: sha256~test-admin-token
EOF
	rm -f "$STORE/config"

	# when: pi-jail.conf is already adopted but the store file is missing; then: recompose the
	# store alone (one prompt), with no duplicate pj config call.
	status=0
	( cd "$CRCREC2" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" PATH="$CRCREC2/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) <<<"y" >"$T/crcrec2.stdout" 2>&1 || status=$?
	assert_equals "crc recipe refresh exits 0" "0" "$status"
	assert_equals "crc recipe refresh recreates the store config" "$OC_JSON" "$(cat "$STORE/config")"
	assert_equals "crc recipe refresh store config mode is 600" "600" "$(stat -c '%a' "$STORE/config")"
	assert_equals "crc recipe refresh calls no pj config" "0" "$(grep -c 'pj config' "$T/crcrec2.stdout")"

	# when: verification is requested; then: pj exec runs in the requested workspace.
	( cd "$CRCREC2" && HOME="$CRC_HOME" XDG_DATA_HOME="$CRC_HOME/.local/share" PATH="$CRCREC2/bin:$PATH" \
		PI_JAIL_VERIFY_WS=ws/foo "$BATS_TEST_DIRNAME/../../recipes/crc.sh" ) \
		</dev/null >"$T/crcrec2.stdout" 2>&1
	assert_equals "crc recipe verifies via pj exec" "1" \
		"$(grep -q 'pj exec called with: ws/foo' "$T/crcrec2.stdout" && echo 1 || echo 0)"
}
