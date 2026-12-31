-- finding files by their name and by what they hold. wraith goes through the folders; what is asked for, how much of it
-- fits and how it is told are decided here.
local M = {}

local most = 200
local widest = 32768
local furthest = 10000

-- line writes a pattern or a path in one short line, with its references before it is cut.
local function line(text, limit)
	text = wraith.standins.redact(text):gsub("%c", " ")
	if #text > limit then
		text = text:sub(1, limit):gsub("[\128-\191]*$", ""):gsub("[\194-\244]$", "") .. "…"
	end
	return text
end

-- below turns a glob that names the searched folder into one from there, whose slash in front keeps it from matching
-- names further down. it returns nothing and why for one that leads anywhere else.
local function below(glob, path)
	local home = os.getenv("HOME")
	if home and glob:sub(1, 2) == "~/" then
		glob = home .. glob:sub(2)
	end
	local folder = wraith.standins.redact(path == "/" and path or path .. "/")
	if glob:sub(1, #folder) == folder then
		glob = glob:sub(#folder)
	elseif glob:sub(1, 1) == "/" then
		return nil, "the glob is not below the searched directory: give that one as path."
	end
	if ("/" .. glob .. "/"):find("/../", 1, true) then
		return nil, "a glob cannot lead out of the searched directory: give the other one as path."
	end
	return glob
end

-- count writes a number with its noun.
local function count(number, one, many)
	return number .. " " .. (number == 1 and one or many)
end

-- written puts matches into lines, with those around them, each line once, until room runs out. it returns the text,
-- how many matches it holds and of how many files.
local function written(matches, named, room)
	local out, used, held, files, matched = {}, 0, 0, 0, {}
	for _, one in ipairs(matches) do
		matched[one.path .. "\n" .. one.line] = true
	end

	local path, last = nil, 0
	for _, one in ipairs(matches) do
		local first, rows, size = one.line - #one.before, {}, 0
		local fresh = one.path ~= path
		local at = fresh and 0 or last
		local function row(text)
			rows[#rows + 1], size = text, size + #text + 1
		end
		local function add(number, sign, text)
			if number > at then
				row(named(one.path) .. sign .. number .. sign .. " " .. text)
				at = number
			end
		end
		if held > 0 and #one.before + #one.after > 0 and (fresh or first > at + 1) then
			row("--")
		end
		for index, text in ipairs(one.before) do
			add(first + index - 1, "-", text)
		end
		add(one.line, ":", one.text)
		for index, text in ipairs(one.after) do
			if matched[one.path .. "\n" .. one.line + index] then
				break
			end
			add(one.line + index, "-", text)
		end

		if held > 0 and used + size > room then
			break
		end
		for _, text in ipairs(rows) do
			out[#out + 1] = text
		end
		held, used, files = held + 1, used + size, files + (fresh and 1 or 0)
		path, last = one.path, at
	end
	return table.concat(out, "\n"), held, files
end

-- listed puts names into lines until room runs out, and says how many fit.
local function listed(names, named, room)
	local out, used = {}, 0
	for _, name in ipairs(names) do
		name = named(name)
		used = used + #name + 1
		if used > room and #out > 0 then
			break
		end
		out[#out + 1] = name
	end
	return table.concat(out, "\n"), #out
end

-- missing says what a search did not look at.
local function missing(result)
	local text = ""
	if result.truncated == "files" then
		text = "\nonly the first 100000 files were looked at: give a path below this one."
	elseif result.truncated == "time" then
		text = "\nthe search ended after 20 seconds with files left: give a path below this one."
	end
	if result.skipped > 0 then
		text = text .. "\nleft out: " .. count(result.skipped, "file or folder", "files or folders")
		text = text .. " over 4 mib or not readable."
	end
	return text
end

-- setup registers the two tools. host has what quill's tools share.
function M.setup(host)
	-- tool registers one of them. ask turns the arguments into options of the search, and tell its result into what the
	-- row says and what the assistant is told.
	local function tool(name, description, properties, folders, ask, tell)
		local function look(ctx, args, at)
			local directory = ctx.data.directory
			local path = host.absolute(at or ".", directory)
			local where = path == directory and "." or host.shown(path, directory)
			local head = '"' .. line(args.pattern, 60) .. '" in ' .. line(where, 80)
			local function finish(result, text, details)
				local state = { row = name .. " " .. head .. " · " .. result, text = text }
				wraith.invocation.finish(ctx.invocation.id, { details = details, state = state })
			end
			local function ends(result, text)
				finish(result, text, { kind = "read", path = path, text = text })
			end

			if host.private(path) then
				return finish("refused", "not searched: " .. host.secret)
			end
			-- what is wrong with the arguments is told before the path is looked at, or asked about like what is there: an
			-- answer at once would say whether it exists.
			local options = ask(args)
			options.limit = most
			if options.files then
				local glob, wrong = below(options.files, path)
				if not glob then
					return finish("refused", "not searched: " .. wrong)
				end
				options.files = glob
			end
			local info, problem = host.stat(path)
			if not info then
				return ends("failed", "not searched: " .. problem)
			end
			if not info.exists then
				return ends("no such " .. (folders and "directory" or "path"), "there is no " .. where .. ".")
			end
			if info.type ~= "directory" and (folders or info.type ~= "file") then
				return ends("not a directory", where .. " is not a directory.")
			end

			local function named(found)
				if info.type == "file" then
					return where
				end
				return path == directory and found or (where == "/" and "" or where) .. "/" .. found
			end
			local room = math.max(256, math.min(widest, ctx.data.budget - 600))
			local started, why = pcall(wraith.fs.search_async, path, options, function(found)
				wraith.resource.release(found.resource.id)
				if found.data.state == "cancelled" then
					return
				end
				if found.data.state ~= "completed" then
					return ends("failed", "not searched: " .. tostring(found.data.error))
				end
				local result = found.data.result
				local said, text = tell(args, result, named, room)
				ends(said, head .. " · " .. text .. missing(result))
			end)
			if not started then
				ends("failed", "not searched: " .. tostring(why):gsub("^.-fs%.search: ", ""))
			end
		end

		properties.pattern.type, properties.pattern.minLength = "string", 1
		wraith.tools.register(name, {
			description = description,
			preview = { subject = "/pattern" },
			inline = true,
			free_text = true,
			references = true,
			approval = "none",
			run = host.run,
			parameters = {
				type = "object",
				properties = properties,
				required = { "pattern" },
				additionalProperties = false,
			},
			prepare = function(ctx)
				local args = ctx.data.arguments
				-- the pattern keeps a reference and finds its places; a path with one is that of the file.
				if not (args.path or ""):find("wraith::", 1, true) then
					return look(ctx, args, args.path)
				end
				wraith.standins.fill({ text = args.path }, function(filled)
					look(ctx, args, filled.data.ok and filled.data.result.text or args.path)
				end)
			end,
		})
	end

	tool(
		"grep",
		"Search the text of files, in place of grep or rg in a shell. Matches come as path:line: text. What git "
			.. "ignores and binary files are left out. The reply gives the offset when more follows.",
		{
			pattern = { description = "RE2 regular expression, matched one line at a time" },
			path = { type = "string", description = "file or directory; the working directory when omitted" },
			glob = { type = "string", description = "only these files, such as *.go or src/**/*.ts" },
			ignore_case = { type = "boolean" },
			context = { type = "integer", minimum = 0, maximum = 10, description = "lines around each match" },
			offset = { type = "integer", minimum = 0, maximum = furthest, description = "matches to skip" },
		},
		false,
		function(args)
			return {
				pattern = args.pattern,
				files = args.glob,
				ignore_case = args.ignore_case,
				context = args.context,
				offset = args.offset,
			}
		end,
		function(args, result, named, room)
			local skipped = args.offset or 0
			if #result.matches == 0 then
				local none = skipped > 0 and "no matches after the first " .. skipped or "no matches"
				return none, none .. "."
			end
			local text, held, files = written(result.matches, named, room)
			local said = count(held, "match", "matches") .. " in " .. count(files, "file", "files")
			local more = held < #result.matches or result.next_offset
			if more then
				said = "matches " .. (skipped + 1) .. "-" .. (skipped + held) .. " in " .. count(files, "file", "files")
			end
			local follows = more and "; more follow: repeat the call with offset " .. (skipped + held) or ""
			if more and skipped + held > furthest then
				follows = "; more follow: narrow the pattern to see them"
			end
			return said, said .. follows .. ":\n" .. text
		end
	)

	tool(
		"glob",
		"Find files by name, in place of find or ls -R, last changed first. What git ignores is left out.",
		{
			pattern = { description = "such as **/*.go" },
			path = { type = "string", description = "directory; the working directory when omitted" },
		},
		true,
		function(args)
			return { files = args.pattern, sort = "modified" }
		end,
		function(_, result, named, room)
			if #result.files == 0 then
				return "no files", "no files."
			end
			local text, held = listed(result.files, named, room)
			local said = count(held, "file", "files")
			if held == #result.files and not result.next_offset then
				return said, said .. ":\n" .. text
			end
			return "the first " .. said,
				"the " .. said .. " changed last; narrow the pattern to see the others:\n" .. text
		end
	)
end

return M
