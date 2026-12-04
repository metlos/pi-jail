load ../helpers

setup_file() {
	require_jj
}

setup() {
	T="$BATS_TEST_TMPDIR"
}

nv_recipe() { # nv_recipe -- runs the nvim recipe at the project root
	( cd "$NVREC" && HOME="$NV_HOME" PATH="$NVREC/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/nvim.sh" )
}

@test "nvim recipe prepares, adopts and verifies the shared store" {
	# given: a shared tool store and a stubbed pj that fakes prepare, without host nvim/lua.
	NV_HOME="$T/nvhome"
	mkdir -p "$NV_HOME"
	NV_STORE="$NV_HOME/.local/share/pi-jail/tools/nvim"
	mkrepo "$T/nvrec"
	adopt "$T/nvrec"
	NVREC="$T/nvrec"
	mkdir -p "$NVREC/bin"
	cat >"$NVREC/bin/pj" <<EOF
#!/bin/sh
case "\$1" in
prepare)
	printf 'pj prepare called with: %s\n' "\$*"
	case "\$*" in
	*--root*)
		# fake a successful prepare: the wrappers the recipe checks for
		mkdir -p "$NV_STORE/wrappers" "$NV_STORE/lib"
		printf '#!/bin/sh\n' >"$NV_STORE/wrappers/nvim"
		printf '#!/bin/sh\n' >"$NV_STORE/wrappers/luarocks"
		printf '#!/bin/sh\n' >"$NV_STORE/wrappers/stylua"
		chmod +x "$NV_STORE/wrappers/nvim" "$NV_STORE/wrappers/luarocks" \
			"$NV_STORE/wrappers/stylua"
		;;
	esac
	;;
