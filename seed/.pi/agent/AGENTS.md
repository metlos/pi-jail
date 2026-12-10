# Pi-jail agent guidance

You run inside pi-jail: a rootless Podman container, one per project workspace. The jail boundary is deliberate: a
missing capability is absent by design, and a task that needs the host is a host-side task - say what to run, do not
work around it.

## The jail you run in

- Your working directory `/work/ws/<name>` is one jj workspace of the project's single repository, mounted with the
  repo data (`/work/.jj`, `/work/.git`). Every commit is visible and writable; other workspaces' working copies are
  not. That is by design - do not try to "fix" their absence.
- `/home` is this project's jail home: shared by all its workspaces, persisting across jail runs.
- `../../shared/project` entries (dependency dirs, caches) are untracked symlinks into `/work/shared/project`,
  covered by the project's own ignore rules. Expected, not junk.
- Host-adopted toolchains sit at fixed paths under `/opt`, host-managed: updating or installing into them (e.g.
  `rustup update`, `cargo install`) fails by design - that happens on the host.
- Extra host directories, if any were added as project volumes, are announced when the jail opens.

## What stays outside

- The host filesystem, other workspaces, the host's pi-jail configuration, and the `pj` command are invisible. For a
  missing mount, ask the human to run `pj config add -v <src>:<dst>` on the host.
- You hold only virtual keys; real LLM/MCP credentials stay on the host. The gateways are host services reached at
  `host.containers.internal` (the host's loopback).
- `~/.pi/agent/models.json` and `mcp.json` are host-curated copies, replaced on every sync - in-jail edits (e.g.
  `pi mcp add`) are throwaway. Ask for seed changes on the host instead.
- Commit signing is off by design: the human signs landed work on the host - keep signing last.
- Creating a new jj/git repository inside the jail is unsupported.
- Container-layer changes (e.g. `dnf install`) are lost when the jail exits. Install into `/home` or the workspace;
  ask for a recipe adoption for heavyweight shared toolchains.

## Note for the pi-jail installer

Your overlay `AGENTS.md` replaces this base file wholesale on every sync, so merge the jail sections into it if you
keep one. Put your personal rules - coding standards, VCS conventions, communication style - in
`~/.config/pi-jail/seed/overlay/.pi/agent/AGENTS.md`; they apply in every project. Repo-specific guidance belongs in
each repo's tracked `AGENTS.md`, which pi loads on top of this one.
