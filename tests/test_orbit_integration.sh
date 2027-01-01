#!/usr/bin/env sh
set -eu
unset LUA_PATH_5_4 LUA_CPATH_5_4

BALLAD_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORK_DIR=$(mktemp -d /tmp/ballad-orbit-integration.XXXXXX)
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$WORK_DIR/service project/input" "$WORK_DIR/plugins"
cat > "$WORK_DIR/moonstone.toml" <<'TOML'
[package]
name = "orbit-root"
version = "0.1.0"
kind = "script"

[interpreter]
name = "lua"
version = "5.4"
abi = "5.4"

TOML

cat > "$WORK_DIR/service project/moonstone.toml" <<TOML
[package]
name = "orbit-child"
version = "0.1.0"
kind = "script"

[interpreter]
name = "lua"
version = "5.4"
abi = "5.4"

[[dependencies]]
name = "moonstone/ballad"
constraint = "path:$BALLAD_ROOT"
role = "tool"
TOML

printf 'child export\n' > "$WORK_DIR/service project/input/hello.txt"
cat > "$WORK_DIR/plugins/orbit_marker.lua" <<'LUA'
return { value = "loaded" }
LUA
cat > "$WORK_DIR/service project/partiture.lua" <<'LUA'
local ballad = require("ballad")
assert(require("orbit_marker").value == "loaded")

return ballad.partiture(function(p)
  assert(p.invocation.args[1] == "--profile")
  assert(p.invocation.args[2] == "test")
  local input = p.source.directory("input", { include = { "**" } })
  p.sink.directory(input, { out = "dist", file_graph = true, product = "release" })
end)
LUA

cat > "$WORK_DIR/parent.lua" <<'LUA'
local ballad = require("ballad")

return ballad.partiture(function(p)
  local moonstone = p:use(ballad.plugins.moonstone)
  local layout = p:use(ballad.plugins.layout)
  local child = moonstone.child("service project", { name = "child" }):partiture("partiture.lua"):run({
    sync = "update",
    cacheable = false,
    inputs = { "moonstone.toml", "partiture.lua", "../plugins/**" },
    lua_paths = { "../plugins" },
    args = { "--profile", "test" },
  })
  local suite = layout.directory({
    { from = child.product("release"), to = "child" },
  })
  p.sink.directory(suite, { out = "parent-dist", file_graph = true })
end)
LUA

cat > "$WORK_DIR/parent-unselected.lua" <<'LUA'
local ballad = require("ballad")

return ballad.partiture(function(p)
  local moonstone = p:use(ballad.plugins.moonstone)
  local child = moonstone.child("service project", { name = "child" }):partiture("partiture.lua"):run({
    sync = "never",
    cacheable = false,
  })
  p.sink.directory(child, { out = "must-not-exist" })
end)
LUA

cat > "$WORK_DIR/parent-observed.lua" <<'LUA'
local ballad = require("ballad")

return ballad.partiture(function(p)
  local moonstone = p:use(ballad.plugins.moonstone)
  local child = moonstone.child("service project", { name = "child" }):partiture("partiture.lua"):run({
    sync = "never",
    inputs = { "moonstone.toml", "partiture.lua", "input/**", "../plugins/**" },
    cacheable = true,
    lua_paths = { "../plugins" },
    args = { "--profile", "test" },
  })
  p.sink.directory(child.product("release"), { out = "parent-observed-dist" })
end)
LUA

cd "$WORK_DIR"
MOONSTONE_HOME="$WORK_DIR/.moonstone-home"
export MOONSTONE_HOME
LUA_PATH="$BALLAD_ROOT/.moonstone/env/share/lua/5.4/?.lua;$BALLAD_ROOT/.moonstone/env/share/lua/5.4/?/init.lua;$BALLAD_ROOT/src/?.lua;$BALLAD_ROOT/src/?/init.lua;;"
export LUA_PATH
"${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play parent.lua > "$WORK_DIR/run.log" 2>&1 || {
  cat "$WORK_DIR/run.log"
  exit 1
}
"${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play parent.lua > "$WORK_DIR/run-again.log" 2>&1 || {
  cat "$WORK_DIR/run-again.log"
  exit 1
}
if grep -q 'Cache hit: .*ballad.plugins.moonstone.child' "$WORK_DIR/run-again.log"; then
  echo "FAIL: non-cacheable child export reused a cached node" >&2
  exit 1
