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
	X="$BATS_TEST_TMPDIR/clean" # clean location: no pj layout above (jj-root fallback tests)
	mkdir -p "$X"
}

workspace_pj() { # workspace_pj DIR ARGS...
	( cd "$1" && "$P" "${@:2}" )
}

open_cwd() { # open_cwd DIR ARGS...
	( cd "$1" && HOME="$T/cwd/home" XDG_CONFIG_HOME="$T/cwd/cfg" PATH="$T/cwd/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" open "${@:2}" )
}

open_sparse() {
	( cd "$R" && HOME="$R/home" XDG_CONFIG_HOME="$R/cfg" PATH="$T:$PATH" "$P" open task1 )
}

@test "pj resolves project root and volume sources from workspace or plain subdir" {
	# given: pj invoked from a workspace (own .jj) or a plain subdir
	# then: root-relative state (pi-jail.conf, mounts) lands at the repo root
	out="$T/root.out"
	mkproj "$T/root" "$out"
	mkdir -p "$T/root/ws/foo/.jj" # real workspaces carry their own .jj
	# when: writing config from inside the workspace
	run workspace_pj "$T/root/ws/foo" config set -v .:/mnt/workspace
	[ "$status" -eq 0 ]
	assert_equals "config from a workspace writes conf at the repo root" "1" \
		"$([ -f "$T/root/pi-jail.conf" ] && echo 1 || echo 0)"
	assert_equals "config from a workspace leaves no conf in the cwd" "0" \
		"$([ -e "$T/root/ws/foo/pi-jail.conf" ] && echo 1 || echo 0)"
	assert_equals "workspace source resolves against invocation dir" "$T/root/ws/foo/.:/mnt/workspace" \
		"$(conf "$T/root" volumes)"
	# when: opening from a plain subdir
	run open_root_subdir
	[ "$status" -eq 0 ]
	assert_equals "open from a subdir mounts the root's workspace" "$T/root/ws/foo:/work/ws/foo:z" \
		"$(vols "$out" | grep -m1 '/work/ws/foo:z')"
	# when: writing relative sources from subdir, then root
	run workspace_pj "$T/root/shared" config set -v project:/work/sp
	[ "$status" -eq 0 ]
	assert_equals "relative -v src resolves against the invocation dir" "$T/root/shared/project:/work/sp" \
		"$(conf "$T/root" volumes)"
	run workspace_pj "$T/root" config set -v shared/project:/work/root
	[ "$status" -eq 0 ]
	assert_equals "root-relative source resolves against invocation dir" "$T/root/shared/project:/work/root" \
		"$(conf "$T/root" volumes)"
}

open_root_subdir() {
	( cd "$T/root/shared" && HOME="$T/root/home" XDG_CONFIG_HOME="$T/root/cfg" PATH="$T/root/bin:$PATH" \
		"$BATS_TEST_DIRNAME/../pj" open foo )
}

@test "pre-init config from an unadopted subdir remains untracked through init" {
	# given: an unadopted repo in a clean location (no pj layout above it)
	mkrepo "$X/plain"
	mkdir -p "$X/plain/deep"
	printf 'project-cache/\n' >"$X/plain/.gitignore"
	(cd "$X/plain" && jj commit -m 'Project ignore baseline') >/dev/null 2>&1
	cp "$X/plain/.gitignore" "$X/plain-original.gitignore"
	# when: config is set from a subdir
	# then: the conf lands at the repo's own root (the jj-root fallback)
	run workspace_pj "$X/plain/deep" config set -v .:/mnt
	[ "$status" -eq 0 ]
	assert_equals "config from a subdir of an unadopted repo uses its jj root" "1" \
		"$([ -f "$X/plain/pi-jail.conf" ] && echo 1 || echo 0)"
	assert_equals "config from a subdir leaves no conf in the cwd" "0" \
		"$([ -e "$X/plain/deep/pi-jail.conf" ] && echo 1 || echo 0)"
	assert_equals "unadopted source resolves against invocation dir" "$X/plain/deep/.:/mnt" \
		"$(conf "$X/plain" volumes)"
	# Both mutation modes must protect config before any jj snapshot, not only after init.
	run workspace_pj "$X/plain" config add -v /tmp:/mnt/extra
	assert_equals "pre-init add succeeds" "0" "$status"
	assert_equals "pre-init config exclusion is idempotent" "1" \
		"$(grep -cxF pi-jail.conf "$X/plain/.git/info/exclude")"
	status=0
	snapshot=$(cd "$X/plain" && jj status) || status=$?
	assert_equals "pre-init snapshot succeeds" "0" "$status"
	assert_equals "pre-init snapshot does not report config" "0" \
		"$(printf '%s\n' "$snapshot" | grep -cF pi-jail.conf)"
	assert_equals "pre-init config remains untracked" "0" \
		"$(cd "$X/plain" && jj file list | grep -cxF pi-jail.conf)"
	cp "$X/plain/pi-jail.conf" "$X/plain-original.conf"
	run workspace_pj "$X/plain" init
	assert_equals "init after pre-init config succeeds" "0" "$status"
	assert_equals "init preserves pre-init config bytes" "0" \
		"$(cmp -s "$X/plain-original.conf" "$X/plain/pi-jail.conf"; echo $?)"
	assert_equals "init does not duplicate pre-init exclusion" "1" \
		"$(grep -cxF pi-jail.conf "$X/plain/.git/info/exclude")"
	(cd "$X/plain" && jj sparse set --clear --add .) >/dev/null 2>&1
	assert_equals "pre-init config leaves tracked gitignore unchanged" "0" \
		"$(cmp -s "$X/plain-original.gitignore" "$X/plain/.gitignore"; echo $?)"
	assert_equals "pre-init config leaves no gitignore diff" "" "$(cd "$X/plain" && jj diff --types .gitignore)"
}

