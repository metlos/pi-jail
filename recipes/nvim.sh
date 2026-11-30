#!/bin/sh
# pi-jail recipe: adopt an nvim + LuaJIT + LuaRocks toolchain into this
# project's jail, for developing and testing neovim plugins.
#
# Nothing is adopted from the host: the toolchain is a self-contained store
# under ~/.local/share/pi-jail/tools/nvim, prepared once via pj prepare --root
# (dnf --installroot at the jail image's Fedora, so versions and ABI match the
# image forever; luarocks is installed with rpm --nodeps because its gcc
# requirement is satisfied by the image's own gcc at rock-build time). Every
# project then mounts the store read-only at the fixed path /opt/nvim.
#
# The wrappers the store ships carry every relocation shim, so the jail
# environment only gains LUA_PATH/LUA_CPATH for per-project rocks:
#   wrappers/nvim     - LD_LIBRARY_PATH on the store's dedicated lib dir (only
#                  nvim's non-image libraries: symlinks, no glibc skew),
#                  VIMRUNTIME, and the parser dir on runtimepath (nvim's
#                  compiled-in parser lookup ignores the store's location)
#   wrappers/luarocks - the LuaRocks program under the store's lua, with store
#                  paths and --lua-dir=/opt/nvim/usr baked in (Fedora's
#                  wrapper hardcodes /usr paths and drives PUC lua-5.1)
#   wrappers/stylua - the upstream release binary (static musl, so no store or
#                  image libraries): Fedora does not package stylua, and it is
#                  not a rock - the release zip is the official channel
# One file is mounted outside the store: nvim's lpeg dependency is a DT_NEEDED
# with an absolute path (/usr/lib64/lua/5.1/lpeg.so) that no environment
# variable can redirect, so the recipe mounts the store's copy there.
#
# Prompts before writing config; verifies in a workspace's jail when run via
# `pj inject nvim --verify <ws/name>` (PI_JAIL_VERIFY_WS).
set -u

die() {
  echo "nvim recipe: $*" >&2
  exit 1
}

note() {
  echo "nvim recipe: $*"
}

store="${XDG_DATA_HOME:-$HOME/.local/share}/pi-jail/tools/nvim"
target=/opt/nvim
# Wrappers land in the store's bin (writable during prepare, read-only after);
# the recipe checks them as its prepare marker, like yamllint's venv launcher.
prepared=$store/wrappers/nvim
luarocks_wrapper=$store/wrappers/luarocks
stylua_bin=$store/wrappers/stylua

# Prepare once, share across projects. The store is frozen at the image's
# package versions until deleted and re-run; upgrading means exactly that.
if [ -x "$prepared" ] && [ -x "$luarocks_wrapper" ] && [ -x "$stylua_bin" ]; then
  note "store already prepared at $store; nothing to prepare"
