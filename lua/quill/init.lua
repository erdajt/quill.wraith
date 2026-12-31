-- quill gives the assistant its tools for the user's files: read, grep, glob, edit and write. each looks at the files
-- before anybody is asked about the call, so what the user decides on is what the assistant is told. a change is never
-- written here: quill works out the file as it would be, and wraith writes it once it is allowed and can undo it.
local match = require("quill.match")
local check = require("quill.check")
local search = require("quill.search")

local M = {}

local largest = 1048576
-- spare is what a change says beside the text of its file.
local spare = 16384
local longest = 2000
local seen = {}

-- absolute resolves a path the assistant gave against the conversation's directory, without `.` and `..`.
local function absolute(path, directory)
	path = path:gsub("^%s+", ""):reverse():gsub("^%s+", ""):reverse()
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

-- stat describes a path, following links, or says it is not there.
local function stat(path)
	local found, info = pcall(wraith.fs.stat, path, { follow = true, missing_ok = true })
	if not found then
		return nil, tostring(info)
	end
	return info
end

-- private reports a path where wraith keeps what the user does not show the assistant: the values of their
-- variables, the settings that hold a provider's key and a sign-in. a link to such a place is one too.
local function private(path)
	return wraith.paths.secret(path) == "in"
end

local secret =
	"that is where wraith keeps what the user does not show an assistant: their private values, keys and sign-ins."