@test "each pre-init write mode protects new config while print is read only" {
	# given: unadopted clean repos with original local excludes
	for mode in set add; do
		R="$X/preinit-$mode"
		mkrepo "$R"
		cp "$R/.git/info/exclude" "$X/exclude-$mode.before"
		# when: printing absent config, then attempting an invalid write
		run workspace_pj "$R" config
		assert_equals "pre-init print without config fails normally ($mode)" "1" "$status"
		assert_equals "pre-init print does not change local exclusion ($mode)" "0" \
			"$(cmp -s "$X/exclude-$mode.before" "$R/.git/info/exclude"; echo $?)"
		run workspace_pj "$R" config "$mode" -v "$R/missing:/mnt"
		assert_equals "pre-init $mode rejects missing source" "1" "$status"
		assert_equals "pre-init invalid $mode does not change exclusion" "0" \
			"$(cmp -s "$X/exclude-$mode.before" "$R/.git/info/exclude"; echo $?)"
		assert_equals "pre-init invalid $mode does not create config" "0" \
			"$([ -e "$R/pi-jail.conf" ] && echo 1 || echo 0)"
		# when: writing valid config and taking a snapshot
		run workspace_pj "$R" config "$mode" -v /tmp:/mnt
		assert_equals "pre-init $mode creates config" "0" "$status"
		status=0
		(cd "$R" && jj status) >/dev/null 2>&1 || status=$?
		assert_equals "pre-init $mode snapshot succeeds" "0" "$status"
		assert_equals "pre-init $mode config untracked after snapshot" "0" \
			"$(cd "$R" && jj file list | grep -cxF pi-jail.conf)"
	done
}

@test "noncolocated repos cannot mutate config but can print it" {
	# given: a native jj repo without safe local excludes; never invent .git
	mkdir -p "$X/noncolocated/.jj/repo"
	for mode in set add; do
		# when: writing with no existing config; keep stdout/stderr separate
		status=0
		( cd "$X/noncolocated" && "$P" config "$mode" -v /tmp:/mnt ) \
			>"$X/native.out" 2>"$X/native.err" || status=$?
		# then: no config, git directory or temp file
		assert_equals "noncolocated $mode fails" "1" "$status"
		assert_equals "noncolocated $mode explains init prerequisite" "1" \
			"$(grep -c 'run pj init' "$X/native.err")"
		assert_equals "noncolocated $mode creates no config" "0" \
			"$([ -e "$X/noncolocated/pi-jail.conf" ] && echo 1 || echo 0)"
		assert_equals "noncolocated $mode creates no git dir" "0" \
			"$([ -e "$X/noncolocated/.git" ] && echo 1 || echo 0)"
		assert_equals "noncolocated $mode creates no config temp file" "0" \
			"$([ -e "$X/noncolocated/.pi-jail.conf.tmp" ] && echo 1 || echo 0)"
	done
	# when: config already exists, printing is read only and writes still fail
	printf '[volumes]\n/tmp:/mnt\n' >"$X/noncolocated/pi-jail.conf"
	cp "$X/noncolocated/pi-jail.conf" "$X/noncolocated-original.conf"
	run workspace_pj "$X/noncolocated" config
	assert_equals "noncolocated print still succeeds" "0" "$status"
	assert_equals "noncolocated print returns config" "/tmp:/mnt" "$output"
	assert_equals "noncolocated print creates no git dir" "0" \
		"$([ -e "$X/noncolocated/.git" ] && echo 1 || echo 0)"
	for mode in set add; do
		run workspace_pj "$X/noncolocated" config "$mode" -v /tmp:/other
		assert_equals "noncolocated $mode with existing config fails" "1" "$status"
		assert_equals "noncolocated $mode preserves existing config" "0" \
			"$(cmp -s "$X/noncolocated-original.conf" "$X/noncolocated/pi-jail.conf"; echo $?)"
	done
}