else
  echo
  echo "Prepare the shared nvim toolchain store at $store"
  echo "(dnf installs neovim, luajit, luarocks and headers into it, at the jail image's Fedora;"
  echo "the stylua release binary is fetched from upstream)?"
  printf 'Prepare now? [y/N] '
  read -r answer || answer=
  case $answer in
  y | Y | yes) ;;
  *) note "declined; nothing prepared" && exit 0 ;;
  esac
  # A partial store (failed prepare) must be wiped first: dnf cannot
  # install over a half-populated tree, e.g. a lib64 directory left by an
  # earlier transaction. The store is recipe-owned by convention.
  if [ -n "$(ls -A "$store" 2>/dev/null)" ]; then
    echo "Removing the partial store at $store first"
    find "$store" -mindepth 1 -delete || die "cannot wipe the partial store: $store"
  fi
  # Root inside the prepare container: dnf --installroot chowns as uid 0.
  # Container root still maps to the host user (rootless podman), and the
  # store is mounted writable only for this throwaway container.
  # Pre-create the store: pj prepare validates that mount sources exist.
  mkdir -p "$store" || die "cannot create the store directory: $store"
  if ! pj prepare --root -v "$store:$target:z" sh -c '
    set -e
    # Pre-create the usr-merge layout. RPM transaction ordering is not
    # guaranteed to install the filesystem package (which owns the bin,
    # lib, lib64, sbin symlinks) before packages shipping files under
    # those paths (libgcc owns /lib64/libgcc_s*): in an empty root rpm
    # would create lib64 as a plain directory and the filesystem package
    # would then fail. With the symlinks in place first, every package
    # lands its files in usr/ through them.
    mkdir -p '"$target"'/usr/bin '"$target"'/usr/lib '"$target"'/usr/lib64 \
      '"$target"'/usr/sbin
    ln -sfn usr/bin '"$target"'/bin
    ln -sfn usr/lib '"$target"'/lib
    ln -sfn usr/lib64 '"$target"'/lib64
    ln -sfn usr/sbin '"$target"'/sbin
    # releasever comes from the image, not a hardcoded number: the repos
    # resolve $releasever against the installroot, and that is an empty
    # store where the variable would otherwise stay literal.
    relver=$(rpm -E %fedora)
    dnf -y --installroot='"$target"' --releasever="$relver" \
      --setopt=install_weak_deps=False --nodocs --setopt=tsflags=noscripts \
      --setopt=reposdir=/etc/yum.repos.d \
      install neovim luajit luajit-devel lua
    # luarocks hard-requires a gcc it would not use (the jail image has its
    # own for building rocks); install its files without the dependency.
    # dnf5 has no --downloadonly install mode: `dnf download` fetches the
    # bare package, which is all the nodeps rpm install needs.
    dnf -y download --destdir=/tmp luarocks ||
      { echo "nvim recipe: cannot download luarocks" >&2; exit 1; }
    rpm --root '"$target"' --nodeps -Uvh /tmp/luarocks-*.noarch.rpm
    # prune package-manager state: the store is an inert file tree
    rm -rf '"$target"'/var '"$target"'/usr/lib/sysimage '"$target"'/usr/lib/rpm \
      '"$target"'/run '"$target"'/proc '"$target"'/sys
    # dedicated lib dir: only nvim'"'"'s non-image libraries, as symlinks.
    # A whole usr/lib64 on LD_LIBRARY_PATH would shadow the image'"'"'s glibc
    # and friends for every nvim subprocess.
    mkdir -p '"$target"'/lib
    for lib in libluv.so.1 libuv.so.1 libtree-sitter.so.0.26 libunibilium.so.4 \
      libutf8proc.so.3 libluajit-5.1.so.2; do
      ln -sfn '"$target"'/usr/lib64/$lib '"$target"'/lib/$lib
    done
    # wrappers live in a store-root dir outside the usr-merge: bin is a
    # symlink to usr/bin there, so writing wrappers into bin/ would clobber
    # the packaged binaries
    mkdir -p '"$target"'/wrappers
    # luarocks wrapper: the packaged one hardcodes /usr/bin/lua (a 5.4 the
    # jail does not have) and /usr/share/lua/5.4 paths; rewrite them to the
    # store and bake the luajit flavor (Fedora'"'"'s config would drive PUC
    # lua-5.1, which is not what nvim runs).
    sed -e "s|/usr/share/lua/5.4/|'"$target"'/usr/share/lua/5.4/|g" \
      -e "s|SYSCONFDIR = \[\[/etc/luarocks\]\]|SYSCONFDIR = \[\['"$target"'/etc/luarocks\]\]|" \
      '"$target"'/usr/bin/luarocks >'"$target"'/wrappers/luarocks-main.lua
    printf "#!/bin/sh\nexec %s/usr/bin/lua %s/wrappers/luarocks-main.lua --lua-dir=%s/usr \"\$@\"\n" \
      '"$target"' '"$target"' '"$target"' >'"$target"'/wrappers/luarocks
    chmod +x '"$target"'/wrappers/luarocks
    # stylua: Rust binary, not packaged by Fedora and not a rock; the official
    # channel is the release zip. Static musl build: no runtime dependencies,
    # immune to image glibc drift for the lifetime of the store. unzip is not
    # in the image, python3 is; it lives in wrappers/, already on
    # [path-prepend].
    curl -fsSL -o /tmp/stylua.zip \
      https://github.com/JohnnyMorganz/StyLua/releases/latest/download/stylua-linux-x86_64-musl.zip ||
      { echo "nvim recipe: cannot download stylua" >&2; exit 1; }
    python3 -m zipfile -e /tmp/stylua.zip '"$target"'/wrappers/ ||
      { echo "nvim recipe: cannot extract stylua" >&2; exit 1; }
    chmod +x '"$target"'/wrappers/stylua
    # nvim wrapper: carries its own loader and runtime environment. The
    # parser dir must ride the runtimepath: nvim looks up parsers at its
    # compiled-in absolute path, which the store mount cannot provide.
    printf "#!/bin/sh\nexport LD_LIBRARY_PATH=%s/lib\nexport VIMRUNTIME=%s/usr/share/nvim/runtime\nexec %s/usr/bin/nvim --cmd \"set runtimepath+=%s/usr/lib64/nvim\" \"\$@\"\n" \
      '"$target"' '"$target"' '"$target"' '"$target"' >'"$target"'/wrappers/nvim
    chmod +x '"$target"'/wrappers/nvim
  '; then
    die "pj prepare failed; the store may be partial, re-run to retry"
  fi
  [ -x "$prepared" ] || die "prepare left no nvim wrapper in $store/bin; re-run to retry"
  [ -x "$luarocks_wrapper" ] || die "prepare left no luarocks wrapper in $store/bin; re-run to retry"
  [ -x "$stylua_bin" ] || die "prepare left no stylua binary in $store/wrappers; re-run to retry"
  note "prepared shared nvim toolchain store: $store"
fi

