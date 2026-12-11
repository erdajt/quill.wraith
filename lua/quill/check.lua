-- a syntax check of a file as it would be after a change, by the checker its language comes with, when that
-- is installed. what the checker says goes to the assistant with the change; nothing is held back for it.
local M = {}

local parse = "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read(), sys.argv[1])"
local checkers = {
	go = { "gofmt", "-e", "-l" },
	py = { "python3", "-c", parse },
	sh = { "bash", "-n" },
	bash = { "bash", "-n" },
	zsh = { "zsh", "-n" },
	js = { "node", "--check" },
	mjs = { "node", "--check" },
	cjs = { "node", "--check" },
	rb = { "ruby", "-c" },
	lua = { "luac", "-p" },
}
local serial = 0

-- last keeps the end of what a checker said, where the fault is named.
local function last(text, most)
	local lines = {}
	for line in text:gmatch("[^\n]+") do
		lines[#lines + 1] = line
	end
	return table.concat(lines, "\n", math.max(1, #lines - most + 1))
end

-- run checks content as the file at path would hold it and calls done with what is wrong, or with nothing
-- when it is sound, the language has no checker here, or the check did not end in two seconds.
function M.run(path, content, done)
	local extension = path:match("%.([%w]+)$")
	extension = extension and extension:lower()
	if extension == "json" then
		local sound, problem = pcall(wraith.json.decode, content)
		return done(not sound and "json: " .. tostring(problem):gsub("^.-:%d+: ", "") or nil)
	end
	local checker = extension and checkers[extension]
	if not checker or not wraith.capabilities.process then
		return done(nil)
	end

	serial = serial + 1
	local directory = wraith.paths.stdpath("cache") .. "/quill"
	local copy = directory .. "/check-" .. serial .. "." .. extension
	local argv = {}
	for index, word in ipairs(checker) do
		argv[index] = word
	end
	argv[#argv + 1] = copy
	local started = pcall(function()
		wraith.fs.mkdir(directory, { parents = true })
		wraith.fs.write(copy, content, { overwrite = true })
		wraith.process.start({ argv = argv, timeout_ms = 2000, max_output_bytes = 16384 }, function(ctx)
			if not ctx.resource.final then
				return
			end
			local said
			local result = ctx.data.result
			if type(result) == "table" and type(result.exit_code) == "number" and result.exit_code > 0 then
				local read, page = pcall(wraith.process.output, ctx.resource.id, { stream = "stderr" })
				local text = read and page.data or ""
				if text ~= "" then
					-- the checker read a copy: it is told about under the file's own name.
					local named = text:gsub(copy:gsub("%p", "%%%0"), (path:gsub("%%", "%%%%")))
					said = checker[1] .. ": " .. last(named, 6)
				end
			end
			pcall(wraith.resource.release, ctx.resource.id)
			pcall(wraith.fs.remove, copy)
			done(said)
		end)
	end)
	if not started then
		pcall(wraith.fs.remove, copy)
		done(nil)
	end
end

return M
