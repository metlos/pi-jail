#!/usr/bin/env bats

load helpers

setup_file() {
	require_jj
	require_jq
}

setup() {
	T="$BATS_TEST_TMPDIR"
	reset_bin
	IMG_ID="sha256:deadbeef"
}

# A config dir with an empty overlay.
mkcfg() { # mkcfg DIR
	mkdir -p "$1/pi-jail/seed/overlay"
}

mkbase() { # mkbase DIR  -- seed/base with AGENTS.md, skills, settings.json
	mkdir -p "$1/base/.pi/agent" "$1/base/.agents/skills"
	printf 'base instructions\n' >"$1/base/.pi/agent/AGENTS.md"
	printf '{"packages": ["base-package"]}\n' >"$1/base/.pi/agent/settings.json"
	printf 'skill content\n' >"$1/base/.agents/skills/repo-skill.md"
}

# A config seed whose base is already saved for the current image id.
mksavedbase() { # mksavedbase SEED_DIR
	mkbase "$1"
	printf '%s\n' "$IMG_ID" >"$1/.base-id"
}

# Image-side seed the fake podman extracts (tar on stdout).
mkimage() { # mkimage DIR
	mkdir -p "$1/.pi/agent"
	printf 'image seed\n' >"$1/.pi/agent/AGENTS.md"
	printf '{"packages": ["image-package"]}\n' >"$1/.pi/agent/settings.json"
}

# Fake podman: logs argv; answers image inspect with $IMG_ID; extracts
# $IMAGE_SEED_DIR (default: $T/image) when asked to tar the image seed out.
# An existing but empty $T/image means an image with an empty seed.
# IMG_ID and PODMAN_OUT are exported so the stub reads them at run time.
mkpodman() { # mkpodman
	export PODMAN_OUT IMG_ID T
	mkdir -p "${IMAGE_SEED_DIR:-$T/image}"
	cat >"$BIN/podman" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >>"$PODMAN_OUT"
case " $* " in
*' inspect pi-jail:latest '*) printf '%s\n' "$IMG_ID"; exit 0 ;;
' run --rm --entrypoint tar pi-jail:latest -C /usr/local/share/home-seed -cf - . ')
	tar -C "${IMAGE_SEED_DIR:-$T/image}" -cf - .
	exit 0 ;;
esac
exit 0
EOF
	chmod +x "$BIN/podman"
}

proj_pj() { # proj_pj ROOT ARGS...
	( cd "$1" && HOME="$1/home" XDG_CONFIG_HOME="$1/cfg" PATH="$BIN:$1/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" "${@:2}" )
}

@test "open applies base then overlay onto the home" {
	# given: base and overlay files, and differing home copies
	PODMAN_OUT="$T/sync.out" out="$T/sync.out"
	mkproj "$T/sync" "$out"
	mkpodman
	mkcfg "$T/sync/cfg"
	mksavedbase "$T/sync/cfg/pi-jail/seed"
	mkdir -p "$T/sync/cfg/pi-jail/seed/overlay/.pi/agent"
	printf 'overlay instructions\n' >"$T/sync/cfg/pi-jail/seed/overlay/.pi/agent/AGENTS.md"
	mkdir -p "$T/sync/shared/home/.pi/agent"
	printf 'stale home instructions\n' >"$T/sync/shared/home/.pi/agent/AGENTS.md"
	# when: opening the jail
	status=0
	proj_pj "$T/sync" open foo >"$T/sync/stdout" 2>"$T/sync/stderr" || status=$?
	# then: overlay wins over base, base over home
	assert_equals "open succeeds" "0" "$status"
	assert_equals "overlay file wins" "overlay instructions" \
		"$(cat "$T/sync/shared/home/.pi/agent/AGENTS.md")"
	assert_equals "base file seeded" "skill content" \
		"$(cat "$T/sync/shared/home/.agents/skills/repo-skill.md")"
}