@test "workspace resolution is invocation-dir aware" {
	# given: pj open invoked from inside a workspace or from ws/
	# then: '.' and sibling paths resolve around the cwd; bare names still resolve as before
	out="$T/cwd.out"
	mkproj "$T/cwd" "$out"
	mkdir -p "$T/cwd/ws/foo/deep" "$T/cwd/ws/bar"
	# when: opening by relative path from different directories
	run open_cwd "$T/cwd/ws/foo" .
	[ "$status" -eq 0 ]
	assert_equals "open . inside a workspace mounts it" "$T/cwd/ws/foo:/work/ws/foo:z" \
		"$(vols "$out" | grep -m1 '/work/ws/foo:z')"
	run open_cwd "$T/cwd/ws/foo/deep" .
	[ "$status" -eq 0 ]
	assert_equals "open . deep inside a workspace mounts it" "$T/cwd/ws/foo:/work/ws/foo:z" \
		"$(vols "$out" | grep -m1 '/work/ws/foo:z')"
	run open_cwd "$T/cwd/ws/bar" ../foo
	[ "$status" -eq 0 ]
	assert_equals "open ../sibling from a workspace mounts the sibling" "$T/cwd/ws/foo:/work/ws/foo:z" \
		"$(vols "$out" | grep -m1 '/work/ws/foo:z')"
	run open_cwd "$T/cwd/ws" foo
	[ "$status" -eq 0 ]
	assert_equals "open bare name from ws/ mounts it" "$T/cwd/ws/foo:/work/ws/foo:z" \
		"$(vols "$out" | grep -m1 '/work/ws/foo:z')"
	run open_cwd "$T/cwd/ws/bar" .
	[ "$status" -eq 0 ]
	assert_equals "open . in another workspace mounts that one" "$T/cwd/ws/bar:/work/ws/bar:z" \
		"$(vols "$out" | grep -m1 '/work/ws/bar:z')"
	run open_cwd "$T/cwd/ws/bar" ws/foo
	assert_equals "open ws/name from a workspace exits 0 (name fallback)" "0" "$status"
	assert_equals "open ws/name from a workspace still resolves (name fallback)" \
		"$T/cwd/ws/foo:/work/ws/foo:z" "$(vols "$out" | grep -m1 '/work/ws/foo:z')"
	run open_cwd "$T/cwd" .
	assert_equals "open . at the root dies (root is not a workspace)" "1" "$status"
}

@test "pj drop owns only workspace and leaves project config intact" {
	# given: a workspace and config whose bytes must survive a drop
	mkrepo "$T/c5"
	adopt "$T/c5"
	(cd "$T/c5" && jj workspace add --colocate ws/volumes) >/dev/null 2>&1
	printf '# keep\r\n[volumes]\r\n/tmp:/mnt\r\n[env]\r\nKEEP=value\r\n[path-prepend]\r\n/keep' \
		>"$T/c5/pi-jail.conf"
	cp "$T/c5/pi-jail.conf" "$T/c5/original.conf"
	# when: dropping workspace named like a section
	run workspace_pj "$T/c5" drop --force volumes
	# then: only workspace is removed
	assert_equals "drop volumes succeeds" "0" "$status"
	assert_equals "drop leaves entire config byte-for-byte" "0" \
		"$(cmp -s "$T/c5/original.conf" "$T/c5/pi-jail.conf"; echo $?)"
	assert_equals "drop removes workspace" "0" "$([ -d "$T/c5/ws/volumes" ] && echo 1 || echo 0)"
	rm "$T/c5/pi-jail.conf"
	(cd "$T/c5" && jj workspace add --colocate ws/foo) >/dev/null 2>&1
	run workspace_pj "$T/c5" drop --force foo
	assert_equals "drop without config succeeds" "0" "$status"
	assert_equals "drop creates no config" "0" "$([ -e "$T/c5/pi-jail.conf" ] && echo 1 || echo 0)"
}

