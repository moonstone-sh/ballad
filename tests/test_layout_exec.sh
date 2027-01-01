#!/usr/bin/env sh
set -eu
unset LUA_PATH_5_4 LUA_CPATH_5_4

BALLAD_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORK_DIR=$(mktemp -d /tmp/ballad-layout-exec.XXXXXX)
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$WORK_DIR/generated/app" "$WORK_DIR/unused" "$WORK_DIR/.moonstone/env/share/lua/5.1/helper" "$WORK_DIR/.moonstone/env/lib/lua/5.1"
cat > "$WORK_DIR/moonstone.toml" <<'TOML'
manifest_version = 2

[package]
name = "user/meteorite"
version = "1.2.3"
kind = "bin"
TOML
cat > "$WORK_DIR/.moonstone/env/env.toml" <<'TOML'
[runtime]
name = "luajit"
version = "2.1.0"
abi = "lua-5.1"
TOML
cat > "$WORK_DIR/generated/app/main.lua" <<'LUA'
local helper = require("helper.message")
print("meteorite:" .. helper.value)
LUA
printf 'do not export\n' > "$WORK_DIR/unused/notes.txt"
cat > "$WORK_DIR/.moonstone/env/share/lua/5.1/helper/message.lua" <<'LUA'
return { value = "ok" }
LUA
printf 'native-placeholder\n' > "$WORK_DIR/.moonstone/env/lib/lua/5.1/meteorite_native.so"
# A package's native library (native_lib): the host's ships, the others don't.
mkdir -p "$WORK_DIR/.moonstone/env/lib/native"
case "$(uname -s)" in Darwin) HOST_EXT=dylib; OTHER_EXT=so ;; *) HOST_EXT=so; OTHER_EXT=dylib ;; esac
printf 'host\n' > "$WORK_DIR/.moonstone/env/lib/native/libdemo.$HOST_EXT"
printf 'other\n' > "$WORK_DIR/.moonstone/env/lib/native/libdemo.$OTHER_EXT"
# The synthetic layout has no runnable interpreter. Check the task boundary here.
cat > "$WORK_DIR/check-run" <<'SH'
#!/bin/sh
test "$#" -eq 2 && test "$1" = run && test "$2" = scripts/build.lua
SH
chmod +x "$WORK_DIR/check-run"
cat > "$WORK_DIR/partiture.lua" <<'LUA'
local ballad = require("ballad")

return ballad.partiture(function(p)
  local moonstone = p:use(ballad.plugins.moonstone)
  local layout = p:use(ballad.plugins.layout)
  local project = moonstone.project({ root = "." })
  local build = moonstone:run("scripts/build.lua", {
    moon = "./check-run",
    inputs = { "generated/app/main.lua" },
    outputs = { "generated/app/main.lua" },
  })
  local app = layout.exec(project, {
    name = "meteorite",
    entry = "generated/app/main.lua",
    bin = "meteorite",
    interpreter = "luajit",
    include = { "generated/**" },
    lua_paths = { "lua", "generated/app" },
    depends_on = build,
  })
  p.sink.none(build)
  p.sink.directory(app, { out = "dist/meteorite", file_graph = true })
end)
LUA

cd "$WORK_DIR"
LUA_PATH="$BALLAD_ROOT/.moonstone/env/share/lua/5.4/?.lua;$BALLAD_ROOT/.moonstone/env/share/lua/5.4/?/init.lua;$BALLAD_ROOT/src/?.lua;$BALLAD_ROOT/src/?/init.lua;;"
export LUA_PATH
"${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play partiture.lua > "$WORK_DIR/run.log" 2>&1 || { cat "$WORK_DIR/run.log"; exit 1; }

test -x dist/meteorite/bin/meteorite || { echo "FAIL: launcher missing or not executable"; exit 1; }
test -f dist/meteorite/bin/meteorite.cmd || { echo "FAIL: Windows launcher missing"; exit 1; }
grep -q 'set "LUA_BIN=' dist/meteorite/bin/meteorite.cmd || { echo "FAIL: Windows launcher does not select an interpreter"; exit 1; }
grep -q 'generated\\app\\main.lua' dist/meteorite/bin/meteorite.cmd || { echo "FAIL: Windows launcher entry is not normalized"; exit 1; }
test -f dist/meteorite/libexec/meteorite/generated/app/main.lua || { echo "FAIL: project entry missing"; exit 1; }
test ! -e dist/meteorite/libexec/meteorite/unused/notes.txt || { echo "FAIL: excluded project file exported"; exit 1; }
test -f dist/meteorite/libexec/meteorite/lua/helper/message.lua || { echo "FAIL: Lua dependency missing"; exit 1; }
test -f dist/meteorite/libexec/meteorite/lib/meteorite_native.so || { echo "FAIL: native module missing"; exit 1; }
test -f "dist/meteorite/libexec/meteorite/lib/native/libdemo.$HOST_EXT" || { echo "FAIL: native library missing"; exit 1; }
test ! -e "dist/meteorite/libexec/meteorite/lib/native/libdemo.$OTHER_EXT" || { echo "FAIL: another platform's native library shipped"; exit 1; }
grep -q '"layout":"exec"' dist/meteorite/file-graph.json || { echo "FAIL: file graph layout not exec"; cat dist/meteorite/file-graph.json; exit 1; }
OUTPUT=$(dist/meteorite/bin/meteorite)
test "$OUTPUT" = "meteorite:ok" || { echo "FAIL: launcher output wrong: $OUTPUT"; exit 1; }

# bundle_interpreter copies only the declared interpreter, even when the env
# also projects another runtime for tools (the launcher prefers bin/lua).
mkdir -p .moonstone/env/bin
printf '#!/bin/sh\necho wrong-runtime\n' > .moonstone/env/bin/lua
printf '#!/bin/sh\necho bundled-luajit\n' > .moonstone/env/bin/luajit
chmod +x .moonstone/env/bin/lua .moonstone/env/bin/luajit
sed -i.bak 's/include = { "generated\/\*\*" },/include = { "generated\/**" }, bundle_interpreter = true,/' partiture.lua
"${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play partiture.lua > "$WORK_DIR/run-bundle.log" 2>&1 || { cat "$WORK_DIR/run-bundle.log"; exit 1; }
test -x dist/meteorite/bin/luajit || { echo "FAIL: declared interpreter not bundled"; exit 1; }
test ! -e dist/meteorite/bin/lua || { echo "FAIL: a runtime other than the declared interpreter was bundled"; exit 1; }
test "$(dist/meteorite/bin/meteorite)" = "bundled-luajit" || { echo "FAIL: launcher did not use the bundled interpreter"; exit 1; }

# native_modules = false leaves projected C modules to the consumer's env (a
# target "any" release must not carry the exporting host's binaries).
sed -i.bak 's/bundle_interpreter = true,/bundle_interpreter = true, native_modules = false,/' partiture.lua
"${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play partiture.lua > "$WORK_DIR/run-nonative.log" 2>&1 || { cat "$WORK_DIR/run-nonative.log"; exit 1; }
test ! -e dist/meteorite/libexec/meteorite/lib/meteorite_native.so || { echo "FAIL: native_modules = false still copied a C module"; exit 1; }
test -f dist/meteorite/libexec/meteorite/lua/helper/message.lua || { echo "FAIL: native_modules = false dropped a Lua module"; exit 1; }

echo "PASS: layout.exec emits ready-to-run libexec app"