@test "base refresh extracts once per image and applies on change" {
	# given: no saved base yet; the image carries a seed
	PODMAN_OUT="$T/boot.out" out="$T/boot.out"
	mkproj "$T/boot" "$out"
	mkcfg "$T/boot/cfg"
	mkimage "$T/image"
	mkpodman
	# when: opening the jail
	status=0
	proj_pj "$T/boot" open foo >"$T/boot/stdout" 2>"$T/boot/stderr" || status=$?
	# then: the base is saved with its marker and applied to the home
	assert_equals "first open succeeds" "0" "$status"
	assert_equals "base saved from image" "image seed" \
		"$(cat "$T/boot/cfg/pi-jail/seed/base/.pi/agent/AGENTS.md")"
	assert_equals "marker records the image id" "$IMG_ID" \
		"$(cat "$T/boot/cfg/pi-jail/seed/.base-id")"
	assert_equals "home seeded from saved base" "image seed" \
		"$(cat "$T/boot/shared/home/.pi/agent/AGENTS.md")"
	assert_equals "settings carry base packages" '["image-package"]' \
		"$(jq -c .packages "$T/boot/shared/home/.pi/agent/settings.json")"
	# when: opening again with the same image
	: >"$out"
	proj_pj "$T/boot" open foo >/dev/null 2>&1
	# then: no re-extraction happens
	assert_equals "same image id skips extraction" "0" \
		"$(grep -cx -- --entrypoint "$out" || true)"
	# when: the image changes and the overlay overrides the changed file
	printf 'new image seed\n' >"$T/image/.pi/agent/AGENTS.md"
	IMG_ID="sha256:feedface"
	mkdir -p "$T/boot/cfg/pi-jail/seed/overlay/.pi/agent"
	printf 'overlay instructions\n' >"$T/boot/cfg/pi-jail/seed/overlay/.pi/agent/AGENTS.md"
	: >"$out"
	proj_pj "$T/boot" open foo >/dev/null 2>&1
	# then: base refreshes, overlay still wins, the marker follows the image
	assert_equals "changed image re-extracts base" "1" \
		"$(grep -cx -- --entrypoint "$out" || true)"
	assert_equals "refreshed base saved" "new image seed" \
		"$(cat "$T/boot/cfg/pi-jail/seed/base/.pi/agent/AGENTS.md")"
	assert_equals "overlay wins over refreshed base" "overlay instructions" \
		"$(cat "$T/boot/shared/home/.pi/agent/AGENTS.md")"
	assert_equals "marker follows the image" "$IMG_ID" \
		"$(cat "$T/boot/cfg/pi-jail/seed/.base-id")"
}

@test "sync merges settings packages and spares runtime state" {
	# given: home files pi writes at runtime and base/overlay package lists
	PODMAN_OUT="$T/state.out" out="$T/state.out"
	mkproj "$T/state" "$out"
	mkpodman
	mkcfg "$T/state/cfg"
	mksavedbase "$T/state/cfg/pi-jail/seed"
	mkdir -p "$T/state/cfg/pi-jail/seed/overlay/.pi/agent"
	printf '{"packages": ["overlay-package"]}\n' \
		>"$T/state/cfg/pi-jail/seed/overlay/.pi/agent/settings.json"
	local home_pi="$T/state/shared/home/.pi/agent"
	mkdir -p "$home_pi"
	printf '{"defaultModel": "m", "packages": ["home-package"]}\n' >"$home_pi/settings.json"
	printf '{"trusted": true}\n' >"$home_pi/trust.json"
	printf '{}\n' >"$home_pi/models-store.json"
	# when: opening the jail
	proj_pj "$T/state" open foo >/dev/null 2>&1
	# then: base and overlay packages merge into the home; state files stay
	assert_equals "settings merge spans home, base and overlay" \
		'["base-package","home-package","overlay-package"]' \
		"$(jq -c .packages "$home_pi/settings.json")"
	assert_equals "settings merge keeps home settings" "m" "$(jq -r .defaultModel "$home_pi/settings.json")"
	assert_equals "trust.json untouched" '{"trusted": true}' "$(cat "$home_pi/trust.json")"
	assert_equals "models-store.json untouched" '{}' "$(cat "$home_pi/models-store.json")"
}

