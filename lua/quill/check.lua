-- a syntax check of a file as it would be after a change, by the checker its language comes with, when that
-- is installed. what the checker says goes to the assistant with the change; nothing is held back for it.
local M = {}

local parse = "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read(), sys.argv[1])"
local checkers = {
	go = { "gofmt", "-e", "-l" },
	py = { "python3", "-I", "-c", parse },
	sh = { "bash", "-n" },
	bash = { "bash", "-n" },
	zsh = { "zsh", "-n" },
	js = { "node", "--check" },
	mjs = { "node", "--check" },
	cjs = { "node", "--check" },
	rb = { "ruby", "-c" },
	lua = { "luac", "-p" },
}

local function folder()
	return wraith.paths.stdpath("cache") .. "/quill"
end

-- clear removes the copies of checks that wraith did not live to end.
function M.clear()
	pcall(wraith.fs.remove, folder(), { recursive = true })
end

-- last keeps the end of what a checker said, where the fault is named.
local function last(text, most)
	local lines = {}
	for line in text:gmatch("[^\n]+") do
		lines[#lines + 1] = line
	end
	return table.concat(lines, "\n", math.max(1, #lines - most + 1))
end

-- examine checks one text as the file at path would hold it and calls done with what the checker said is wrong,
-- or with nothing. the checker reads a copy named after the call, so two checks never share one, and runs beside it: in
-- the user's directory it might load what lies there.
local function examine(checker, extension, path, content, name, done)
	local directory = folder()
	local copy = directory .. "/check-" .. name:gsub("[^%w%-]", "") .. "." .. extension
	local argv = {}
	for index, word in ipairs(checker) do
		argv[index] = word
	end
	argv[#argv + 1] = copy
	local started = pcall(function()
		wraith.fs.mkdir(directory, { parents = true })
		wraith.fs.write(copy, content, { overwrite = true })
		wraith.process.start(
			{ argv = argv, cwd = directory, timeout_ms = 2000, max_output_bytes = 16384 },
			function(ctx)
				if not ctx.resource.final then
					return
				end
				local said
				local result = ctx.data.result
				if type(result) == "table" and type(result.exit_code) == "number" and result.exit_code > 0 then
					local read, page = pcall(wraith.process.output, ctx.resource.id, { stream = "stderr" })
					local text = read and page.data or ""
					if text ~= "" then
						local named = text:gsub(copy:gsub("%p", "%%%0"), (path:gsub("%%", "%%%%")))
						said = checker[1] .. ": " .. last(wraith.standins.redact(named), 6)
					end
				end
				pcall(wraith.resource.release, ctx.resource.id)
				pcall(wraith.fs.remove, copy)
				done(said)
			end
		)
	end)
	if not started then
		pcall(wraith.fs.remove, copy)
		done(nil)
	end
end

-- hidden is a text with its private values as references when one of them takes several lines: a checker quotes single
-- lines, and part of a value is no longer known for one.
local function hidden(text)
	local shown = wraith.standins.redact(text)
	if shown == text then
		return text
	end
	return select(2, shown:gsub("\n", "")) == select(2, text:gsub("\n", "")) and text or shown
end

-- decode says what is wrong with a text as json, or nothing.
local function decode(content)
	local sound, problem = pcall(wraith.json.decode, content)
	return not sound and "json: " .. tostring(problem):gsub("^.-:%d+: ", "") or nil
end

-- run checks content as the file at path would hold it and calls done with what is wrong, or with nothing when
-- it is sound, the language has no checker here, or the check did not end in two seconds. a file that did not
-- parse before the change either is not reported: it is in a dialect the checker does not read, or was broken
-- already. id names the call the check is for.
function M.run(path, content, before, id, done)
	local extension = path:match("%.([%w]+)$")
	extension = extension and extension:lower()
	if extension == "json" then
		local problem = decode(content)
		return done(problem and not (before and decode(before)) and problem or nil)
	end
	local checker = extension and checkers[extension]
	if not checker or not wraith.capabilities.process then
		return done(nil)
	end
	examine(checker, extension, path, hidden(content), id, function(problem)
		if not problem or not before then
			return done(problem)
		end
		examine(checker, extension, path, hidden(before), id .. "-before", function(already)
			done(not already and problem or nil)
		end)
	end)
end

return M