-- joined puts lines that were handed over to those before them. nothing stands for all lines of a file.
local function joined(spans, more)
	if not spans or not more then
		return nil
	end
	local all, out = {}, {}
	for _, list in ipairs({ spans, more }) do
		for _, span in ipairs(list) do
			all[#all + 1] = { span[1], span[2] }
		end
	end
	table.sort(all, function(one, other)
		return one[1] < other[1]
	end)
	for _, span in ipairs(all) do
		local last = out[#out]
		if last and span[1] <= last[2] + 1 then
			last[2] = math.max(last[2], span[2])
		else
			out[#out + 1] = span
		end
	end
	return out
end

-- given reports whether all of some lines were handed over.
local function given(spans, from, to)
	for _, span in ipairs(spans or {}) do
		if from >= span[1] and to <= span[2] then
			return true
		end
	end
	return not spans
end

-- remember notes the hash of a file the conversation read, and which of its lines it was given. made and left are those
-- of what a change of the conversation's own would leave there, should the user let it be made.
local function remember(session, path, state)
	seen[session] = seen[session] or {}
	local kept, spans = seen[session][path], state.spans
	if spans and kept and state.whole == kept.whole then
		spans = joined(kept.spans, spans)
	elseif spans and kept and state.whole == kept.made then
		spans = joined(kept.left, spans)
	end
	seen[session][path] = { whole = state.whole, spans = spans, made = state.made, left = state.left }
end

-- known reports whether a file still holds what the conversation last had of it: what was read, or what the
-- conversation's own change left there. where it does, the lines it was given come with it.
local function known(session, path, text)
	local kept = seen[session] and seen[session][path]
	if not kept then
		return false, "unread"
	end
	local now = wraith.text.hash(text)
	if now == kept.made then
		return true, kept.left
	elseif now == kept.whole then
		return true, kept.spans
	end
	return false, "changed"
end

-- load reads a whole file of text for a change, with a token of how it stood. it returns nothing and why for
-- one that cannot be changed here.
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
	local read, result = pcall(wraith.fs.read, path, { token = true })
	if not read then
		return nil, tostring(result)
	end
	if result.data:find("%z") then
		return nil, name .. " is not text."
	end
	return { text = result.data, token = result.token }
end

-- numbered writes lines of a file with their numbers, each cut to what a line may take, until room runs out.
-- it returns the text and the last line that fit. part of a private value is no longer known for one, so the lines are
-- those of a text that has its references already.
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

local leaders = { "<!--", "{/*", "/*", "//", "--", "#", ";", "%", "*" }
local leftOut =
	{ "rest of", "existing", "remaining", "unchanged", "as before", "previous", "omitted", "stays the same", "same as" }
local opening = { "rest of", "the rest", "existing", "remaining", "previous", "unchanged", "same as", "omitted" }

-- placeholder finds a line that stands for text the assistant left out, such as "// ... rest of the file ...".
-- it is a line of words and not of code: one that opens with an ellipsis and a space, or a comment that opens
-- with such words and ends with an ellipsis. a spread, a variadic or a message that trails off is neither.
local function placeholder(content, before)
	local lines, starts = match.split(content)
	local dotted, numbers = {}, {}
	for _, dots in ipairs({ "...", "…" }) do
		for _, at in ipairs(match.found(content, dots)) do
			local number = match.line(starts, at)
			if not dotted[number] and #lines[number] <= 120 then
				dotted[number] = true
				numbers[#numbers + 1] = number
			end
		end
	end
	table.sort(numbers)

	for _, number in ipairs(numbers) do
		local line = lines[number]
		local body, comment = line:gsub("^%s+", ""):gsub("%s+$", ""), false
		for _, leader in ipairs(leaders) do
			if body:sub(1, #leader) == leader then
				body, comment = body:sub(#leader + 1):gsub("^%s+", ""), true
				break
			end
		end
		body = body:gsub("%s*%*/}?$", ""):gsub("%s*%-%->$", ""):lower()
		local opens = body:find("^%.%.%.%s") or body:find("^…%s")
		local closes = comment and (body:sub(-3) == "..." or body:sub(-3) == "…")
		if closes and not opens then
			closes = false
			for _, word in ipairs(opening) do
				closes = closes or body:sub(1, #word) == word
			end
		end
		if (opens or closes) and not body:find('[={%["]') then
			for _, word in ipairs(leftOut) do
				if body:find(word, 1, true) and not (before and before:find(line, 1, true)) then
					return number, (line:gsub("^%s+", ""))
				end
			end
		end
	end
end

-- unfilled names a reference a new text of a file holds in place of the private text that stands there now. one the
-- conversation can fill in was filled in before.
local function unfilled(content, file)
	local function references(text)
		local held = {}
		for name in text:gmatch("wraith::[%u_][%u%d_]*") do
			held[name] = (held[name] or 0) + 1
		end
		return held
	end
	local written = references(content)
	if not next(written) then
		return nil
	end
	local literal, shown = references(file.text), references(wraith.standins.redact(file.text))
	for name, times in pairs(written) do
		local before = literal[name] or 0
		if times > before and (shown[name] or 0) > before then
			return name
		end
	end
end

-- missed says why an edit found no place for itself in a file, and shows the lines that come closest where the
-- conversation was given those. text is the file as a reading shows it.
local function missed(ctx, path, name, file, text, done)
	if done.kind == "many" then
		local where = table.concat(done.lines, ", ", 1, math.min(#done.lines, 12))
		if #done.lines > 12 then
			where = where .. " and " .. (#done.lines - 12) .. " more"
		end
		return "matches " .. #done.lines .. " places",
			"old_string matches "
				.. #done.lines
				.. " places in "
				.. name
				.. ", at lines "
				.. where
				.. ". add the lines around the one you mean until it matches one place, or set replace_all to change them all."
	end
	if done.kind == "common" then
		return "too common",
			"old_string is not in "
				.. name
				.. " exactly as you wrote it, and its longest line stands there too often to look for it "
				.. "written another way. copy old_string exactly, or add a line that stands there only a few times."
	end
	if not done.from then
		return "not found",
			"old_string is not in "
				.. name
				.. ", and nothing in it comes close. read the file and copy the text from it."
	end

	local close = "old_string is not in "
		.. name
		.. " as you wrote it. the closest text is at lines "
		.. done.from
		.. "-"
		.. done.to
	local had, spans = known(ctx.data.session, path, file.text)
	if not had or not given(spans, done.from, done.to) then
		return "not found", close .. ". read those lines and copy old_string from them."
	end
	local lines = match.split(text)
	local from, to = math.max(1, done.from - 1), math.min(#lines, done.to + 1)
	from = given(spans, from, done.to) and from or done.from
	to = given(spans, from, to) and to or done.to
	local near = numbered(lines, from, to, math.max(256, ctx.data.budget - 400))
	return "not found", close .. "; copy old_string from it:\n" .. near
end

-- failed tells why one of several edits cannot be made, in terms of the file and not of what earlier edits made of it.
local function failed(ctx, path, name, file, index, edit, done)
	local text = wraith.standins.redact(file.text)
	if index > 1 then
		local there, first = match.replace(text, edit.old, edit.new, edit.all)
		local many = not there and first.kind == "many"
		if done.kind == "many" and not many then
			return "matches " .. #done.lines .. " places",
				"old_string matches "
					.. #done.lines
					.. " places once the edits before it are made. add the lines around the one you mean, or set replace_all."
		elseif done.kind ~= "many" and (there or many) then
			return "not found",
				"an earlier edit of this call changed that text. write old_string as the edits before it leave the file, or make both changes in one edit."
		end
		done = first
	end
	return missed(ctx, path, name, file, text, done)
end

-- replaced makes the edits of a call one after the other, each with the time of a callback of its own. it hands on the
-- text they leave and what was done: that text as a reading shows it, how many places, the first byte of it that
-- changed, the text the last edit put in, and what was forgiven. when one cannot be made it hands on nothing, why, and
-- what the assistant is told. each edit is made in what the assistant was shown first, so that one with a guess at a
-- private value is not found, right or wrong, and in the file only where that comes to the same.
local function replaced(ctx, path, name, file, edits, hand)
	local redact = wraith.standins.redact
	local content, all = file.text, { shown = redact(file.text), count = 0, at = math.huge, how = "" }
	local function step(index)
		local given = edits[index]
		if not given then
			return hand(content, all)
		end
		local which = #edits > 1 and "edit " .. index .. " of " .. #edits .. ": " or ""
		if given.old_string == given.new_string then
			return hand(nil, "no change", which .. "old_string and new_string are the same.")
		end
		local edit = { old = redact(given.old_string), new = redact(given.new_string), all = given.replace_all == true }
		local shown, done = match.replace(all.shown, edit.old, edit.new, edit.all)
		if not shown then
			return wraith.schedule(function()
				local why, text = failed(ctx, path, name, file, index, edit, done)
				hand(nil, why, which .. text)
			end)
		end
		local changed = shown
		if content ~= all.shown or edit.old ~= given.old_string or edit.new ~= given.new_string then
			changed = match.replace(content, given.old_string, given.new_string, edit.all)
			if not changed or redact(changed) ~= shown then
				return hand(
					nil,
					"private value",
					which
						.. "old_string holds a private value that cannot be matched here, or cannot be told apart from one. leave references out of it and add lines around it that have none."
				)
			end
		end
		if #changed > largest - spare then
			local text = name .. " would be larger than what can be changed at once, a little under 1 mib."
			return hand(nil, "too large", which .. text)
		end

		-- in one assignment with two fields the lua wraith runs on puts the name of a field into content.
		content = changed
		all.shown, all.new = shown, done.new
		all.count, all.at = all.count + done.count, math.min(all.at, done.at)
		if done.how then
			local whose = #edits > 1 and " old_string of edit " .. index or " old_string"
			all.how = all.how .. whose .. " was not in the file exactly as written: " .. done.how .. "."
		end
		wraith.schedule(function()
			step(index + 1)
		end)
	end
	step(1)
end

function M.setup(options)
	options = options or {}
	for name in pairs(options) do
		assert(name == "check", "unknown quill option: " .. tostring(name))
	end
	assert(options.check == nil or type(options.check) == "boolean", "quill check is true or false")
	local checks = options.check ~= false
	check.clear()
	assert(
		wraith.capabilities.tool_change_counts
			and wraith.capabilities.files_restore
			and wraith.capabilities.paths_secret
			and wraith.capabilities.files_search
			and wraith.capabilities.standins_redact,
		"quill needs a wraith that writes a tool's change to a file, says what it did, can put it back, searches files and knows what it keeps to itself"
	)

	-- refused ends the look at a call that does nothing: nobody is asked about it, and the assistant is told why.
	local function refused(ctx, row, text)
		wraith.invocation.finish(ctx.invocation.id, { state = { row = row, text = text } })
	end

	-- propose ends the look at a change with the file as it would be, and with what a syntax check of it found. file is
	-- the file the change was made from, when there is one: one that is not like that any more is left alone. a
	-- conversation that wrote the whole file, or knows how it stood, has it in front of it afterwards as well.
	local function propose(ctx, path, row, content, state, file)
		local lost = file and unfilled(content, file)
		if lost then
			return refused(
				ctx,
				state.row .. " · private value",
				(row == "write" and "nothing was written: " or "nothing was changed: ")
					.. lost
					.. " stands for a private text of the file that cannot be filled in here, so the reference would replace it. change the parts around it with edit, and leave it out of new_string."
			)
		end
		local had, spans
		if file then
			had, spans = known(ctx.data.session, path, file.text)
		end
		if row == "write" or had then
			state.path, state.whole, state.made = path, file and wraith.text.hash(file.text), wraith.text.hash(content)
			state.spans = had and spans or nil
		end
		if row == "edit" and state.spans then
			state.left = {}
			for _, span in ipairs(spans) do
				if span[1] < state.line then
					state.left[#state.left + 1] = { span[1], math.min(span[2], state.line - 1) }
				end
			end
		end
		if #content + #(state.excerpt or "") > largest - spare then
			state.excerpt = nil
		end
		local function hand(problem)
			state.problem = problem
			wraith.invocation.finish(ctx.invocation.id, {
				change = { path = path, content = content, expect = file and file.token or "missing" },
				state = state,
			})
		end
		if checks then
			check.run(path, content, file and file.text, ctx.invocation.id, hand)
		else
			hand(nil)
		end
	end

	-- answer tells the assistant what was found before the call was allowed. the lines around a change give way to what
	-- the syntax check says when there is no room for both, and both to the user's own text.
	local function answer(ctx)
		local state, change = ctx.data.state, ctx.data.change
		if state.whole or state.made then
			remember(ctx.data.session, state.path, state)
		end
		local text, row = state.text, state.row
		if change then
			row = row .. " · +" .. change.added .. " −" .. change.removed
		end
		if change and change.edited then
			text = text .. " it does not hold exactly what you wrote: read it before you change it again."
			state.excerpt, state.problem = nil, nil
		end
		local problem = state.problem
				and "\nthe file does not parse as it would now stand; fix it with another change:\n" .. state.problem
			or ""
		if state.excerpt and #text + #state.excerpt + #problem <= ctx.data.budget then
			text = text .. state.excerpt
		end
		wraith.invocation.finish(ctx.invocation.id, { text = text .. problem, summary = row })
	end

	-- undone says what became of the files. the assistant is told by wraith, which put them back.
	local function undone(ctx)
		if not ctx.data.ok then
			return wraith.notify(ctx.data.error.message)
		end
		local back, left = ctx.data.result.back, ctx.data.result.left
		if #back == 0 and #left == 0 then
			return wraith.notify("nothing is left to undo in the last turn that changed files")
		end
		if #back == 0 then
			return wraith.notify(
				"nothing undone · changed since the assistant wrote them: " .. table.concat(left, ", ")
			)
		end
		local text = (#back == 1 and back[1] .. " is as it was" or #back .. " files are as they were")
			.. " before the last turn"
		if #left > 0 then
			text = text .. " · left alone, changed since: " .. table.concat(left, ", ")
		end
		wraith.notify(text)
	end
	wraith.commands.create("undo", function()
		wraith.files.restore({}, undone)
	end, "put the files the assistant changed in its last turn back as they were", { scope = "shown" })

	wraith.tools.register("read", {
		description = "Read a file, or list a directory, in place of cat, head, tail or sed -n. Each line comes after "
			.. "its number and a tab, which are not part of the file. The reply to a long file says which offset to "
			.. "ask for next.",
		preview = { subject = "/path" },
		inline = true,
		free_text = true,
		approval = "none",
		run = answer,
		parameters = {
			type = "object",
			properties = {
				path = { type = "string", minLength = 1 },
				offset = { type = "integer", description = "line to start at; negative counts back from the last" },
				limit = { type = "integer", minimum = 1, description = "lines to return" },
			},
			required = { "path" },
			additionalProperties = false,
		},
		prepare = function(ctx)
			local args, directory = ctx.data.arguments, ctx.data.directory
			local path = absolute(args.path, directory)
			local name = shown(path, directory)
			if private(path) then
				return refused(ctx, "read " .. name .. " · refused", "not read: " .. secret)
			end
			-- tell ends the look with what it found of the file, which is what the assistant is given. whole is the
			-- hash of the file when that is a reading of it, and spans which of its lines when it is not all of them.
			local function tell(row, text, whole, spans)
				wraith.invocation.finish(ctx.invocation.id, {
					details = { kind = "read", path = path, text = text },
					state = { row = row, text = text, path = path, whole = whole, spans = spans },
				})
			end
			local info, problem = stat(path)
			if not info then
				return tell("read " .. name .. " · failed", "not read: " .. problem)
			end
			if not info.exists then
				return tell("read " .. name .. " · no such file", "there is no " .. name .. ".")
			end
			if info.type == "directory" then
				local listed, result = pcall(wraith.fs.list, path, { limit = 400 })
				if not listed then
					return tell("read " .. name .. " · failed", "not listed: " .. tostring(result))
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
				return tell("listed " .. name .. " · " .. #names, head .. ":\n" .. table.concat(names, "\n"))
			end
			if info.type ~= "file" then
				return tell("read " .. name .. " · not a file", name .. " is not a file.")
			end
			if info.size > 4 * largest then
				return tell(
					"read " .. name .. " · too large",
					name
						.. " holds "
						.. info.size
						.. " bytes, more than is read at once: read part of it with a command such as sed -n."
				)
			end
			local read, result = pcall(wraith.fs.read, path, { max_bytes = 4 * largest })
			if not read then
				return tell("read " .. name .. " · failed", "not read: " .. tostring(result))
			end
			if result.data:find("\0", 1, true) then
				return tell("read " .. name .. " · not text", name .. " is not text: " .. info.size .. " bytes.")
			end
			local lines = match.split(wraith.standins.redact(result.data))
			if #lines == 0 then
				return tell("read " .. name .. " · empty", name .. " is empty.", wraith.text.hash(result.data))
			end
			local from = args.offset or 1
			if from < 0 then
				from = math.max(1, #lines + from + 1)
			end
			from = math.max(1, from)
			if from > #lines then
				return tell(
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
			local all = from == 1 and last == #lines
			local whole = wraith.text.hash(result.data)
			tell(
				"read " .. name .. (all and "" or " · " .. span),
				head .. ":\n" .. text,
				whole,
				not all and { { from, last } } or nil
			)
		end,
	})

	search.setup({ absolute = absolute, shown = shown, stat = stat, private = private, secret = secret, run = answer })

	wraith.tools.register("edit", {
		description = "Change parts of a file that exists, in place of write, sed or a heredoc; it need not be read "
			.. "first. edits are applied in order, each to what the one before left, and all or none. old_string is "
			.. "the exact text of the file without line numbers, with enough around it to match one place; "
			.. "replace_all changes every place.",
		preview = { subject = "/path", text = "/edits/0/new_string", before = "/edits/0/old_string" },
		inline = true,
		free_text = true,
		approval = "none",
		run = answer,
		parameters = {
			type = "object",
			properties = {
				path = { type = "string", minLength = 1 },
				edits = {
					type = "array",
					minItems = 1,
					maxItems = 50,
					items = {
						type = "object",
						properties = {
							old_string = { type = "string", minLength = 1 },
							new_string = { type = "string" },
							replace_all = { type = "boolean" },
						},
						required = { "old_string", "new_string" },
						additionalProperties = false,
					},
				},
			},
			required = { "path", "edits" },
			additionalProperties = false,
		},
		prepare = function(ctx)
			local args, directory = ctx.data.arguments, ctx.data.directory
			local path = absolute(args.path, directory)
			local name = shown(path, directory)
			local function refuse(why, text)
				refused(ctx, "edit " .. name .. " · " .. why, "nothing was changed: " .. text)
			end
			if private(path) then
				return refuse("refused", secret)
			end
			local file, problem, exists = load(path, name)
			if not file then
				if exists == false then
					return refuse("no such file", "there is no " .. name .. ". to create it, use write.")
				end
				return refuse("failed", problem)
			end
			replaced(ctx, path, name, file, args.edits, function(content, done, told)
				if not content then
					return refuse(done, told)
				end
				local text = "replaced " .. count(done.count, "place") .. " in " .. name
				text = text .. (#args.edits > 1 and " with " .. #args.edits .. " edits." or ".") .. done.how
				local excerpt
				local lines, starts = match.split(done.shown)
				local line = match.line(starts, done.at)
				if done.count == 1 and #lines > 0 then
					local added = #match.split(done.new)
					local from, to = math.max(1, line - 2), math.min(#lines, line + added + 1)
					to = math.min(to, from + 39)
					excerpt = " the file now reads, at lines " .. from .. "-" .. to .. ":\n"
					excerpt = excerpt .. numbered(lines, from, to, math.max(256, ctx.data.budget - 400))
				end
				local state = { row = "edit " .. name, text = text, excerpt = excerpt, line = line }
				propose(ctx, path, "edit", content, state, file)
			end)
		end,
	})

	wraith.tools.register("write", {
		description = "Create a file and the directories it needs, or replace one whole that you have read in this "
			.. "conversation; to change part of one, use edit. content is the complete file, never a part with a note "
			.. "that the rest stays.",
		preview = { subject = "/path", text = "/content" },
		inline = true,
		free_text = true,
		approval = "none",
		run = answer,
		parameters = {
			type = "object",
			properties = {
				path = { type = "string", minLength = 1 },
				content = { type = "string" },
			},
			required = { "path", "content" },
			additionalProperties = false,
		},
		prepare = function(ctx)
			local args, directory = ctx.data.arguments, ctx.data.directory
			local path = absolute(args.path, directory)
			local name = shown(path, directory)
			local function refuse(why, text)
				refused(ctx, "write " .. name .. " · " .. why, "nothing was written: " .. text)
			end
			if private(path) then
				return refuse("refused", secret)
			end
			if #args.content > largest then
				return refuse("too large", "the content is larger than 1 mib.")
			end
			local file, problem, exists = load(path, name)
			if not file and exists ~= false then
				return refuse("failed", problem)
			end
			if file then
				local same, why = known(ctx.data.session, path, file.text)
				if why == "unread" then
					return refuse(
						"not read yet",
						name
							.. " exists and you have not read it in this conversation. read it first, or change part of it with edit."
					)
				end
				if not same then
					return refuse(
						"changed since read",
						name .. " is not as you last had it. read it again before you replace it."
					)
				end
			end
			local at, line =
				placeholder(wraith.standins.redact(args.content), file and wraith.standins.redact(file.text))
			if at then
				return refuse(
					"left text out",
					"line "
						.. at
						.. " of the content stands for text you left out ("
						.. line
						.. "). write the whole file, or change part of it with edit. if that line belongs in the file as it is, write the file without it and add the line with edit."
				)
			end
			local lines = #match.split(args.content)
			local text = (file and "replaced " or "created ") .. name .. " with " .. count(lines, "line") .. "."
			propose(ctx, path, "write", args.content, { row = "write " .. name, text = text }, file)
		end,
	})
end

return M
