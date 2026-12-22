-- Packages' native libraries in libexec layouts (ballad.native_libraries).
package.path = "src/?.lua;src/?/init.lua;" .. package.path
local native = require("ballad.native_libraries")
local fs = require("ballad.fs")

local root = os.tmpname()
os.remove(root)
local store = root .. "/store/abc-hydronium/ink-0.8.2"
assert(os.execute("mkdir -p '" .. root .. "/.moonstone/env/lib/native' '" .. store .. "/files'"))
for _, name in ipairs({ "libyogacore.so", "libyogacore.dylib", "libyogacore.dll" }) do
  fs.write_file(store .. "/files/" .. name, name)
  assert(os.execute("ln -s '" .. store .. "/files/" .. name .. "' '" .. root .. "/.moonstone/env/lib/native/" .. name .. "'"))
end
fs.write_file(root .. "/.moonstone/env/lib/native/orphan.dylib", "no owner")

local meta = { root = root, packages = { { name = "hydronium/ink", artifact_path = store }, { name = "other", artifact_path = root .. "/store/x" } } }

local libs, owners = native.collect(meta, { native_extensions = { "dylib" } })
table.sort(libs, function(a, b) return a.relative < b.relative end)
assert(#libs == 2, "the dylibs only: " .. #libs)
assert(libs[1].relative == "libyogacore.dylib" and libs[1].src == store .. "/files/libyogacore.dylib", libs[1].src)
assert(libs[2].relative == "orphan.dylib")
assert(#owners == 1 and owners[1] == "MOONSTONE_PACKAGE_ROOT_HYDRONIUM_INK", table.concat(owners, ","))

local so = native.collect(meta, { native_extensions = { "so" } })
assert(#so == 1 and so[1].relative == "libyogacore.so")
local host = native.collect(meta)
assert(#host >= 1, "the host's own")
assert(native.package_root_env("moonstone/alter-json") == "MOONSTONE_PACKAGE_ROOT_MOONSTONE_ALTER_JSON")
assert(#native.collect({ root = root .. "/none" }) == 0, "no env: nothing")

os.execute("rm -rf '" .. root .. "'")
print("PASS: native libraries ship with their owners' package roots")