config) printf 'pj config called with: %s\n' "\$*" ;;
exec) printf 'pj exec called with: %s\n' "\$2" ;;
esac
EOF
	chmod +x "$NVREC/bin/pj"

	# when: store is missing and prepare is declined; then: exit cleanly without pj calls.
	status=0
	nv_recipe </dev/null >"$T/nvrec.stdout" 2>&1 || status=$?
	assert_equals "nv recipe prepare-declined exits 0" "0" "$status"
	assert_equals "nv recipe prepare-declined calls nothing" "0" "$(grep -c 'pj ' "$T/nvrec.stdout")"

	# when: prepare is accepted and adoption declined; then: prepare --root, no config write.
	status=0
	nv_recipe <<<"y" >"$T/nvrec.stdout" 2>&1 || status=$?
	assert_equals "nv recipe prepares via prepare --root" "1" \
		"$(grep -qF "pj prepare called with: prepare --root -v $NV_STORE:/opt/nvim:z sh -c" \
			"$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe prepare installs into the store root" "1" \
		"$(grep -qF -- "--installroot=/opt/nvim" "$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe prepare pre-creates the usr-merge layout" "1" \
		"$(grep -qF "ln -sfn usr/lib64 /opt/nvim/lib64" "$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe prepare installs the core packages" "1" \
		"$(grep -qF "install neovim luajit luajit-devel lua" "$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe prepare installs luarocks without its gcc dependency" "1" \
		"$(grep -qF "rpm --root /opt/nvim" "$T/nvrec.stdout" && \
			grep -qF -- "--nodeps" "$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe prepare downloads luarocks via dnf download" "1" \
		"$(grep -qF "download --destdir=/tmp luarocks" "$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe prepare fetches the static musl stylua release" "1" \
		"$(grep -qF "https://github.com/JohnnyMorganz/StyLua/releases/latest/download/"\
"stylua-linux-x86_64-musl.zip" "$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe prepare extracts stylua with image-guaranteed python3" "1" \
		"$(grep -qF "python3 -m zipfile -e /tmp/stylua.zip /opt/nvim/wrappers/" \
			"$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe payload has no undefined die calls" "0" \
		"$(grep -cF 'die "' "$T/nvrec.stdout")"
	assert_equals "nv recipe prompts before writing" "1" "$(grep -c 'Adopt' "$T/nvrec.stdout")"
	assert_equals "nv recipe adopt-declined writes no config" "0" \
		"$(grep -c 'pj config' "$T/nvrec.stdout")"
	assert_equals "nv recipe adopt-declined exits 0" "0" "$status"

	# when: store is partial; then: wipe stale contents before preparing.
	rm -rf "$NV_STORE"
	mkdir -p "$NV_STORE/junkdir"
	: >"$NV_STORE/junkfile"
	nv_recipe <<<"y
y" >"$T/nvrec.stdout" 2>&1
	assert_equals "nv recipe wipes a partial store before preparing" "1" \
		"$(grep -qF "Removing the partial store" "$T/nvrec.stdout" && echo 1 || echo 0)"
	assert_equals "nv recipe partial-store wipe removes stale contents" "0" \
		"$([ -e "$NV_STORE/junkfile" ] && echo 1 || echo 0)"

	# when: prepared store is adopted; then: pj config add mounts store and lpeg, sets env and PATH.
	nv_recipe <<<"y" >"$T/nvrec.stdout" 2>&1
	assert_equals "nv recipe accepted calls pj config add" "1" \
		"$(grep -qF "pj config called with: config add -v $NV_STORE:/opt/nvim:ro,z "\
"-v $NV_STORE/usr/lib64/lua/5.1/lpeg.so:/usr/lib64/lua/5.1/lpeg.so:ro,z "\
"-e LUA_PATH=/home/.luarocks/share/lua/5.1/?.lua;/home/.luarocks/share/lua/5.1/?/init.lua;; "\
"-e LUA_CPATH=/home/.luarocks/lib64/lua/5.1/?.so;; -p /opt/nvim/wrappers:/opt/nvim/usr/bin" \
			"$T/nvrec.stdout" && echo 1 || echo 0)"

	# when: another store is mounted; then: refuse and name pj config.
	printf '[volumes]\n%s:/opt/nvim:ro,z\n' "$T/nv-other" >"$NVREC/pi-jail.conf"
	status=0
	nv_recipe <<<"y" >"$T/nvrec.stdout" 2>&1 || status=$?
	assert_equals "nv recipe refuses a second store at /opt/nvim" "1" "$status"
	assert_equals "nv recipe conflict names pj config" "1" "$(grep -c 'pj config' "$T/nvrec.stdout")"

	# when: already adopted; then: rerun skips both prepare and config write.
	printf '%s\n' '[volumes]' "$NV_STORE:/opt/nvim:ro,z" '[path-prepend]' \
		'/opt/nvim/wrappers' '/opt/nvim/usr/bin' '[env]' \
		'LUA_PATH=/home/.luarocks/share/lua/5.1/?.lua;/home/.luarocks/share/lua/5.1/?/init.lua;;' \
		'LUA_CPATH=/home/.luarocks/lib64/lua/5.1/?.so;;' >"$NVREC/pi-jail.conf"
	status=0
	nv_recipe <<<"y" >"$T/nvrec.stdout" 2>&1 || status=$?
	assert_equals "nv recipe rerun exits 0" "0" "$status"
	assert_equals "nv recipe rerun skips prepare" "0" "$(grep -c 'pj prepare' "$T/nvrec.stdout")"
	assert_equals "nv recipe rerun skips config write" "0" "$(grep -c 'pj config' "$T/nvrec.stdout")"

	# when: path or env sections drift; then: refuse and give the repair command.
	printf '[volumes]\n%s:/opt/nvim:ro,z\n[path-prepend]\n/opt/nvim/bin\n' \
		"$NV_STORE" >"$NVREC/pi-jail.conf"
	status=0
	nv_recipe <<<"y" >"$T/nvrec.stdout" 2>&1 || status=$?
	assert_equals "nv recipe refuses a stale path section" "1" "$status"
	assert_equals "nv recipe stale-path failure names the repair command" "1" \
		"$(grep -cF 'pj config set -p /opt/nvim/wrappers:/opt/nvim/usr/bin' "$T/nvrec.stdout")"
	printf '[volumes]\n%s:/opt/nvim:ro,z\n[path-prepend]\n/opt/nvim/wrappers\n/opt/nvim/usr/bin\n' \
		"$NV_STORE" >"$NVREC/pi-jail.conf"
	status=0
	nv_recipe <<<"y" >"$T/nvrec.stdout" 2>&1 || status=$?
	assert_equals "nv recipe refuses a stale env section" "1" "$status"
	assert_equals "nv recipe stale-env failure names the repair command" "1" \
		"$(grep -c 'LUA_PATH=' "$T/nvrec.stdout")"

	# when: verification is requested; then: pj exec runs in the requested workspace.
	printf '%s\n' '[volumes]' "$NV_STORE:/opt/nvim:ro,z" '[path-prepend]' \
		'/opt/nvim/wrappers' '/opt/nvim/usr/bin' '[env]' \
		'LUA_PATH=/home/.luarocks/share/lua/5.1/?.lua;/home/.luarocks/share/lua/5.1/?/init.lua;;' \
		'LUA_CPATH=/home/.luarocks/lib64/lua/5.1/?.so;;' >"$NVREC/pi-jail.conf"
	( cd "$NVREC" && HOME="$NV_HOME" PATH="$NVREC/bin:$PATH" \
		PI_JAIL_VERIFY_WS=ws/foo "$BATS_TEST_DIRNAME/../../recipes/nvim.sh" ) \
		<<<"y" >"$T/nvrec.stdout" 2>&1
	assert_equals "nv recipe verifies via pj exec" "1" \
		"$(grep -q 'pj exec called with: ws/foo' "$T/nvrec.stdout" && echo 1 || echo 0)"

	# when: first run uses real pj prepare --root; then: store exists before mount validation.
	P="$BATS_TEST_DIRNAME/../../pj"
	mkdir -p "$NVREC/e2e-bin"
	cat >"$NVREC/e2e-bin/podman" <<EOF
#!/bin/sh
mkdir -p "$NV_STORE/wrappers" "$NV_STORE/lib"
printf '#!/bin/sh\n' >"$NV_STORE/wrappers/nvim"
printf '#!/bin/sh\n' >"$NV_STORE/wrappers/luarocks"
printf '#!/bin/sh\n' >"$NV_STORE/wrappers/stylua"
chmod +x "$NV_STORE/wrappers/nvim" "$NV_STORE/wrappers/luarocks" \
	"$NV_STORE/wrappers/stylua"
EOF
	chmod +x "$NVREC/e2e-bin/podman"
	cat >"$NVREC/e2e-bin/pj" <<EOF
#!/bin/sh
case "\$1" in
prepare) exec "$P" "\$@" ;;
config) printf 'pj config called with: %s\n' "\$*" ;;
exec) printf 'pj exec called with: %s\n' "\$2" ;;
esac
EOF
	chmod +x "$NVREC/e2e-bin/pj"
	rm -rf "$NV_STORE"
	printf '[volumes]\n' >"$NVREC/pi-jail.conf"
	status=0
	( cd "$NVREC" && HOME="$NV_HOME" PATH="$NVREC/e2e-bin:$PATH" \
		"$BATS_TEST_DIRNAME/../../recipes/nvim.sh" ) <<<"y
y" >"$T/nvrec.stdout" 2>&1 || status=$?
	assert_equals "nv recipe e2e passes real prepare validation" "0" "$status"
	assert_equals "nv recipe e2e adopts via config add" "1" \
		"$(grep -c 'pj config called with: config add -v' "$T/nvrec.stdout")"
}
