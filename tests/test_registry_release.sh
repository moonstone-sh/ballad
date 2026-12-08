#!/usr/bin/env sh
# registry.native_package + registry.release: one release descriptor with one
# [[artifacts]] entry per target, each archive carrying Lua modules, the Lua C
# module Moonstone built for that target (`moon build --target --json`) and the
# type stubs; publish.sh uploads every blob.
set -eu
unset LUA_PATH_5_4 LUA_CPATH_5_4

WORK_DIR=$(mktemp -d /tmp/ballad-registry-release.XXXXXX)
trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/src/vendorlib" "$WORK_DIR/types" "$WORK_DIR/fake-bin"
cat > "$WORK_DIR/moonstone.toml" <<'TOML'
[package]
name = "vendorlib"
version = "0.3.0"
kind = "lib"
description = "A lib with a Rust module"

[[build.lua_cmodule]]
name = "vendorlib_native"
builder = "cargo"
TOML
printf 'return require("vendorlib_native")\n' > "$WORK_DIR/src/vendorlib/init.lua"
printf -- '---@meta vendorlib_native\n' > "$WORK_DIR/types/vendorlib_native.lua"
mkdir -p "$WORK_DIR/.moonstone/env"
cat > "$WORK_DIR/.moonstone/env/env.toml" <<'TOML'
[runtime]
name = "luajit"
version = "2.1.0"
abi = "5.1"
TOML

cat > "$WORK_DIR/fake-bin/moon" <<'SH'
#!/usr/bin/env sh
set -eu
if [ "${1:-}" = "-C" ]; then root=$2; shift 2; fi
case "${1:-}:${2:-}:${3:-}" in
  manifest:export:--json)
    printf '%s\n' '{"contract":"moonstone:manifest:v1","manifest":{"project":{"name":"vendorlib","version":"0.3.0","kind":"lib","description":"A lib with a Rust module"}}}'
    exit 0 ;;
  lock:export:--json)
    printf '%s\n' '{"contract":"moonstone:lock:v1","realizations":[]}'
    exit 0 ;;
esac
if [ "${1:-}" = build ]; then
  target=$3 out=$5
  case "$target" in *windows*) ext=dll ;; *) ext=so ;; esac
  mkdir -p "$out/$target/lib"
  printf 'module for %s\n' "$target" > "$out/$target/lib/vendorlib_native.$ext"
  printf '{"contract":"moonstone:native-build:v1","package":"vendorlib","target":"%s","lib_dir":"%s","modules":[{"name":"vendorlib_native","path":"vendorlib_native.%s","staged":"%s","built":"/x"}]}\n' \
    "$target" "$out/$target/lib" "$ext" "$out/$target/lib/vendorlib_native.$ext"
  exit 0
fi
[ "${1:-}" = artifact ] && [ "${2:-}" = create ] && [ "${3:-}" = --out ] && [ "${5:-}" = --json ] && [ "${6:-}" = -- ] || exit 64
out=$4
shift 6
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
while [ "$#" -gt 0 ]; do
  mkdir -p "$stage/$(dirname "$1")"
  cp "$2" "$stage/$1"
  chmod "$3" "$stage/$1"
  shift 3
done
(cd "$stage" && tar -czf "$out" $(find . -type f -print | sort))
digest=$(printf '%s' "$out" | sha256sum | cut -c1-64)
printf '{"contract":"moonstone:artifact-create:v1","path":"%s","bytes":1,"b3":"b3:%s"}\n' "$out" "$digest"
SH
chmod +x "$WORK_DIR/fake-bin/moon"

cat > "$WORK_DIR/partiture.lua" <<'LUA'
local ballad = require("ballad")
return ballad.partiture(function(p)
  local moonstone = p:use(ballad.plugins.moonstone)
  local convention = ballad.conventions
  local project = moonstone.project({ root = "." })
  local parts = {}
  for _, target in ipairs({ "x86_64-linux-gnu", "x86_64-windows-gnu" }) do
    parts[#parts + 1] = moonstone.registry.native_package(project, {
      target = target,
      lua_abi = "5.1",
      lua_modules = { convention.tree("src", { include = { "**/*.lua" } }) },
      types = "types",
    })
  end
  local release = moonstone.registry.release(parts, {})
  p.sink.artifact(release, { out = "dist/release", product = "release" })
end)
LUA

BALLAD_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$WORK_DIR"
PATH="$WORK_DIR/fake-bin:$PATH" MOONSTONE_CLI="$WORK_DIR/fake-bin/moon" lua "$BALLAD_ROOT/src/main.lua" play partiture.lua > "$WORK_DIR/play.log" 2>&1 || { cat "$WORK_DIR/play.log"; exit 1; }

descriptor=dist/release/package.toml
[ -f "$descriptor" ] || { echo "FAIL: no release descriptor"; find dist -maxdepth 3; cat "$WORK_DIR/play.log"; exit 1; }
[ "$(grep -c '^\[\[artifacts\]\]$' "$descriptor")" = 2 ] || { echo "FAIL: expected 2 artifacts"; cat "$descriptor"; exit 1; }
grep -q '^target = "x86_64-linux-gnu"$' "$descriptor"
grep -q '^target = "x86_64-windows-gnu"$' "$descriptor"
grep -q '^path = "lib/vendorlib_native.so"$' "$descriptor"
grep -q '^path = "lib/vendorlib_native.dll"$' "$descriptor"
grep -q '^name = "vendorlib/init.lua"$' "$descriptor"
grep -q '^description = "A lib with a Rust module"$' "$descriptor"
[ "$(grep -c '^\[package\]$' "$descriptor")" = 1 ] || { echo "FAIL: duplicated [package] header"; exit 1; }
linux_archive=dist/release/vendorlib-0.3.0-x86_64-linux-gnu.tar.gz
windows_archive=dist/release/vendorlib-0.3.0-x86_64-windows-gnu.tar.gz
tar -tzf "$linux_archive" | grep -q 'lib/vendorlib_native.so'
tar -tzf "$linux_archive" | grep -q 'types/vendorlib_native.lua'
tar -tzf "$linux_archive" | grep -q 'vendorlib/init.lua'
tar -tzf "$windows_archive" | grep -q 'lib/vendorlib_native.dll'
grep -q 'blob=@"$here/vendorlib-0.3.0-x86_64-linux-gnu.tar.gz"' dist/release/publish.sh
grep -q 'blob=@"$here/vendorlib-0.3.0-x86_64-windows-gnu.tar.gz"' dist/release/publish.sh
grep -q -- '--artifact "$here/vendorlib-0.3.0-x86_64-windows-gnu.tar.gz"' dist/release/publish.sh

# Two artifacts for the same target and ABI are refused.
sed -i 's/"x86_64-linux-gnu", "x86_64-windows-gnu"/"x86_64-linux-gnu", "x86_64-linux-gnu"/' partiture.lua
if PATH="$WORK_DIR/fake-bin:$PATH" MOONSTONE_CLI="$WORK_DIR/fake-bin/moon" lua "$BALLAD_ROOT/src/main.lua" play partiture.lua > "$WORK_DIR/dup.log" 2>&1; then
  echo "FAIL: duplicate target accepted"; exit 1
fi
grep -q 'two artifacts for target/lua_abi x86_64-linux-gnu/5.1\|archive path collision\|two archives named' "$WORK_DIR/dup.log" || { cat "$WORK_DIR/dup.log"; exit 1; }

echo "PASS: registry.release composes per-target native packages into one descriptor"