@test "init adopts clean repo; uninit preserves host-owned global config" {
	# given: a fresh repo in a clean location (no pj layout above it)
	R=$X/init
	mkrepo "$R"
	printf 'project-cache/\n' >"$R/.gitignore"
	(cd "$R" && jj commit -m 'Project ignore baseline') >/dev/null 2>&1
	# when: pj init adopts it
	run workspace_pj "$R" init
	[ "$status" -eq 0 ]
	# then: root narrowed and layout dirs exist
	assert_equals "init narrows the root" "ws" "$(cd "$R" && jj sparse list)"
	assert_equals "init creates the layout" "1" \
		"$([ -d "$R/ws" ] && [ -d "$R/shared" ] && echo 1 || echo 0)"
	# Given host-owned global config, uninit must retain it outside VCS snapshots.
	config='[env]
PROJECT_TOKEN=host-owned
[path-prepend]
/home/project tools/bin
[volumes]
/tmp:/mnt/tmp'
	printf '%s\n' "$config" >"$R/pi-jail.conf"
	run workspace_pj "$R" uninit
	assert_equals "uninit with global config succeeds" "0" "$status"
	assert_equals "uninit preserves global config contents" "$config" "$(<"$R/pi-jail.conf")"
	assert_equals "uninit retains config exclusion" "1" "$(grep -cxF pi-jail.conf "$R/.git/info/exclude")"
	assert_equals "uninit still removes ws exclusion" "0" "$(grep -cxF ws/ "$R/.git/info/exclude")"
	assert_equals "uninit still removes shared exclusion" "0" "$(grep -cxF shared/ "$R/.git/info/exclude")"
	status=0
	snapshot=$(cd "$R" && jj status) || status=$?
	assert_equals "next snapshot after uninit succeeds" "0" "$status"
	assert_equals "next snapshot does not add config to status" "0" \
		"$(printf '%s\n' "$snapshot" | grep -cF pi-jail.conf)"
	status=0
	files=$(cd "$R" && jj file list) || status=$?
	assert_equals "file list after uninit succeeds" "0" "$status"
	assert_equals "global config stays untracked after snapshot" "0" \
		"$(printf '%s\n' "$files" | grep -cxF pi-jail.conf)"
	assert_equals "uninit leaves project gitignore contents unchanged" "project-cache/" "$(<"$R/.gitignore")"
	assert_equals "uninit leaves no tracked gitignore changes" "" "$(cd "$R" && jj diff --types .gitignore)"
}

@test "full-checkout look-alike inside adopted repo is not a root" {
	# given: a full-checkout repo with ws/ dir nested in an adopted root
	R=$X/lookalike
	mkrepo "$R"
	adopt "$R"
	D=$R/inner
	mkrepo "$D"
	mkdir "$D/ws"
	# when: config is set from inside it
	run workspace_pj "$D" config set -v /tmp:/mnt
	[ "$status" -eq 0 ]
	# then: adopted root above wins - layout look-alike is not a root
	assert_equals "a full-checkout look-alike is not a root" "1" \
		"$([ -f "$R/pi-jail.conf" ] && echo 1 || echo 0)"
	assert_equals "no conf at the look-alike" "0" "$([ -e "$D/pi-jail.conf" ] && echo 1 || echo 0)"
}

@test "pj new accepts ws/name argument form" {
	# given: adopted repo; ws/name path resolution misses, so ws_name falls back to name form
	R=$T/newform
	mkrepo "$R"
	adopt "$R"
	# when: creating a workspace with ws/name
	run workspace_pj "$R" new ws/task1
	# then: no unbound local; workspace exists
	assert_equals "new accepts the ws/name form" "0" "$status"
	assert_equals "new ws/name creates the workspace" "1" "$([ -d "$R/ws/task1" ] && echo 1 || echo 0)"
}