@test "overlay pi config seeds a fresh home without root config files" {
	# given: pi config only in the overlay, none at the config root
	PODMAN_OUT="$T/pic.out" out="$T/pic.out"
	mkproj "$T/pic" "$out"
	mkpodman
	mksavedbase "$T/pic/cfg/pi-jail/seed"
	rm -f "$T/pic/cfg/pi-jail/"{settings,mcp,models}.json
	local ov="$T/pic/cfg/pi-jail/seed/overlay/.pi/agent" home_pi="$T/pic/shared/home/.pi/agent"
	mkdir -p "$ov"
	printf '{"defaultModel": "m", "packages": ["overlay-package"]}\n' >"$ov/settings.json"
	printf '{"mcpServers": {}}\n' >"$ov/mcp.json"
	printf '{"providers": {}}\n' >"$ov/models.json"
	# when: opening the jail
	status=0
	proj_pj "$T/pic" open foo >"$T/pic/stdout" 2>"$T/pic/stderr" || status=$?
	# then: the overlay files land in the home, not as mounts
	assert_equals "open succeeds without root pi config" "0" "$status"
	assert_equals "overlay settings keys seeded" "m" "$(jq -r .defaultModel "$home_pi/settings.json" 2>/dev/null)"
	assert_equals "overlay and base packages merged" '["base-package","overlay-package"]' \
		"$(jq -c .packages "$home_pi/settings.json" 2>/dev/null)"
	assert_equals "overlay mcp.json seeded" '{"mcpServers": {}}' "$(cat "$home_pi/mcp.json" 2>/dev/null)"
	assert_equals "overlay models.json seeded" '{"providers": {}}' "$(cat "$home_pi/models.json" 2>/dev/null)"
	assert_equals "no pi config mounted over the home" "0" "$(grep -c '/home/.pi/agent/' "$out" || true)"
}

@test "sync keeps home-only files and ignores seed deletions" {
	# given: a home with extra runtime files absent from base and overlay
	PODMAN_OUT="$T/keep.out" out="$T/keep.out"
	mkproj "$T/keep" "$out"
	mkpodman
	mkcfg "$T/keep/cfg"
	mksavedbase "$T/keep/cfg/pi-jail/seed"
	local home="$T/keep/shared/home"
	mkdir -p "$home/.pi/agent" "$home/.cache"
	printf '{"trusted": true}\n' >"$home/.pi/agent/trust.json"
	printf 'runtime\n' >"$home/.cache/tool-state"
	# when: opening the jail
	proj_pj "$T/keep" open foo >/dev/null 2>&1
	# then: files absent from the seed survive
	assert_equals "runtime state file kept" "runtime" "$(cat "$home/.cache/tool-state")"
	assert_equals "home-only trust.json kept" '{"trusted": true}' "$(cat "$home/.pi/agent/trust.json")"
}

@test "sync dereferences overlay symlinks against the host" {
	# given: an overlay whose AGENTS.md is a symlink to the host canonical file
	PODMAN_OUT="$T/link.out" out="$T/link.out"
	mkproj "$T/link" "$out"
	mkpodman
	mkcfg "$T/link/cfg"
	mksavedbase "$T/link/cfg/pi-jail/seed"
	printf 'canonical instructions\n' >"$T/link/hosts-AGENTS.md"
	mkdir -p "$T/link/cfg/pi-jail/seed/overlay/.pi/agent"
	ln -s "$T/link/hosts-AGENTS.md" "$T/link/cfg/pi-jail/seed/overlay/.pi/agent/AGENTS.md"
	# when: opening the jail
	proj_pj "$T/link" open foo >/dev/null 2>&1
	# then: the home copy is the dereferenced target, not a link
	assert_equals "symlink dereferenced to target content" "canonical instructions" \
		"$(cat "$T/link/shared/home/.pi/agent/AGENTS.md")"
	assert_equals "home copy is a regular file" "0" \
		"$([ -f "$T/link/shared/home/.pi/agent/AGENTS.md" ] && [ ! -L "$T/link/shared/home/.pi/agent/AGENTS.md" ]; echo $?)"
	# when: the canonical file changes and the jail is re-opened
	printf 'updated canonical\n' >"$T/link/hosts-AGENTS.md"
	proj_pj "$T/link" open foo >/dev/null 2>&1
	# then: the home copy follows
	assert_equals "re-open follows canonical file edits" "updated canonical" \
		"$(cat "$T/link/shared/home/.pi/agent/AGENTS.md")"
}

