-- finding the text an edit names in a file. the text is looked for exactly first; when it is not there, a
-- few differences a model makes without meaning them are forgiven, each only when it leaves exactly one place:
-- line numbers copied from a reading, spaces at the end of a line, indentation and curly quotes.
local M = {}

-- found returns where every occurrence of a text starts, none overlapping another. nothing is nowhere.
local function found(text, needle)
	local starts, from = {}, 1
	while needle ~= "" do
		local at = text:find(needle, from, true)
		if not at then
			return starts
		end
		starts[#starts + 1] = at
		from = at + #needle
	end
	return starts
end

-- split cuts a text into its lines, without their ends, and says where each starts and whether the text
-- ends with a line end.
local function split(text)
	local lines, starts, from = {}, {}, 1
	while from <= #text do
		local stop = text:find("\n", from, true)
		local last = (stop or #text + 1) - 1
		lines[#lines + 1] = text:sub(from, text:byte(last) == 13 and last >= from and last - 1 or last)
		starts[#starts + 1] = from
		from = (stop or #text) + 1
	end
	return lines, starts, text:sub(-1) == "\n"
end

-- line is the number of the line a byte of a text is on, where starts says at which byte each one begins.
local function line(starts, at)
	local low, high = 1, #starts
	while low < high do
		local middle = math.ceil((low + high) / 2)
		if starts[middle] <= at then
			low = middle
		else
			high = middle - 1
		end
	end
	return low
end

local blank = { [9] = true, [10] = true, [11] = true, [12] = true, [13] = true, [32] = true }

-- rstrip goes back byte by byte: a pattern would begin anew at every blank of a long row of them.
local function rstrip(text)
	local last = #text
	while blank[text:byte(last)] do
		last = last - 1
	end
	return text:sub(1, last)
end

local function trim(text)
	local from = text:find("%S")
	return from and rstrip(text:sub(from)) or ""
end

-- straight writes curly quotes as the plain ones a keyboard has.
local function straight(text)
	return (text:gsub("\226\128[\152\153]", "'"):gsub("\226\128[\156\157]", '"'))
end

-- numbered strips the line numbers a reading puts before each line: a number and a tab, as read writes them
-- and nothing looser, on every line that says anything. text that is nothing but numbers is left alone.
local function numbered(text)
	local lines, stripped = split(text), {}
	local any = false
	for index, each in ipairs(lines) do
		local rest = each:match("^%s*%d+\t(.*)$")
		if not rest and trim(each) ~= "" then
			return nil
		end
		any = any or (rest ~= nil and trim(rest) ~= "")
		stripped[index] = rest or each
	end
	if not any then
		return nil
	end
	return table.concat(stripped, "\n") .. (text:sub(-1) == "\n" and "\n" or "")
end

-- mark is what to look for in a file before its lines are compared: the longest line of a text and the longest piece of
-- it without a quote, as those may be written in another way.
local function mark(old)
	local at, longest = 1, ""
	for index, each in ipairs(old) do
		for piece in straight(trim(each)):gmatch("[^'\"]+") do
			if #piece > #longest then
				at, longest = index, piece
			end
		end
	end
	return at, longest
end

-- candidates lists the lines of a file a text may start at.
local function candidates(text, starts, old)
	local at, piece = mark(old)
	local lines, last = {}, 0
	if piece == "" then
		for index = 1, #starts do
			lines[index] = index
		end
		return lines
	end
	for _, byte in ipairs(found(text, piece)) do
		local start = line(starts, byte) - at + 1
		if start > last then
			lines[#lines + 1], last = start, start
		end
	end
	return lines
end

-- windows finds where the lines of a text follow each other in a file, comparing each line by a key.
local function windows(file, lines, old, key)
	local places, keys, wanted = {}, {}, {}
	for index, each in ipairs(old) do
		wanted[index] = key(each)
	end
	for _, at in ipairs(lines) do
		local same = at + #old - 1 <= #file
		for offset = 1, same and #old or 0 do
			local index = at + offset - 1
			keys[index] = keys[index] or key(file[index])
			if keys[index] ~= wanted[offset] then
				same = false
				break
			end
		end
		if same then
			places[#places + 1] = at
		end
	end
	return places
end

-- indented gives new lines the indentation the file has where the old lines were found. between tabs and
-- spaces every level is translated, not the first only. text written from the margin for a file that indents
-- with tabs has its own levels: the smallest indent it uses.
local function indented(new, old, file, at)
	local theirs, ours
	for offset, each in ipairs(old) do
		if trim(each) ~= "" then
			theirs, ours = each:match("^%s*"), file[at + offset - 1]:match("^%s*")
			break
		end
	end
	if not theirs or theirs == ours then
		return new
	end
	local tabbed = ours:match("^\t+$") and theirs:match("^ +$") and #theirs % #ours == 0 and #theirs / #ours
	local spaced = ours:match("^ +$") and theirs:match("^\t+$") and #ours % #theirs == 0 and #ours / #theirs
	local lines = split(new)
	if theirs == "" and ours:match("^\t+$") then
		for _, each in ipairs(lines) do
			local lead = #each:match("^ *")
			if lead > 0 and trim(each) ~= "" then
				tabbed = math.min(tabbed or lead, lead)
			end
		end
	end
	local margin = theirs == "" and tabbed and ours or ""
	for index, each in ipairs(lines) do
		if trim(each) ~= "" then
			if tabbed then
				local lead = each:match("^ *")
				local rest = string.rep(" ", #lead % tabbed) .. each:sub(#lead + 1)
				lines[index] = margin .. string.rep("\t", math.floor(#lead / tabbed)) .. rest
			elseif spaced then
				local lead = each:match("^\t*")
				lines[index] = string.rep(" ", #lead * spaced) .. each:sub(#lead + 1)
			elseif theirs == "" then
				lines[index] = ours .. each
			elseif each:sub(1, #theirs) == theirs then
				lines[index] = ours .. each:sub(#theirs + 1)
			end
		end
	end
	return table.concat(lines, "\n") .. (new:sub(-1) == "\n" and "\n" or "")
end

-- standing lists the first lines of a file that hold a text and nothing else. it gives up on one that most lines have
-- somewhere in them.
local function standing(text, file, starts, wanted)
	local lines, from = {}, 1
	for _ = 1, wanted ~= "" and 512 or 0 do
		local at = text:find(wanted, from, true)
		if not at or #lines == 64 then
			break
		end
		local number = line(starts, at)
		if trim(file[number]) == wanted then
			lines[#lines + 1] = number
		end
		from = starts[number + 1] or #text + 1
	end
	return lines
end

-- closest finds the lines of a file most like a text that is not in it: the place where most of the text's
-- lines stand where they would, whatever their indentation.
local function closest(text, file, starts, old)
	local votes, best, most = {}, nil, 0
	for offset = 1, math.min(#old, 40) do
		for _, at in ipairs(standing(text, file, starts, trim(old[offset]))) do
			local start = at - offset + 1
			votes[start] = (votes[start] or 0) + 1
			if votes[start] > most or votes[start] == most and start < best then
				best, most = start, votes[start]
			end
		end
	end
	if not best then
		return nil
	end
	return math.max(1, best), math.min(#file, best + #old - 1)
end

local rungs = {
	{ key = rstrip, how = "spaces at the end of a line were ignored" },
	{ key = trim, how = "the indentation was taken from the file", indent = true },
	{
		key = function(text)
			return straight(trim(text))
		end,
		how = "curly quotes and indentation were ignored",
		indent = true,
	},
}

-- replace puts new in place of old in a text. it returns the new text and what was done: how many places, the
-- line the first one starts on, and how the text was found when not exactly. when it cannot, it returns nothing
-- and why: `many` with the lines of every place, or `none` with the lines that come closest.
-- a file with windows line ends keeps them: a reading shows none, so the assistant writes none. places found
-- by a forgiven difference are replaced from the last to the first, and one that runs into the next is left.
function M.replace(text, old, new, all)
	local crlf = text:find("\r\n", 1, true) ~= nil
	local function ends(piece)
		return crlf and (piece:gsub("\r?\n", "\r\n")) or piece
	end
	local attempts = { { ends(old), ends(new) } }
	local bare = numbered(old)
	if bare then
		old, new = bare, numbered(new) or new
		attempts[#attempts + 1] = { ends(old), ends(new), "the line numbers copied into old_string were dropped" }
	end
	local file, begins = split(text)
	for _, attempt in ipairs(attempts) do
		local starts = found(text, attempt[1])
		if #starts > 1 and not all then
			local lines = {}
			for index, at in ipairs(starts) do
				lines[index] = line(begins, at)
			end
			return nil, { kind = "many", lines = lines }
		end
		if #starts > 0 then
			local parts, from = {}, 1
			for _, at in ipairs(starts) do
				parts[#parts + 1] = text:sub(from, at - 1)
				parts[#parts + 1] = attempt[2]
				from = at + #attempt[1]
			end
			parts[#parts + 1] = text:sub(from)
			return table.concat(parts),
				{ count = #starts, line = line(begins, starts[1]), how = attempt[3], new = attempt[2] }
		end
	end

	local wanted, _, whole = split(old)
	if #wanted == 0 then
		return nil, { kind = "none" }
	end
	local lines = candidates(text, begins, wanted)
	if #lines > 10000 then
		return nil, { kind = "common" }
	end
	for _, rung in ipairs(rungs) do
		local places = windows(file, lines, wanted, rung.key)
		if #places > 1 and not all then
			return nil, { kind = "many", lines = places }
		end
		if #places > 0 then
			local pieces, rest, count, first, limit = {}, #text, 0, nil, #file + 1
			for index = #places, 1, -1 do
				local at, last = places[index], places[index] + #wanted - 1
				if last < limit then
					local stop = (begins[last + 1] or #text + 1) - 1
					if not whole and text:sub(stop, stop) == "\n" then
						stop = stop - (text:sub(stop - 1, stop - 1) == "\r" and 2 or 1)
					end
					first = ends(rung.indent and indented(new, wanted, file, at) or new)
					table.insert(pieces, text:sub(stop + 1, rest))
					table.insert(pieces, first)
					rest, count, limit = begins[at] - 1, count + 1, at
				end
			end
			local changed = { text:sub(1, rest) }
			for index = #pieces, 1, -1 do
				changed[#changed + 1] = pieces[index]
			end
			return table.concat(changed), { count = count, line = limit, how = rung.how, new = first }
		end
	end
	local from, to = closest(text, file, begins, wanted)
	return nil, { kind = "none", from = from, to = to }
end

M.split, M.found, M.line = split, found, line

return M