fi

test -f "$WORK_DIR/parent-dist/child/orbits/child/dist/hello.txt"
report="$(find "$WORK_DIR/service project/.ballad/exports" -type f -name '*.json' -print -quit)"
test -n "$report"
grep -q '"version":2' "$report"
grep -q '"graph_fingerprint":"b3:' "$report"
grep -q '"fingerprint":"[0-9a-f]' "$report"
grep -q '"--profile"' "$report"
"${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play parent-observed.lua > "$WORK_DIR/observed.log" 2>&1 || {
  cat "$WORK_DIR/observed.log"
  exit 1
}
grep -R -q 'service project/input/hello.txt' "$WORK_DIR/.ballad/runs"
run_observed() {
  "${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play parent-observed.lua > "$WORK_DIR/observed.log" 2>&1 || {
    cat "$WORK_DIR/observed.log"
    exit 1
  }
}
# Warm the native cache after the first report supplies observed inputs.
run_observed
run_observed
grep -q 'Cache hit: native task (export child child' "$WORK_DIR/observed.log"
printf 'edited export\n' > "$WORK_DIR/service project/input/hello.txt"
run_observed
grep -q 'edited export' "$WORK_DIR/parent-observed-dist/orbits/child/dist/hello.txt"
mkdir -p "$WORK_DIR/service project/input/nested"
printf 'new export\n' > "$WORK_DIR/service project/input/nested/added.txt"
run_observed
grep -q 'new export' "$WORK_DIR/parent-observed-dist/orbits/child/dist/nested/added.txt"
if grep -q 'Cache hit: native task (export child child' "$WORK_DIR/observed.log"; then
  echo "FAIL: adding a glob input reused the child task" >&2
  exit 1
fi
rm "$WORK_DIR/service project/input/nested/added.txt"
run_observed
if grep -q 'Cache hit: native task (export child child' "$WORK_DIR/observed.log"; then
  echo "FAIL: deleting a glob input reused the child task" >&2
  exit 1
fi
if grep -q 'nested/added.txt' "$report"; then
  echo "FAIL: deleted input remains in the child product report" >&2
  exit 1
fi
if "${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play parent-unselected.lua > "$WORK_DIR/unselected.log" 2>&1; then
  echo "FAIL: unselected child export was accepted" >&2
  exit 1
fi
grep -q 'cannot consume an unselected moonstone.child export' "$WORK_DIR/unselected.log"
echo "PASS: moonstone.child selects products and invalidates edited, added and deleted inputs"

reject_child() {
  sed "s|moonstone.child(.*):partiture|$1:partiture|" parent.lua > invalid.lua
  if "${LUA_BIN:-lua}" "$BALLAD_ROOT/src/main.lua" play invalid.lua > invalid.log 2>&1; then
    echo "FAIL: accepted $1" >&2
    exit 1
  fi
  grep -Fq "$2" invalid.log || { cat invalid.log; exit 1; }
}
reject_child 'moonstone.child(".", { name = "self" })' 'child cannot be the root project'
reject_child 'moonstone.child("../outside")' 'relative project directory'
reject_child 'moonstone.child("/absolute")' 'relative project directory'
reject_child 'moonstone.child("plugins")' 'has no moonstone.toml'
reject_child 'moonstone.child("service project", { name = "../bad" })' 'safe output name'
reject_child 'moonstone.orbit("child")' 'Use moonstone.child'
ln -s .. escape
reject_child 'moonstone.child("escape")' 'path escapes the root project'
echo "PASS: child export rejects unsafe paths and names and explains migration"