@test "dangling overlay symlink fails before podman runs" {
	# given: an overlay with a dangling symlink
	PODMAN_OUT="$T/dangle.out" out="$T/dangle.out"
	mkproj "$T/dangle" "$out"
	mkpodman
	mkcfg "$T/dangle/cfg"
	mksavedbase "$T/dangle/cfg/pi-jail/seed"
	mkdir -p "$T/dangle/cfg/pi-jail/seed/overlay/.pi/agent"
	ln -s "$T/dangle/no-such-target" "$T/dangle/cfg/pi-jail/seed/overlay/.pi/agent/AGENTS.md"
	# when: opening the jail
	status=0
	proj_pj "$T/dangle" open foo >"$T/dangle/stdout" 2>"$T/dangle/stderr" || status=$?
	# then: fail fast with a diagnostic, no container starts
	assert_equals "dangling symlink exit code" "1" "$status"
	assert_equals "dangling symlink never invokes podman run" "0" \
		"$(grep -c '^run$' "$out" || true)"
	assert_equals "dangling symlink diagnostic names the link" "1" \
		"$(grep -Fc "seed/overlay/./.pi/agent/AGENTS.md" "$T/dangle/stderr")"
}

@test "sync overwrites read-only home copies" {
	# given: a home copy left read-only (git packs, config stubs)
	PODMAN_OUT="$T/ro.out" out="$T/ro.out"
	mkproj "$T/ro" "$out"
	mkpodman
	mkcfg "$T/ro/cfg"
	mksavedbase "$T/ro/cfg/pi-jail/seed"
	local home_pi="$T/ro/shared/home/.pi/agent"
	mkdir -p "$home_pi"
	printf 'stale\n' >"$home_pi/AGENTS.md"
	chmod 444 "$home_pi/AGENTS.md"
	# when: opening the jail
	status=0
	proj_pj "$T/ro" open foo >/dev/null 2>&1 || status=$?
	# then: the seed replaces the read-only copy
	assert_equals "read-only home copy open succeeds" "0" "$status"
	assert_equals "read-only home copy replaced" "base instructions" "$(cat "$home_pi/AGENTS.md")"
}

@test "sync never writes through home symlinks" {
	# given: the jail planted a home symlink at a seeded path, aimed at a host file
	PODMAN_OUT="$T/plant.out" out="$T/plant.out"
	mkproj "$T/plant" "$out"
	mkpodman
	mkcfg "$T/plant/cfg"
	mksavedbase "$T/plant/cfg/pi-jail/seed"
	printf 'host file\n' >"$T/plant/host-file"
	mkdir -p "$T/plant/shared/home/.pi/agent"
	ln -s "$T/plant/host-file" "$T/plant/shared/home/.pi/agent/AGENTS.md"
	# when: opening the jail
	proj_pj "$T/plant" open foo >/dev/null 2>&1
	# then: the host file is untouched
	assert_equals "symlink target untouched" "host file" "$(cat "$T/plant/host-file")"
}

@test "stray entries beside base and overlay are rejected" {
	# given: a person file directly in seed/, outside base/ and overlay/
	PODMAN_OUT="$T/stray.out" out="$T/stray.out"
	mkproj "$T/stray" "$out"
	mkpodman
	mkcfg "$T/stray/cfg"
	mksavedbase "$T/stray/cfg/pi-jail/seed"
	printf 'stray\n' >"$T/stray/cfg/pi-jail/seed/stray-file.md"
	# when: opening the jail
	status=0
	proj_pj "$T/stray" open foo >"$T/stray/stdout" 2>"$T/stray/stderr" || status=$?
	# then: rejected before Podman with a pointer to the overlay
	assert_equals "stray seed entry exit code" "1" "$status"
	assert_equals "stray entry never starts a container" "0" "$(grep -c '^run$' "$out" || true)"
	assert_equals "stray entry diagnostic names the file" "1" \
		"$(grep -Fc 'stray-file.md' "$T/stray/stderr")"
	assert_equals "stray entry diagnostic points at overlay" "1" \
		"$(grep -Fc 'seed/overlay' "$T/stray/stderr")"
}