# Idempotent rerun: this project already mounts the store. The volume
# alone is not enough: a config written by an older recipe version or
# edited by hand can carry drifted [path-prepend]/[env] sections that
# silently break every tool the recipe adopted - refuse with the exact
# repair command instead of skipping.
adopted=
if grep -q "^$store:$target:ro,z$" pi-jail.conf 2>/dev/null; then
  conf_body() { # conf_body SECTION - pi-jail.conf section body
    awk -v s="[$1]" '$0==s{f=1;next} /^\[/{f=0} f' pi-jail.conf 2>/dev/null
  }
  if ! grep -qx '/opt/nvim/wrappers' <(conf_body path-prepend) ||
    ! grep -qx '/opt/nvim/usr/bin' <(conf_body path-prepend); then
    die "the store is adopted but [path-prepend] does not match it - fix with:
  pj config set -p /opt/nvim/wrappers:/opt/nvim/usr/bin"
  fi
  if ! grep -q '^LUA_PATH=' <(conf_body env) || ! grep -q '^LUA_CPATH=' <(conf_body env); then
    die "the store is adopted but the rocks [env] entries are missing - fix with:
  pj config add -e 'LUA_PATH=/home/.luarocks/share/lua/5.1/?.lua;/home/.luarocks/share/lua/5.1/?/init.lua;;' -e 'LUA_CPATH=/home/.luarocks/lib64/lua/5.1/?.so;;'"
  fi
  note "$store is already adopted; nothing to do"
  adopted=1
elif grep -q ":$target:ro,z$" pi-jail.conf 2>/dev/null; then
  die "a different toolchain is already mounted at $target - remove its volume from pi-jail.conf first (pj config, [volumes])"
fi

if [ -z "$adopted" ]; then
  echo
  echo "Adopt the nvim toolchain into this project"
  echo "(store mounted read-only at $target, lpeg at its absolute path, rocks in /home/.luarocks, PATH prepended)?"
  printf 'Write the project config? [y/N] '
  read -r answer || answer=
  case $answer in
  y | Y | yes) ;;
  *) note "declined; no config written" && exit 0 ;;
  esac
  if ! pj config add \
    -v "$store:$target:ro,z" \
    -v "$store/usr/lib64/lua/5.1/lpeg.so:/usr/lib64/lua/5.1/lpeg.so:ro,z" \
    -e "LUA_PATH=/home/.luarocks/share/lua/5.1/?.lua;/home/.luarocks/share/lua/5.1/?/init.lua;;" \
    -e "LUA_CPATH=/home/.luarocks/lib64/lua/5.1/?.so;;" \
    -p /opt/nvim/wrappers:/opt/nvim/usr/bin; then
    die "pj config add failed; no config written"
  fi
  note "adopted nvim toolchain: $store -> $target (read-only)"
fi

# Verification (skip unless asked): nvim starts and runs Lua, tree-sitter
# parses, and luarocks builds a C rock that both nvim and the luajit CLI can
# require - the full plugin-development round trip.
if [ -n "${PI_JAIL_VERIFY_WS:-}" ]; then
  ws=$PI_JAIL_VERIFY_WS
  note "verifying in jail workspace $ws"
  ok=1
  check() { # check DESC CMD...
    desc=$1
    shift
    if out=$(pj exec "$ws" "$@" 2>&1); then
      echo "  ok: $desc ($out)"
    else
      echo "  FAIL: $desc ($out)" >&2
      ok=0
    fi
  }
  check "nvim resolves to the store wrapper" \
    sh -c 'x=$(command -v nvim) && [ "$x" = /opt/nvim/wrappers/nvim ]'
  check "nvim runs headless Lua" \
    sh -c 'nvim --headless "+lua print(jit.version)" +qa'
  check "tree-sitter parses a Lua buffer" \
    sh -c 'printf "local x = 1\n" >/tmp/nv-verify.lua &&
      nvim --headless /tmp/nv-verify.lua "+lua assert(vim.treesitter.get_parser(0):parse()[1])" +qa'
  check "luarocks resolves to the store wrapper" \
    sh -c 'x=$(command -v luarocks) && [ "$x" = /opt/nvim/wrappers/luarocks ]'
  check "luarocks builds and installs a C rock into the jail home" \
    sh -c 'luarocks --local install lua-cjson'
  check "nvim requires the freshly installed rock" \
    sh -c 'nvim --headless "+lua local c=require(\"cjson\"); assert(c.encode({ok=true}))" +qa'
  check "luajit requires the freshly installed rock" \
    sh -c 'luajit -e "local c=require(\"cjson\"); assert(c.encode({ok=true}))"'
  check "stylua formats Lua from stdin" \
    sh -c 'printf "local x=1\n" | stylua - | grep -qx "local x = 1"'
  if [ "$ok" -eq 1 ]; then
    note "verification passed in $ws"
  else
    note "verification failed in $ws; the config was written, fix and re-verify:
  - check the mounts in pj config output
  - inspect the jail by hand: pj debug $ws
  - SELinux denials on the mount: see the pi-jail README's volume section"
    exit 1
  fi
fi