@test "new bases on described history, not the vacuous root @" {
	# given: adopted repo whose root @ is vacuous on top of described history
	R=$T/graph
	mkrepo "$R"
	(cd "$R" && echo base >base && jj commit -m base) >/dev/null 2>&1
	adopt "$R"
	# when: creating workspace
	run workspace_pj "$R" new task1
	[ "$status" -eq 0 ]
	# then: it should sit on described history instead of vacuous root @ (known baseline failure)
	assert_equals "new bases on described history, not the vacuous root @" \
		"$(cd "$R" && jj log -r @- --no-graph -T commit_id)" \
		"$(cd "$R/ws/task1" && jj log -r @- --no-graph -T commit_id)"
}

@test "uninit restores a dropped workspace's landed work" {
	# given: workspace with landed work; recreate graph fixture independently of its baseline check
	R=$T/graph
	mkrepo "$R"
	(cd "$R" && echo base >base && jj commit -m base) >/dev/null 2>&1
	adopt "$R"
	(cd "$R" && "$P" new task1) >/dev/null 2>&1
	(cd "$R/ws/task1" && echo work >work && jj commit -m work1) >/dev/null 2>&1
	# when: dropping workspace and unadopting repo
	(cd "$R" && "$P" drop task1) >/dev/null 2>&1
	(cd "$R" && "$P" uninit) >/dev/null 2>&1
	# then: landed work should appear in restored root (known baseline failure)
	assert_equals "uninit restores a dropped workspace's landed work" \
		"1" "$([ -f "$R/work" ] && echo 1 || echo 0)"
}

@test "new includes unlanded work and bases on a described root marker" {
	# given: adopted repo whose root @ still holds unlanded work
	R=$T/wip
	mkrepo "$R"
	(cd "$R" && echo base >base && jj commit -m base) >/dev/null 2>&1
	(cd "$R" && echo wip >wip) >/dev/null 2>&1
	adopt "$R"
	# when: creating workspace
	run workspace_pj "$R" new task
	[ "$status" -eq 0 ]
	# then: it starts on root's unlanded work, not beside it
	assert_equals "new includes the root's unlanded work" \
		"1" "$([ -f "$R/ws/task/wip" ] && echo 1 || echo 0)"
	# given: adopted repo whose empty root @ carries a description
	R=$T/marker
	mkrepo "$R"
	(cd "$R" && echo base >base && jj commit -m base) >/dev/null 2>&1
	(cd "$R" && jj describe -m marker) >/dev/null 2>&1
	adopt "$R"
	# when: creating workspace
	run workspace_pj "$R" new task
	[ "$status" -eq 0 ]
	# then: bases on described marker commit
	assert_equals "new bases on a described (empty) root @" \
		"$(cd "$R" && jj log -r @ --no-graph -T commit_id)" \
		"$(cd "$R/ws/task" && jj log -r @- --no-graph -T commit_id)"
}

@test "open heals sparse workspace but fails to rematerialize files" {
	# given: a workspace narrowed by a stray `jj sparse set` run inside it
	# (patterns are workspace-root-relative, so nothing matches, materialized files vanish)
	R=$T/sparse
	mkrepo "$R"
	(cd "$R" && echo base >base && jj commit -m base) >/dev/null 2>&1
	adopt "$R"
	(cd "$R" && jj workspace add --colocate ws/task1) >/dev/null 2>&1
	(cd "$R/ws/task1" && jj sparse set --clear --add .) >/dev/null 2>&1 # pj new's reset
	(cd "$R/ws/task1" && jj sparse set --clear --add ws) >/dev/null 2>&1 # the accident
	assert_equals "stray narrow empties the workspace" "0" \
		"$([ -e "$R/ws/task1/base" ] && echo 1 || echo 0)"
	printf '#!/bin/sh\nexit 0\n' >"$T/podman"
	chmod +x "$T/podman"
	mkdir -p "$R/home" "$R/cfg/pi-jail" "$R/shared/project"
	: >"$R/cfg/pi-jail/jail.env"
	for f in models.json mcp.json settings.json; do : >"$R/cfg/pi-jail/$f"; done
	# when: opening jail
	run open_sparse
	# then: sparse pattern heals before Podman and files rematerialize (known baseline failure)
	assert_equals "open succeeds on a narrowed workspace" "0" "$status"
	assert_equals "open heals the sparse pattern" "." \
		"$(cd "$R/ws/task1" && HOME="$R/home" XDG_CONFIG_HOME="$R/cfg" jj sparse list)"
	assert_equals "open rematerializes the files" "1" \
		"$([ -f "$R/ws/task1/base" ] && echo 1 || echo 0)"
}
