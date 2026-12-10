local ballad = require("ballad")

return ballad.partiture(function(p)
	local moonstone = p:use(ballad.plugins.moonstone)
	local layout = p:use(ballad.plugins.layout)

	local project = moonstone.project({
		root = ".",
	})

	local app = layout.libexec(project, {
		name = "ballad",
		entry = "src/main.lua",
		bin = "ballad",
		interpreter = "lua",
		include = {
			"src/**",
		},
		-- The release is target "any": LuaFileSystem is a declared runtime
		-- dependency that Moonstone builds for each consumer, so this host's
		-- lfs binary stays out of the archive.
		native_modules = false,
	})

	local registry_artifact = moonstone.registry.package(app, {
		name = project.registry_name or "moonstone/ballad",
		version = project.version,
		target = "any",
		runtime = project.runtime_spec or "moonstone/lua@5.4",
		lua_abi = project.lua_abi or "5.4",
		description = project.description,
		-- Package the project README (declared via `readme = "./README.md"` in
		-- moonstone.toml [package], or auto-detected as ./REGISTRY_README.md,
		-- then ./README.md) as the README.md sidecar uploaded by publish.sh.
		readme = project.readme,
		readme_content = project.readme_content,
	})

	p.sink.directory(app, {
		out = "dist/ballad",
		file_graph = true,
	})
	p.sink.artifact(registry_artifact, {
		out = "dist/ballad/registry-artifact",
	})
end)
