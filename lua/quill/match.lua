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

-- line is the number of the line a byte of a text is on.
local function line(text, at)
	local _, breaks = text:sub(1, at - 1):gsub("\n", "")
	return breaks + 1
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

local function rstrip(text)
	return (text:gsub("%s+$", ""))
end

local function trim(text)
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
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

-- windows finds where the lines of a text follow each other in a file, comparing each line by a key.
local function windows(file, old, key)
	local first, places = key(old[1]), {}
	for at = 1, #file - #old + 1 do
		if key(file[at]) == first then
			local same = true
			for offset = 2, #old do
				if key(file[at + offset - 1]) ~= key(old[offset]) then
					same = false
					break
				end
			end
			if same then
				places[#places + 1] = at
			end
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

-- closest finds the lines of a file most like a text that is not in it: the place where most of the text's
-- lines stand where they would, whatever their indentation.
local function closest(file, old)
	local where = {}
	for at, each in ipairs(file) do
		local key = trim(each)
		if key ~= "" then
			where[key] = where[key] or {}
			if #where[key] < 64 then
				table.insert(where[key], at)
			end
		end
	end
	local votes, best, most = {}, nil, 0
	for offset = 1, math.min(#old, 40) do
		for _, at in ipairs(where[trim(old[offset])] or {}) do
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
	for _, attempt in ipairs(attempts) do
		local starts = found(text, attempt[1])
		if #starts > 1 and not all then
			local lines = {}
			for index, at in ipairs(starts) do
				lines[index] = line(text, at)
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
				{ count = #starts, line = line(text, starts[1]), how = attempt[3], new = attempt[2] }
		end
	end

	local file, starts = split(text)
	local wanted, _, whole = split(old)
	if #wanted == 0 then
		return nil, { kind = "none" }
	end
	for _, rung in ipairs(rungs) do
		local places = windows(file, wanted, rung.key)
		if #places > 1 and not all then
			return nil, { kind = "many", lines = places }
		end
		if #places > 0 then
			local changed, count, first, limit = text, 0, nil, #file + 1
			for index = #places, 1, -1 do
				local at, last = places[index], places[index] + #wanted - 1
				if last < limit then
					local stop = (starts[last + 1] or #text + 1) - 1
					if not whole and text:sub(stop, stop) == "\n" then
						stop = stop - (text:sub(stop - 1, stop - 1) == "\r" and 2 or 1)
					end
					first = ends(rung.indent and indented(new, wanted, file, at) or new)
					changed = changed:sub(1, starts[at] - 1) .. first .. changed:sub(stop + 1)
					count, limit = count + 1, at
				end
			end
			return changed, { count = count, line = limit, how = rung.how, new = first }
		end
	end
	local from, to = closest(file, wanted)
	return nil, { kind = "none", from = from, to = to }
end

M.split = split

return M