@test "resync refreshes the home without a container run" {
	# given: an opened jail home and changed overlay content
	PODMAN_OUT="$T/resync.out" out="$T/resync.out"
	mkproj "$T/resync" "$out"
	mkpodman
	mkcfg "$T/resync/cfg"
	mksavedbase "$T/resync/cfg/pi-jail/seed"
	mkdir -p "$T/resync/cfg/pi-jail/seed/overlay/.pi/agent"
	printf 'overlay instructions\n' >"$T/resync/cfg/pi-jail/seed/overlay/.pi/agent/AGENTS.md"
	proj_pj "$T/resync" open foo >/dev/null 2>&1
	mkdir -p "$T/resync/cfg/pi-jail/seed/overlay/.pi/agent"
	printf 'updated instructions\n' >"$T/resync/cfg/pi-jail/seed/overlay/.pi/agent/AGENTS.md"
	: >"$out"
	# when: resyncing the home from the config seed
	status=0
	proj_pj "$T/resync" resync >"$T/resync/stdout" 2>"$T/resync/stderr" || status=$?
	# then: the home is refreshed without running a container
	assert_equals "resync succeeds" "0" "$status"
	assert_equals "resync never runs a container" "0" "$(grep -c '^run$' "$out" || true)"
	assert_equals "resync applies overlay edits" "updated instructions" \
		"$(cat "$T/resync/shared/home/.pi/agent/AGENTS.md")"
}

@test "resync extracts a missing base like open does" {
	# given: a project whose home was never synced and no saved base
	PODMAN_OUT="$T/fresh.out" out="$T/fresh.out"
	mkproj "$T/fresh" "$out"
	mkcfg "$T/fresh/cfg"
	mkimage "$T/image"
	mkpodman
	# when: resyncing the empty home
	status=0
	proj_pj "$T/fresh" resync >"$T/fresh/stdout" 2>"$T/fresh/stderr" || status=$?
	# then: the base is extracted and the home gets it
	assert_equals "resync extracts base" "0" "$status"
	assert_equals "resync saves the base" "image seed" \
		"$(cat "$T/fresh/cfg/pi-jail/seed/base/.pi/agent/AGENTS.md")"
	assert_equals "resync seeds a fresh home" "image seed" \
		"$(cat "$T/fresh/shared/home/.pi/agent/AGENTS.md")"
}

@test "image inspect failure keeps the saved base" {
	# given: a saved base and an image id podman cannot report
	PODMAN_OUT="$T/insp.out" out="$T/insp.out"
	mkproj "$T/insp" "$out"
	mkcfg "$T/insp/cfg"
	mkimage "$T/image"
	mkpodman
	proj_pj "$T/insp" open foo >/dev/null 2>&1
	cat >"$BIN/podman" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >>"$PODMAN_OUT"
case " $* " in
*' inspect pi-jail:latest '*) exit 1 ;;
esac
exit 0
EOF
	chmod +x "$BIN/podman"
	: >"$out"
	mkdir -p "$T/insp/cfg/pi-jail/seed/overlay/.pi/agent"
	printf 'edited overlay\n' >"$T/insp/cfg/pi-jail/seed/overlay/.pi/agent/AGENTS.md"
	# when: opening with the id unavailable
	status=0
	proj_pj "$T/insp" open foo >"$T/insp/stdout" 2>"$T/insp/stderr" || status=$?
	# then: open proceeds with the saved base and still applies the overlay
	assert_equals "inspect failure does not break open" "0" "$status"
	assert_equals "saved base kept" "image seed" \
		"$(cat "$T/insp/cfg/pi-jail/seed/base/.pi/agent/AGENTS.md")"
	assert_equals "overlay still applied" "edited overlay" \
		"$(cat "$T/insp/shared/home/.pi/agent/AGENTS.md")"
	assert_equals "inspect failure noted" "1" \
		"$(grep -Fc 'cannot identify the pi-jail image' "$T/insp/stderr")"
}

