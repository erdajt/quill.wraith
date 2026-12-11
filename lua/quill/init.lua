-- quill gives the assistant three tools for the user's files: read, edit and write. reading is answered at
-- once. a change is never written here: the tool works out the file as it would be and hands it to wraith,
-- which shows the user the diff, asks whoever the mode says must be asked, writes it and can undo it.
local match = require("quill.match")
local check = require("quill.check")

local M = {}

local largest = 1048576
local longest = 2000
local seen = {}

-- absolute resolves a path the assistant gave against the conversation's directory, without `.` and `..`.
local function absolute(path, directory)
	path = path:gsub("^%s+", ""):gsub("%s+$", "")
	local home = os.getenv("HOME")
	if home and (path == "~" or path:sub(1, 2) == "~/") then
		path = home .. path:sub(2)
	end
	if path:sub(1, 1) ~= "/" then
		path = directory .. "/" .. path
	end
	local parts = {}
	for part in path:gmatch("[^/]+") do
		if part == ".." then
			parts[#parts] = nil
		elseif part ~= "." then
			parts[#parts + 1] = part
		end
	end
	return "/" .. table.concat(parts, "/")
end

-- shown names a file as the conversation does: from its directory when it lies under it.
local function shown(path, directory)
	if path:sub(1, #directory + 1) == directory .. "/" then
		return path:sub(#directory + 2)
	end
	return path
end

-- count writes a number with its noun, singular for one.
local function count(number, noun)
	return number .. " " .. noun .. (number == 1 and "" or "s")
end

-- private reports a path where wraith keeps the values the user does not show the assistant.
local function private(path)
	local kept = wraith.paths.stdpath("config") .. "/variables"
	return path == kept or path:sub(1, #kept + 1) == kept .. "/"
end

-- stat describes a path, following links, or says it is not there.
local function stat(path)
	local found, info = pcall(wraith.fs.stat, path, { follow = true, missing_ok = true })
	if not found then
		return nil, tostring(info)
	end
	return info
end

-- remember notes that the conversation has the file as it now stands in front of it.
local function remember(session, path)
	local info = stat(path)
	seen[session] = seen[session] or {}
	seen[session][path] = info and info.exists and { size = info.size, modified = info.modified_ms } or true
end

-- load reads a whole file of text for a change. it returns nothing and why for one that cannot be changed here.
local function load(path, name)
	local info, problem = stat(path)
	if not info then
		return nil, problem
	end
	if not info.exists then
		return nil, nil, false
	end
	if info.type ~= "file" then
		return nil, name .. " is not a file."
	end
	if info.size > largest then
		return nil, name .. " is larger than 1 mib: change it with a command."
	end
	local read, result = pcall(wraith.fs.read, path, { max_bytes = largest })
	if not read then
		return nil, tostring(result)
	end
	if result.data:find("%z") then
		return nil, name .. " is not text."
	end
	return result.data, nil, true
end

-- numbered writes lines of a file with their numbers, each cut to what a line may take, until room runs out.
-- it returns the text and the last line that fit.
local function numbered(lines, from, to, room)
	local out, used, last = {}, 0, from - 1
	for index = from, to do
		local line = lines[index]
		if #line > longest then
			line = line:sub(1, longest):gsub("[\128-\191]*$", ""):gsub("[\194-\244]$", "")
				.. " … [line cut: "
				.. #lines[index]
				.. " bytes]"
		end
		local row = index .. "\t" .. line
		if used + #row + 1 > room and last >= from then
			break
		end
		out[#out + 1], used, last = row, used + #row + 1, index
	end
	return table.concat(out, "\n"), last
end

-- placeholder finds a line that stands for text the assistant left out, such as "... rest of the file ...".
local function placeholder(content, before)
	local words =
		{ "rest of", "existing", "remaining", "unchanged", "as before", "previous code", "omitted", "stays the same" }
	local number = 0
	for line in (content .. "\n"):gmatch("(.-)\n") do
		number = number + 1
		local said = line:lower()
		if #line <= 120 and (said:find("...", 1, true) or said:find("…", 1, true)) then
			for _, word in ipairs(words) do
				if said:find(word, 1, true) and not (before and before:find(line, 1, true)) then
					return number, (line:gsub("^%s+", ""))
				end
			end
		end
	end
end

function M.setup(options)
	options = options or {}
	for name in pairs(options) do
		assert(name == "check", "unknown quill option: " .. tostring(name))
	end
	assert(options.check == nil or type(options.check) == "boolean", "quill check is true or false")
	local checks = options.check ~= false
	local capabilities = wraith.capabilities
	assert(
		capabilities.tool_inline and capabilities.tool_changes and capabilities.filesystem,
		"quill needs a wraith that makes a tool's change to a file itself"
	)

	-- answer ends a call with words for the assistant and the line its row shows.
	local function answer(ctx, row, text)
		wraith.invocation.finish(ctx.invocation.id, { text = text, summary = row })
	end

	-- propose ends a call with the file as it would be, for wraith to make of it what the mode says, and with
	-- what a syntax check of it found.
	local function propose(ctx, path, name, row, content, text)
		local function hand(problem)
			if problem then
				text = text
					.. "\nthe file does not parse as it would now stand; fix it with another change:\n"
					.. problem
			end
			seen[ctx.data.session] = seen[ctx.data.session] or {}
			seen[ctx.data.session][path] = true
			wraith.invocation.finish(ctx.invocation.id, {
				text = text,
				summary = row .. " " .. name,
				change = { path = path, content = content },
			})
		end
		if checks then
			check.run(path, content, hand)
		else
			hand(nil)
		end
	end

	wraith.tools.register("read", {
		description = "Read a file of the user's, or list a directory. Each line comes as its number, a tab and "
			.. "the text; the number and the tab are not part of the file. A long file is read in parts: the reply "
			.. "says how many lines there are and which offset to ask for next. Use this in place of cat, head, "
			.. "tail or sed -n.",
		inline = true,
		free_text = true,
		parameters = {
			type = "object",
			properties = {
				path = {
					type = "string",
					minLength = 1,
					description = "the file or directory, absolute or from the working directory",
				},
				offset = {
					type = "integer",
					description = "the line to start at, 1 when omitted; a negative number counts back from the last line",
				},
				limit = {
					type = "integer",
					minimum = 1,
					description = "how many lines to return; as many as fit when omitted",
				},
			},
			required = { "path" },
			additionalProperties = false,
		},
		run = function(ctx)
			local args, directory = ctx.data.arguments, ctx.data.directory
			local path = absolute(args.path, directory)
			local name = shown(path, directory)
			if private(path) then
				return answer(
					ctx,
					"read " .. name .. " · refused",
					"not read: that is where the user's private values are kept."
				)
			end
			local info, problem = stat(path)
			if not info then
				return answer(ctx, "read " .. name .. " · failed", "not read: " .. problem)
			end
			if not info.exists then
				return answer(ctx, "read " .. name .. " · no such file", "there is no " .. name .. ".")
			end
			if info.type == "directory" then
				local listed, result = pcall(wraith.fs.list, path, { limit = 400 })
				if not listed then
					return answer(ctx, "read " .. name .. " · failed", "not listed: " .. tostring(result))
				end
				local names = {}
				for _, entry in ipairs(result.entries) do
					names[#names + 1] = entry.name .. (entry.type == "directory" and "/" or "")
				end
				table.sort(names)
				local head = name .. " is a directory of " .. (#names == 1 and "1 entry" or #names .. " entries")
				if result.truncated then
					head = name .. " is a directory; its first " .. #names .. " entries"
				end
				return answer(ctx, "listed " .. name .. " · " .. #names, head .. ":\n" .. table.concat(names, "\n"))
			end
			if info.type ~= "file" then
				return answer(ctx, "read " .. name .. " · not a file", name .. " is not a file.")
			end
			if info.size > 4 * largest then
				return answer(
					ctx,
					"read " .. name .. " · too large",
					name
						.. " holds "
						.. info.size
						.. " bytes, more than is read at once: read part of it with a command such as sed -n."
				)
			end
			local read, result = pcall(wraith.fs.read, path, { max_bytes = 4 * largest })
			if not read then
				return answer(ctx, "read " .. name .. " · failed", "not read: " .. tostring(result))
			end
			if result.data:sub(1, 8192):find("%z") then
				return answer(
					ctx,
					"read " .. name .. " · not text",
					name .. " is not text: " .. info.size .. " bytes."
				)
			end
			local lines = match.split(result.data)
			if #lines == 0 then
				remember(ctx.data.session, path)
				return answer(ctx, "read " .. name .. " · empty", name .. " is empty.")
			end
			local from = args.offset or 1
			if from < 0 then
				from = math.max(1, #lines + from + 1)
			end
			from = math.max(1, from)
			if from > #lines then
				return answer(
					ctx,
					"read " .. name .. " · past the end",
					name .. " has " .. count(#lines, "line") .. "; line " .. from .. " is past its end."
				)
			end
			local to = math.min(#lines, from + (args.limit or #lines) - 1)
			local text, last = numbered(lines, from, to, math.max(256, ctx.data.budget - 200))
			local span = "lines " .. from .. "-" .. last .. " of " .. #lines
			local head = name .. " · " .. span
			if last < #lines then
				head = head .. "; more follows: repeat the call with offset " .. (last + 1)
			end
			remember(ctx.data.session, path)
			answer(ctx, "read " .. name .. " · " .. span, head .. ":\n" .. text)
		end,
	})

	wraith.tools.register("edit", {
		description = "Change part of a file: replace old_string with new_string. old_string is the text exactly "
			.. "as it stands in the file, without line numbers, and enough of it to be in one place only: when the "
			.. "text repeats, include a line or two around it. Set replace_all to change every place, as for a "
			.. "rename. Use this for any change to a file that exists, in place of write, sed or a heredoc. The "
			.. "user is shown the change as a diff and, depending on their mode, asked before it is made.",
		inline = true,
		free_text = true,
		parameters = {
			type = "object",
			properties = {
				path = {
					type = "string",
					minLength = 1,
					description = "the file, absolute or from the working directory",
				},
				old_string = {
					type = "string",
					minLength = 1,
					description = "the text to replace, exactly as the file has it",
				},
				new_string = { type = "string", description = "the text to put in its place; empty to delete" },
				replace_all = { type = "boolean", description = "replace every occurrence; false when omitted" },
			},
			required = { "path", "old_string", "new_string" },
			additionalProperties = false,
		},
		run = function(ctx)
			local args, directory = ctx.data.arguments, ctx.data.directory
			local path = absolute(args.path, directory)
			local name = shown(path, directory)
			local function refuse(why, text)
				answer(ctx, "edit " .. name .. " · " .. why, "nothing was changed: " .. text)
			end
			if private(path) then
				return refuse("refused", "that is where the user's private values are kept.")
			end
			if args.old_string == args.new_string then
				return refuse("no change", "old_string and new_string are the same.")
			end
			local before, problem, exists = load(path, name)
			if not before then
				if exists == false then
					return refuse("no such file", "there is no " .. name .. ". to create it, use write.")
				end
				return refuse("failed", problem)
			end
			local content, done = match.replace(before, args.old_string, args.new_string, args.replace_all == true)
			if not content then
				if done.kind == "many" then
					local where = table.concat(done.lines, ", ", 1, math.min(#done.lines, 12))
					return refuse(
						"matches " .. #done.lines .. " places",
						"old_string matches "
							.. #done.lines
							.. " places in "
							.. name
							.. ", at lines "
							.. where
							.. ". add the lines around the one you mean until it matches one place, or set replace_all to change them all."
					)
				end
				local lines = match.split(before)
				if not done.from then
					return refuse(
						"not found",
						"old_string is not in "
							.. name
							.. ", and nothing in it comes close. read the file and copy the text from it."
					)
				end
				local from, to = math.max(1, done.from - 1), math.min(#lines, done.to + 1)
				local near = numbered(lines, from, to, math.max(256, ctx.data.budget - 400))
				return refuse(
					"not found",
					"old_string is not in "
						.. name
						.. " as you wrote it. the closest text is at lines "
						.. done.from
						.. "-"
						.. done.to
						.. "; copy old_string from it:\n"
						.. near
				)
			end
			if #content > largest then
				return refuse("too large", name .. " would be larger than 1 mib.")
			end

			local lines = match.split(content)
			local added = #match.split(done.new)
			local from, to = math.max(1, done.line - 2), math.min(#lines, done.line + added + 1)
			local text = "replaced " .. count(done.count, "place") .. " in " .. name .. "."
			if done.how then
				text = text .. " old_string was not in the file exactly as written: " .. done.how .. "."
			end
			if done.count == 1 and #lines > 0 then
				text = text .. " the file now reads, at lines " .. from .. "-" .. math.min(to, from + 39) .. ":\n"
				text = text .. numbered(lines, from, math.min(to, from + 39), math.max(256, ctx.data.budget - 400))
			end
			propose(ctx, path, name, "edit", content, text)
		end,
	})

	wraith.tools.register("write", {
		description = "Create a file, or replace one whole. content is the complete file: never a part of it with "
			.. "a note that the rest stays as it is. A file that exists must have been read in this conversation "
			.. "before it is replaced; to change part of one, use edit. Directories that are missing are made. "
			.. "The user is shown the change as a diff and, depending on their mode, asked before it is made.",
		inline = true,
		free_text = true,
		parameters = {
			type = "object",
			properties = {
				path = {
					type = "string",
					minLength = 1,
					description = "the file, absolute or from the working directory",
				},
				content = { type = "string", description = "everything the file holds afterwards" },
			},
			required = { "path", "content" },
			additionalProperties = false,
		},
		run = function(ctx)
			local args, directory = ctx.data.arguments, ctx.data.directory
			local path = absolute(args.path, directory)
			local name = shown(path, directory)
			local function refuse(why, text)
				answer(ctx, "write " .. name .. " · " .. why, "nothing was written: " .. text)
			end
			if private(path) then
				return refuse("refused", "that is where the user's private values are kept.")
			end
			if #args.content > largest then
				return refuse("too large", "the content is larger than 1 mib.")
			end
			local before, problem, exists = load(path, name)
			if not before and exists ~= false then
				return refuse("failed", problem)
			end
			if exists then
				local known = seen[ctx.data.session] and seen[ctx.data.session][path]
				if not known then
					return refuse(
						"not read yet",
						name
							.. " exists and you have not read it in this conversation. read it first, or change part of it with edit."
					)
				end
				local info = stat(path)
				if
					type(known) == "table"
					and info
					and (info.size ~= known.size or info.modified_ms ~= known.modified)
				then
					return refuse(
						"changed since read",
						name .. " changed after you read it. read it again before you replace it."
					)
				end
			end
			local at, line = placeholder(args.content, before)
			if at then
				return refuse(
					"left text out",
					"line "
						.. at
						.. " of the content stands for text you left out ("
						.. line
						.. "). write the whole file, or change part of it with edit."
				)
			end
			local lines = #match.split(args.content)
			local text = (exists and "replaced " or "created ") .. name .. " with " .. count(lines, "line") .. "."
			propose(ctx, path, name, "write", args.content, text)
		end,
	})
end

return M
