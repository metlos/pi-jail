# Pi jail

Runs a preconfigured Pi coding agent in a "jail" preventing it from wreaking havoc in your home.

1. Build the image:

```
podman build . -t pi-jail:latest
```

2. Copy the `./pj` script to your path (do not keep it inside an adopted repo - the root is dematerialized by
   `pj init`).

Set up the person configuration - LLM gateway and MCP gateways (see [Person configuration](#person-configuration)) -
and, optionally, copy the tool recipes you want (see [Tool recipes](#tool-recipes)):

```
podman pull docker.io/maximhq/bifrost:latest
```

4. Adopt a project (from its jj repo root):

```
pj init
```

`pj init` adopts the repo in place and turns the root into a bare-ish host: project files live in commits and
workspaces, not on disk at the root.

```
<PROJECT_DIR>           # jj repo (colocated), adopted in place
|- shared/home          # jail home: seeded pi state, persists across runs
|- shared/project       # filled into workspaces by symlink (node_modules, ...)
|- ws/<name>            # colocated jj workspaces
```

5. Create a workspace and open the agent in it:

```
pj new ws/mytask
pj open ws/mytask
```

Workspace arguments accept both the bare name and the `ws/` path (`pj open mytask`, `pj open ws/mytask`) - the path form
is what shell completion offers. They are also invocation-dir aware: from inside `ws/mytask`, `pj open .` opens that
workspace, and from `ws/`, `pj open mytask` resolves the same as from the root.

- `pj new <name>` - create workspace `ws/<name>` at the root's current state and symlink `shared/project` entries into
  it
- `pj fill <name>` - symlink new `shared/project` entries into a workspace
- `pj drop [--force] <name>` - remove a workspace; refuses while it has unlanded work in its working copy (`--force`
  overrides; the working copy is snapshotted into a commit before removal either way). Does not remove project config.
- `pj config` - print project-wide volumes only
- `pj config set [-v <src>:<dst>[:<opts>]]... [-e <NAME>=<value>]... [-p <dir>[:<dir>...]]... [-H <name>:<addr>]...` -
  replace selected config sections
- `pj config add [-v <src>:<dst>[:<opts>]]... [-e <NAME>=<value>]... [-p <dir>[:<dir>...]]... [-H <name>:<addr>]...` -
  append to selected sections
- `pj uninit [--force]` - remove every workspace and restore a plain full checkout at the repo root, advanced to the
  workspaces' landed work (merged when several diverged); refuses while any workspace has unlanded work (`--force`
  overrides; the working copies are snapshotted and kept either way). `shared/` is left behind - `rm -rf shared` once
  you no longer need the jail home and the shared entries. `pi-jail.conf` is kept and remains locally excluded from VCS
- `pj open <name> [args...]` - run the pi coding agent in the workspace's jail
- `pj debug <name>` - start a shell in the workspace's jail
- `pj exec <name> <cmd> [args...]` - run a single command in the workspace's jail, non-interactively (same mounts and
  environment as `pj open`)
- `pj resync` - re-seed the project's jail home from the person config seed (base + overlay, see below) without opening
  a jail
- `pj prepare [-v <src>:<dst>[:opts]]... <cmd> [args...]` - run a command in a throwaway container outside any project:
  only the given mounts, no jail context (no workspace, repo, jail home, or config files), no host-loopback mapping;
  used by recipes to prepare shared host-side tool stores
- `pj inject` - list the tool recipes in the user's recipe directory
- `pj inject <name> [args...]` - run a tool recipe (see [Tool recipes](#tool-recipes)); `--verify <name>` additionally
  verifies the adoption in a workspace's jail (`pj inject go --verify mytask`)

`shared/project` entries land in workspaces as untracked symlinks. They are expected to be covered by the repo's own
ignore rules (e.g. `node_modules` in `.gitignore`); entries that are not ignored show up as uncommitted changes in the
workspaces.

## How the jail works

`pj open <worktree>` runs the container with five project mounts: the workspace at `/work/ws/<worktree>` (the working
directory), the repo data at `/work/.jj/repo` and `/work/.git` (the workspace must write there to commit),
`shared/project` at `/work/shared/project` (behind the `../../shared/project` symlinks) and `shared/home` as `/home`.
Every relative reference from the worktree - its `.jj`/`.git` pointers, the shared symlinks - resolves exactly like on
the host, so jj, git and the shared entries all work inside the jail. The jail boundary is one workspace plus the
repository: the agent can read and write its own working copy and every commit (all workspaces share one repository, so
landed work of other workspaces is visible by design), but never sees other workspaces' working copies, the repo root,
or anything outside the project - except [project-wide volumes](#project-volumes), if any; those are mounted into every
workspace jail.

The host's jj/git user config (`~/.config/jj`, `~/.gitconfig`, `~/.config/git`, whichever exist) is mounted into the
jail read-only, with one writable jj exception below. These mounts preserve the usual identity, aliases and ignores -
the jail home is per-project and would otherwise leave them unconfigured. Includes stored inside those dirs work;
includes pointing elsewhere do not (git silently ignores them, jj errors out) - mount such dirs via
[project-wide volumes](#project-volumes) if needed. Signing keys never enter the jail: if your config signs commits,
shadow it with repo-local config (`git config --file .git/config commit.gpgsign false`,
`jj config set --repo signing.behavior drop`, both set on the host) and sign when landing work to main on the host -
keep signing last, an in-jail rewrite of a signed commit drops its signature.

Before `pj open`, `pj debug`, or `pj exec` starts Podman, host jj runs `jj config path --repo` from the project root.
This initializes missing secure repo-config state: it may create the host jj config directory, a repo config ID, and
metadata even when no `config.toml` exists. Initialization or path validation failure aborts before Podman. Config paths
use `${XDG_CONFIG_HOME:-$HOME/.config}` on the host.

The host-resolved repo-config directory is mounted at `/home/.config/jj/repos/<id>` with `rw,z`, beneath the jj parent
mount at `/home/.config/jj` with `ro,z`. Git config mounts remain `ro,z`; the whole `jj/repos/` directory is never
mounted writable. The returned path must name `jj/repos/<20 hex chars>/config.toml`, and its existing parent directory
must resolve to the canonical repos root plus that same ID, not an alias to another directory. This narrow mount lets jj
write its secure metadata and repo config. Newly created in-jail repos are unsupported: they need new config directories
beneath the read-only parent.

This is not strict repository-to-config isolation. The jail can change `.jj/repo/config-id`, and host jj may adopt a
substituted sibling ID, including when its metadata points to a removed repo or a temporary probe fails. Host jj can
modify sibling metadata before path validation, and a retained sibling ID selects that sibling's config directory for
the writable mount. Config changes made in the jail affect later host jj behavior. This residual risk is accepted for
now; stronger isolation requires a trusted host-owned association rather than trusting jail-writable state.

Requires rootless podman (`--userns=keep-id` maps your uid into the container) and SELinux relabeling of the mounted
trees (`:z`). Needs jj >= 0.46 (colocated workspaces) and git >= 2.42.

## Project volumes

Project-wide host directories can be mounted into every workspace jail - useful for shared reference repos, datasets, or
a tool cache. The list is persisted in host-owned `pi-jail.conf` at the repo root (locally excluded from VCS and not
mounted into the jail, so the agent cannot edit its own config):

```
pj config set -v ~/refs/big-monorepo:/refs:ro -v ~/.cache/pip:/cache
pj open mytask
```

Each `-v` takes a Podman volume spec `<src>:<dst>[:<opts>]`. `pj config` prints the list, `pj config set` replaces it,
and `pj config add` appends to it. `pj open` and `pj debug` mount the volumes in every workspace and announce them on
startup. Volume sources must exist; relative CLI source paths resolve from the invocation directory. Options such as
`ro` and `:z` are preserved. Volumes follow fixed project mounts in listed order, so they can shadow them (including
`/home` and `/work/...`).

The `[volumes]` section uses one `<src>:<dst>[:<opts>]` volume spec per line; `#` comments and blank lines are skipped.
`:z` is not added automatically and persistently relabels the host directory, so add it only when SELinux enforcing
blocks access.

## Project environment

The same host-owned `pi-jail.conf` supports project-wide `[env]`, `[path-prepend]`, `[volumes]`, and `[hosts]`
sections, shared by `pj open` and `pj debug`. For example:

```
[env]
GOTOOLCHAIN=auto
JAVA_HOME=/home/tools/jdk

[path-prepend]
/home/tools/jdk/bin
/home/.local/bin

[volumes]
/host/data:/data:ro,z
```

Environment names must match `[A-Za-z_][A-Za-z0-9_]*`; `PI_JAIL_PATH_PREPEND` is reserved for internal use. Environment
values are literal: `pj` does no quote removal, interpolation, or evaluation (`$HOME` and `~` stay literal). Empty
values and embedded `=` are allowed; CR and newline values are rejected. Project values override same-name entries from
`~/.config/pi-jail/jail.env`, and the last duplicate `NAME` wins. Set `PATH` with `[path-prepend]`, not `[env]`: list
absolute container directories, one per line, without `:`. Earlier entries take precedence, followed by the image's
existing `PATH`; directories may not exist in the jail yet.

CLI `-e`/`--env NAME=value` and `-p`/`--path DIR:DIR` options repeat and mix with `-v`/`--volume`. Quote shell
metacharacters such as `$` and spaces when needed: the caller shell acts before `pj`, which does no further expansion.
For example:

```
pj config set -e GOTOOLCHAIN=auto -e JAVA_HOME=/home/tools/jdk -p '/home/my tools/bin:/opt/bin'
pj config add -e JAVA_HOME=/opt/jdk -p /opt/jdk/bin
```

Each `-p` takes colon-separated absolute jail directories, with no empty components; spaces are allowed, and directories
need not exist on the host. In the file, `[path-prepend]` remains one directory per line. `set` replaces each selected
section entirely; `add` appends selected sections, with new path entries after existing prefixes. Mixed updates are
validated fully before one atomic config replacement; startup uses the same validation. Concurrent config writes are not
serialized.

Keep `pi-jail.conf` untracked, host-owned, and outside the jail; keep pi-jail-specific setup/instructions out of
downstream VCS. Keep user-wide `~/.config/pi-jail/jail.env` for gateway virtual keys.

## Project host mappings

`pj config add -H <name>:<addr>` (long `--host`) appends a line to the project's `pi-jail.conf` under a new
`[hosts]` section. Every jail of the project - `pj open`, `pj exec`, `pj debug` - then passes one Podman
`--add-host <name>:<addr>` per entry, in config order:

```
pj config add -H db.internal:10.0.0.5 -H api.crc.testing:host.containers.internal
pj open mytask
```

`<addr>` is either a literal IP (v4 or v6, validated by Podman at container start) or the symbolic word
`host.containers.internal`. That name is the one constant every jail already defines: `pj` maps the host's loopback
to the fixed link-local address `169.254.1.3` (`pasta --map-host-loopback`) and repoints `host.containers.internal`
there, so the name always means "the host, as reachable from the jail". Using it as `<addr>` in a `[hosts]` entry
pins a name to the host loopback without spelling out the IP.

Podman copies the host's `/etc/hosts` into every jail; `[hosts]` entries are added before that copy, and the first
match in `/etc/hosts` wins. A `[hosts]` entry therefore shadows a same-name entry the host already resolves - the
fix for names like `api.crc.testing` that the host binds to `127.0.0.1`, which inside the jail would otherwise
resolve to the jail itself. There are no wildcards: each name needs its own entry. `pj config add` never drops
existing `[hosts]` entries (merge semantics, like the other sections), and a malformed stored entry fails loudly at
jail start.

## Tool recipes

A recipe is an executable script that adopts a host tool into a project's jail - it discovers the tool on the host,
writes the project config via `pj config add` (volumes, `[env]`, `[path-prepend]`, `[hosts]`), and can verify the
result inside a workspace's jail. Recipes are host-side: they configure the jail, they never run inside it. The
repository ships them in `recipes/`; copy the ones you want to `~/.config/pi-jail/recipes/` (same model as copying
`pj` to your `PATH`).

```
pj inject            # list recipes found in ~/.config/pi-jail/recipes
pj inject go         # adopt the host Go installation into this project
pj inject go --verify ws/mytask   # then verify it inside the mytask jail
```

A recipe runs from the project root with its remaining arguments and full control of its own prompts; it calls `pj`
itself, so it can check `pj config` output before writing or skip an already-adopted tool. `--verify <name>` selects a
workspace for verification: `pj` exports `PI_JAIL_VERIFY_WS=<name>` and the recipe runs its checks there via `pj exec`
(non-interactive single command in the workspace's jail). Without `--verify`, no verification runs. A failed
verification keeps the written config and prints how to diagnose it (`pj config`, `pj debug <name>`).

Recipes are ordinary host executables called with no arguments beyond what `pj inject` passes: read one before running
it, and prefer recipes you audited. The shipped `go` recipe mounts one verified host GOROOT read-only at `/opt/go`,
prepends `/opt/go/bin` to the jail `PATH`, sets `GOTOOLCHAIN=local`, refuses mutable version-manager aliases, and asks
before writing. The shipped `golangci-lint` recipe mounts the realpath-resolved host binary read-only at
`/opt/golangci-lint/golangci-lint` and prepends `/opt/golangci-lint` to the jail `PATH` (the image's default PATH does
not cover `/usr/local/bin`), requires the `go` recipe first (the linter drives the adopted `/opt/go` for package
loading), refuses mutable version-manager aliases and non-static binaries, and asks before writing. The shipped `helm`
recipe mounts the realpath-resolved host binary read-only at `/opt/helm/helm` and prepends `/opt/helm` to the jail
`PATH`; it refuses non-static binaries (upstream release builds are static, distro packages are not), and asks before
writing.

The shipped `rust` recipe adopts the host's rustup-managed Rust. It mounts the host's `RUSTUP_HOME` read-only at
`/opt/rustup` - every installed toolchain is visible, and the host default, `cargo +<toolchain>` and project
`rust-toolchain.toml` files all dispatch exactly as on the host - and the host's `CARGO_HOME` writable at `/opt/cargo`,
so the registry (downloaded crates, git checkouts) and cargo's package-cache lock are shared between the host and every
jail: dependencies are downloaded once, and concurrent cargo runs across jails serialize correctly on the same lock
file. Two read-only shadows inside `/opt/cargo` keep the jail from poisoning the host: `bin/` (rustup shims and
host-installed tools like `cargo-binstall`) and `config.toml` when the host has one - `cargo install` inside the jail
therefore fails by design; install host-side and every project sees the tool. Toolchain management (`rustup update`,
`component add`, installing a `rust-toolchain.toml`-requested version) stays host-side: `RUSTUP_HOME` is read-only, so
these fail inside the jail - run them on the host and retry. Rust builds stay huge but private: `target/` directories
remain per-workspace by design, so concurrent builds and test runs in different workspaces of one project do not block
each other on cargo's target-dir lock. The recipe requires a rustup on the host (a plain distro rustc/cargo pair without
rustup is adopted with a private, non-shared registry instead), refuses mutable version-manager alias paths, and asks
before writing.

The shipped `crc` recipe adopts the host's `oc` for working against a local OpenShift Local (CRC) cluster. It
takes `oc` from CRC's own bundle at `~/.crc/bin/oc/oc` - the version CRC manages for the cluster it runs - falling
back to the host `PATH` only when the bundle is absent, requires a native Linux ELF binary, and mounts it read-only at
`/opt/oc/oc` with `/opt/oc` prepended to the jail `PATH`. It composes a kubeconfig from CRC's own state only -
`~/.crc/machines/crc/kubeconfig`, minified to the `crc-admin`/`kubeadmin` context - never from `~/.kube/config` -
and prepares it once into the user-wide tool store `~/.local/share/pi-jail/tools/crc` (the same store model as the
yamllint recipe). Every adopting project mounts that store read-only at `/home/.kube`: inside the jail that is
`$HOME/.kube/config`, `oc`'s default lookup, so no `KUBECONFIG` env is needed, and the read-only mount makes
`oc login`/`oc config` fail by design inside the jail - the store is the only writer. The project itself receives
only `pi-jail.conf` entries (the `oc` mount, the `PATH` prepend, the store mount, and the `[hosts]` mapping
`api.crc.testing:host.containers.internal`, so the kubeconfig's server URL `https://api.crc.testing:6443` resolves
to the host loopback inside the jail - see [Project host mappings](#project-host-mappings)): removing those entries
uninstalls the recipe from the project. Adopting further projects reuses the prepared store and needs no running
cluster; after recreating the CRC VM delete the store directory and rerun the recipe to recompose, since the
`kubeadmin` credentials change with every fresh cluster. App routes (`*.apps-crc.testing`) are not covered: each
route name needs its own `pj config add -H` entry, e.g.
`console-openshift-console.apps-crc.testing:host.containers.internal`.

Some tools cannot be adopted from the host at all - Python tools like yamllint are bound to their interpreter's
site-packages, so a host binary mount would not run in the jail. The shipped `yamllint` recipe instead prepares a
self-contained shared store once (`uv tool install` with a uv-managed Python interpreter, via `pj prepare`) under
`~/.local/share/pi-jail/tools/yamllint`, then every project mounts that store read-only at the fixed path
`/opt/yamllint` (the absolute shebangs inside it resolve because the path never changes). The store is independent of
any single jail and of the image's Python; upgrading means deleting the store and re-running the recipe.

The shipped `nvim` recipe prepares an nvim + LuaJIT + LuaRocks toolchain the same way, for developing and testing neovim
plugins inside the jail (the editor itself stays outside). Nothing is adopted from the host: `pj prepare --root` runs
`dnf --installroot` at the jail image's Fedora into `~/.local/share/pi-jail/tools/nvim`, so versions and ABI match the
image for the store's lifetime (frozen until deleted and re-run, like yamllint); luarocks is installed with
`rpm --nodeps` because its packaged `gcc` requirement is pointless there - the image's own gcc builds rocks. Every
project mounts the store read-only at `/opt/nvim`, plus one file outside it: nvim's lpeg dependency is a `DT_NEEDED`
with an absolute path (`/usr/lib64/lua/5.1/lpeg.so`) that no environment variable can redirect, so the store's copy is
mounted onto that exact path. All other relocation shims live in wrappers the store ships: `wrappers/nvim` carries its
own `LD_LIBRARY_PATH` (a dedicated dir of symlinks to nvim's non-image libraries only - a whole `usr/lib64` would shadow
the image's glibc for nvim's subprocesses), `VIMRUNTIME`, and the parser dir on `runtimepath` (tree-sitter lookup uses
nvim's compiled-in absolute path); `wrappers/luarocks` runs the LuaRocks program under the store's lua with store paths
and `--lua-dir` baked in (Fedora's packaged wrapper hardcodes `/usr` paths and drives PUC lua-5.1, not nvim's LuaJIT).
`wrappers/stylua` is the upstream release binary (static musl build, so no store or image libraries): Fedora does not
package stylua and it is not a rock, so the release zip is the official channel. The adoption adds
`LUA_PATH`/`LUA_CPATH` pointing at `/home/.luarocks`, so `luarocks --local install <rock>` and `require` from nvim,
luajit, and plugin tests just work; rocks stay per-project in the jail home.

`pj prepare [-v <src>:<dst>[:opts]]... <cmd> [args...]` runs a command in a throwaway container with only the given
mounts - no workspace, repo, jail home, or person configuration, and no host-loopback mapping (a prepare container
fetches from the network but must not reach host-loopback services). It runs from anywhere, not just project roots;
recipes use it to prepare shared host-side tool stores before adopting them per project. The container gets a throwaway
`HOME=/tmp`: the image's own `/home` is root-owned, and prepare containers keep persistent state in their mounted
stores, never in a home directory.

`pj prepare --root` runs the same throwaway container but maps the default user namespace instead of `keep-id`, so the
command runs as root inside the container. This is still rootless podman: container root maps to your host user, so it
gains no host privilege - it only lets tools that insist on euid 0 work, package managers chowning files into a mounted
store (`dnf --installroot`, `apk --root`). Everything else about prepare is unchanged: only the given mounts, no jail
context, no loopback mapping, throwaway `HOME`. Recipes that build stores as plain user (like `yamllint`) do not need
it.

It is useful whenever host-side state needs to be built with the jail image's tools (its `uv`, compilers, linkers)
without belonging to any one project: bootstrapping a shared tool store that several projects then mount read-only,
pre-building dependencies once instead of per project, or running one-off commands in the image outside a jail. It is
not a way to run arbitrary workloads with jail privileges - it has fewer mounts and no jail credentials on purpose.

## Person configuration

The agent never sees a real API key - LLM or MCP - and nothing person-specific lives in the image or the repo.
Everything person-specific is a bundle in `~/.config/pi-jail/`, injected at `podman run` time:

| file          | contents                                                 | consumed by                      |
| ------------- | -------------------------------------------------------- | -------------------------------- |
| `config.json` | LLM gateway: providers, virtual key                      | gateway service                  |
| `bifrost.env` | real LLM API keys + the jail's virtual key               | gateway service, your shell      |
| `jail.env`    | virtual LLM keys                                         | jail environment                 |
| `mcp.env`     | real MCP credentials                                     | host MCP services                |
| `seed/`       | jail home seed: `base/` from the image, `overlay/` yours | jail (copied into `shared/home`) |

The config root holds what the host services and the jail environment read; everything that lands in the jail home, pi
configuration included, lives in `seed/overlay`:

| file in `seed/overlay/.pi/agent/` | contents                                                    |
| --------------------------------- | ----------------------------------------------------------- |
| `models.json`                     | model list: providers at the gateway, `$VAR` keys, metadata |
| `mcp.json`                        | MCP servers: URL entries (host) or stdio (in-jail)          |
| `settings.json`                   | pi settings incl. the default model                         |

- `models.json` and `mcp.json` are replaced on every `pj open`/`pj resync`, so the host copy stays the source of truth;
  an edit made inside the jail (e.g. `pi mcp add`) lasts only until the next sync of that project.
- `settings.json` is pi runtime state (`defaultModel`, theme): the overlay copy seeds only a home without one (first
  run, or after deleting `shared/home/.pi/agent/settings.json`); afterwards only its `packages` merge in, so runtime
  changes stay contained in the project.
- The `seed/` directory seeds every jail home (`shared/home`) in two layers. `seed/base` is the image's built-in seed,
  saved (and refreshed on image change, tracked by `seed/.base-id`) on every `pj open` - never edit it by hand.
  `seed/overlay` is yours: put files there to override the base (`pj` creates both on first use). Every `pj open`
  applies base then overlay onto `shared/home`: seed files replace their home copies (delete a home file to get the seed
  version back; read-only copies are replaced too, home symlinks are replaced, never followed), home-only files survive,
  and pi runtime state is spared - `settings.json` is merged (package declarations from base and overlay join the home
  copy), `trust.json` and `models-store.json` keep what the runtime wrote. Deletions in the seed do not propagate to
  existing homes. Entries directly in `seed/` (besides `base`, `overlay`, `.base-id`) are rejected with a diagnostic.
- After a rebuild changed the image seed, diff your overlays against the new base with your usual tools
  (`diff -r ~/.config/pi-jail/seed/{base,overlay}`) and adapt them; the next `pj open` applies the result.
- Seed symlinks are resolved on the host against your home, so an overlay entry can point at files you keep elsewhere
  (e.g. `~/.pi/agent/AGENTS.md`): the jail home gets a copy of the target's content, refreshed on every sync. A dangling
  symlink fails the open with a diagnostic.
- `pj resync` re-applies the seed onto `shared/home` without opening a jail - running jails see `shared/home`
  live-mounted, so a `/reload` inside picks the changes up without a restart.
- `pj` maps the host loopback into the jail (`pasta --map-host-loopback`), because rootless podman blocks loopback by
  default. The proxy and the host MCP services all bind loopback and are reached as `host.containers.internal`.
  Tradeoff: every host loopback service becomes reachable from the jail.
- The jail only ever receives virtual keys and service URLs - real keys (LLM or MCP) never enter it.

Setup:

```
mkdir -p ~/.config/pi-jail/seed/overlay/.pi/agent ~/.config/systemd/user
cp proxy/config.json.example ~/.config/pi-jail/config.json
for f in models settings mcp; do
  cp proxy/$f.json.example ~/.config/pi-jail/seed/overlay/.pi/agent/$f.json
done
cp proxy/jail.env.example ~/.config/pi-jail/jail.env
cp proxy/bifrost.service proxy/mcp-atlassian.service ~/.config/systemd/user/

# real upstream keys; keep this file outside any jail-mounted directory
cp proxy/bifrost.env.example ~/.config/pi-jail/bifrost.env
chmod 600 ~/.config/pi-jail/bifrost.env

# real credentials for the host-side mcp-atlassian service
cp proxy/mcp-atlassian.env.example ~/.config/pi-jail/mcp-atlassian.env
chmod 600 ~/.config/pi-jail/mcp-atlassian.env

systemctl --user daemon-reload
systemctl --user enable --now bifrost mcp-atlassian
```

The services start on login (`WantedBy=default.target`); they stop at logout unless you `loginctl enable-linger $USER`.

Jail homes seeded before the config seed existed keep their old contents until the next `pj open`/`pj resync` applies
the person seed on top (seed files overwrite home copies, home-only files survive). The overlay `models.json` replaces
the old seeded file automatically; the stale `shared/home/.pi/agent/auth.json` still needs manual removal there, it
would override the `models.json` key.

## LLM gateway

A host-side [Bifrost](https://github.com/maximhq/bifrost) gateway (rootless podman container, `bifrost.service`) holds
the real LLM keys and forwards to the real providers; the jail's `models.json` points its providers at
`http://host.containers.internal:8317` and reads the virtual key (`$VAR` from `jail.env`). Bifrost relays streaming
responses (tool calls, reasoning, usage) unchanged - this is a hard requirement: the previous llm-proxy-server setup
silently dropped all three from streams, which broke every tool-using turn in the jail.

- The gateway binds `127.0.0.1:8317`; `bifrost.env` holds the real upstream keys and is never passed into the jail.
- Routing is by model-id prefix: `myrouter/<model>` in a `models.json` entry selects the `myrouter` provider from
  `config.json`, so the model list exists only in `models.json` - adding a model there needs no gateway change or
  restart. Bare OpenAI-style ids (`gpt-5.4`) resolve through the gateway's model catalog to a provider serving them.
- Claude models speak the Anthropic protocol end to end: the `anthropic` provider in `models.json` points at the
  gateway's `/anthropic_passthrough` endpoint, which forwards `/v1/messages` to the anthropic-protocol upstream
  (`anthropic` provider + `base_url` override in `config.json`).
- The gateway keeps a SQLite store (config + logs) under `~/.local/state/pi-jail/bifrost`; `config.json` is copied there
  on every service start and is the source of truth (`source_of_truth`), so edits to `~/.config/pi-jail/config.json`
  apply on restart - including removals, which prune the stored rows. First start after boot/login takes ~20s (store
  migrations) - until then the jail cannot reach the gateway.

To share the keys with your shell (systemd services never see `.zshrc`, so the flow is inverted: the shell sources the
gateway's file), add to `.zshrc`:

```zsh
# pi-jail LLM gateway keys (real API keys - same file the gateway service reads)
[ -f ~/.config/pi-jail/bifrost.env ] && {
  set -a
  source ~/.config/pi-jail/bifrost.env
  set +a
}
```

Note your shell now exports real keys, so anything that forwards your shell environment (devcontainers, remote tooling)
can see them.

Adding a model: add an entry to `~/.config/pi-jail/seed/overlay/.pi/agent/models.json`, with the provider prefix in its
id (`myrouter/<id>`). Nothing else - routing works by the id's prefix.

Adding a provider: a `providers` entry in `config.json` (plus its `provider_configs` permission on the virtual key), a
provider block in `models.json`, and the key vars in `bifrost.env` (real) and `jail.env` (virtual). A name not built
into Bifrost also needs `custom_provider_config` with a `base_provider_type`, and a `network_config.base_url` that
excludes `/v1` - Bifrost appends the full `/v1/chat/completions` path itself. Built-in provider names (`openrouter`,
...) are reserved and cannot be reused for custom providers.

## MCP gateways

MCP servers split in two classes:

- **Credential-bearing** (Jira, ...): run on the host like the LLM proxy - one systemd unit per server, keys in
  `mcp.env`, jail connects by URL and never sees them. `mcp-atlassian.service` is the example:
  `uvx mcp-atlassian --transport streamable-http` on `127.0.0.1:8321` (the explicit `--host` is mandatory, the default
  bind is `0.0.0.0`); the jail's `mcp.json` entry is just `"url": "http://host.containers.internal:8321/mcp"`. For
  stdio-only servers of this class, bridge them with `mcp-proxy`/`supergateway`.
- **Project-bound** (code-review-graph): stay stdio inside the jail - they hold no secrets and must read the project
  files, which only exist at jail paths (`/work/ws/...`).

A server that is both secret-bearing and project-bound cannot be protected this way - known limit.

Host MCP endpoints are loopback-bound but unauthenticated: other local users could call them. Single-user machine:
acceptable; otherwise front them with an authenticated reverse proxy.

Adding a host-side MCP server: copy the `mcp-atlassian.service` pattern (own port, env vars in `mcp.env`), then add a
URL entry to the jail's `mcp.json`.

## Tests

From the repository root:

```
npm test
```

The suite is self-contained Bats (`tests/`): podman, tools, and gateways are stubbed, so it needs no built image or
person configuration. Only `jj` on the `PATH` is required - files that need it skip when it is missing.