@test "stale extraction leftovers are cleaned from the seed dir" {
	# given: a saved base and leftover temp dirs from an interrupted extract
	PODMAN_OUT="$T/clean.out" out="$T/clean.out"
	mkproj "$T/clean" "$out"
	mkcfg "$T/clean/cfg"
	mkimage "$T/image"
	mkpodman
	proj_pj "$T/clean" open foo >/dev/null 2>&1
	mkdir -p "$T/clean/cfg/pi-jail/seed/.base.new.a1" "$T/clean/cfg/pi-jail/seed/.base.new.b2"
	# when: opening again
	status=0
	proj_pj "$T/clean" open foo >"$T/clean/stdout" 2>"$T/clean/stderr" || status=$?
	# then: the leftovers are gone, base and marker untouched
	assert_equals "cleanup open succeeds" "0" "$status"
	assert_equals "stale leftovers removed" "0" \
		"$(find "$T/clean/cfg/pi-jail/seed" -maxdepth 1 -name '.base.new.*' | wc -l)"
	assert_equals "base intact" "image seed" \
		"$(cat "$T/clean/cfg/pi-jail/seed/base/.pi/agent/AGENTS.md")"
}

@test "open without any seed config still works" {
	# given: no seed dir at all; inspect reports the current image
	PODMAN_OUT="$T/noseed.out" out="$T/noseed.out"
	mkproj "$T/noseed" "$out"
	mkdir -p "$T/noseed/cfg/pi-jail"
	mkimage "$T/image"
	mkpodman
	# when: opening the jail
	status=0
	proj_pj "$T/noseed" open foo >"$T/noseed/stdout" 2>"$T/noseed/stderr" || status=$?
	# then: base and overlay materialize and the home is seeded
	assert_equals "open without seed config succeeds" "0" "$status"
	assert_equals "base extracted" "image seed" \
		"$(cat "$T/noseed/cfg/pi-jail/seed/base/.pi/agent/AGENTS.md")"
	assert_equals "empty overlay materialized" "1" \
		"$([ -d "$T/noseed/cfg/pi-jail/seed/overlay" ] && echo 1 || echo 0)"
	assert_equals "home seeded" "image seed" \
		"$(cat "$T/noseed/shared/home/.pi/agent/AGENTS.md")"
}

@test "home seeding moves from the entrypoint to pj open" {
	# given: stubbed podman argv of a successful open
	PODMAN_OUT="$T/argv.out" out="$T/argv.out"
	mkproj "$T/argv" "$out"
	mkpodman
	mkcfg "$T/argv/cfg"
	# when: opening the jail
	proj_pj "$T/argv" open foo >/dev/null 2>&1
	# then: pj tells the entrypoint the home is already seeded
	assert_equals "open passes home-seeded carrier" "1" \
		"$(grep -cx 'PI_JAIL_HOME_SEEDED=1' "$out")"
}

@test "env section cannot spoof the home-seeded carrier" {
	# given: a project config env section claiming the internal carrier
	PODMAN_OUT="$T/spoof.out" out="$T/spoof.out"
	mkproj "$T/spoof" "$out"
	mkpodman
	printf '[env]\nPI_JAIL_HOME_SEEDED=0\n' >"$T/spoof/pi-jail.conf"
	# when: opening the jail
	status=0
	proj_pj "$T/spoof" open foo >"$T/spoof/stdout" 2>"$T/spoof/stderr" || status=$?
	# then: the reserved variable is rejected before Podman runs
	assert_equals "spoofed carrier rejected" "1" "$status"
	assert_equals "spoof never runs a container" "0" \
		"$([ -e "$out" ] && grep -c '^run$' "$out" || echo 0)"
	assert_equals "spoof diagnostic names the variable" "1" \
		"$(grep -Fc 'PI_JAIL_HOME_SEEDED' "$T/spoof/stderr")"
}
