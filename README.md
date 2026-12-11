# quill

the assistant's hands on your files: `read`, `edit` and `write`. reading is answered at once. a change is never written by quill: it works out the file as it would be and hands it to wraith, which shows you the diff, asks you when your mode says so, writes it and can undo it.

quill ships with wraith and loads through Shroud. without it the assistant changes files the way it did before, with `sed`, heredocs and redirects in commands.

## the tools

| tool | what it does |
| --- | --- |
| `read` | returns the lines of a file, each with its number, or the names in a directory. `offset` is the line to start at, and a negative one counts back from the last line. `limit` is how many lines; without one the reply takes as many as the conversation has room for and says which offset to ask for next |
| `edit` | replaces `old_string` with `new_string` in a file. the text must stand in one place, unless `replace_all` is set |
| `write` | creates a file, or replaces one whole, with `content` |

all three are answered in place: no job, one row in the transcript, such as `read scan.go · lines 1-80 of 412` or `edit scan.go · +3 −1`. each call counts toward `execution.max_reads` for the turn. `za` on the row of a change opens its diff.

what happens to a change is wraith's to decide, by your mode: in `manual` you see the diff and apply it, open it in your editor to change it yourself, or reject it; in `auto` a change inside the working directory is made without a question, and one outside it, under `.git` or to wraith's configuration asks; `dangerous` asks for none. `/undo` gives the files of the assistant's last turn back what they held. wraith's [execution guide](https://github.com/erdajt/wraith/blob/main/docs/execution.md#changes-to-files) has the whole of it.

## finding the text of an edit

an edit names the text it replaces. quill looks for it exactly as written. when it is not there, a few differences a model makes without meaning them are forgiven, each only when it leaves exactly one place:

1. line ends: the file has windows line ends and the text does not.
2. line numbers: the text was copied from a reading with its numbers.
3. spaces at the end of a line.
4. indentation: the text is indented differently from the file. the new text is given the file's indentation, level by level between tabs and spaces.
5. curly quotes where the file has straight ones, or the other way round.

the reply says when one of these was needed, so the assistant copies more carefully the next time. nothing is guessed: text that stands in two places changes nothing and the reply names the lines of each, and text that is nowhere changes nothing and the reply shows the lines of the file that come closest.

```
nothing was changed: old_string matches 2 places in scan.go, at lines 12, 48. add the lines around the one you mean until it matches one place, or set replace_all to change them all.
```

## what write refuses

- a file that exists and that the assistant has not read in this conversation, or that changed after it read it. it is told to read it first, or to use `edit`.
- content in which a line stands for text that was left out, such as `// ... rest of the file ...`.

`edit` needs no reading first: the text it names either stands in the file or it does not.

## what the assistant is shown

a reading and the reply to a change go through wraith like any tool's reply, so a private value of yours in a file is shown to the assistant as its reference, `wraith::NAME`, and an edit that names the reference finds the value. quill does not read the directory in which wraith keeps those values.

after a change, when the language's own checker is installed, quill runs it on the file as it would stand and tells the assistant what it found, so a missing bracket is fixed in the next step and not three steps later. the change is still made: a file is often broken halfway through a larger change.

| files | checker |
| --- | --- |
| `.json` | wraith's own parser |
| `.go` | `gofmt -e` |
| `.py` | `python3`, parsing only |
| `.sh`, `.bash`, `.zsh` | `bash -n`, `zsh -n` |
| `.js`, `.mjs`, `.cjs` | `node --check` |
| `.rb` | `ruby -c` |
| `.lua` | `luac -p` |

a check that takes more than two seconds is dropped.

## limits

- a file of up to 1 mib is changed; a larger one is left to a command. up to 4 mib is read, in parts.
- a line longer than 2,000 bytes is cut in a reading, and the reading says so.
- a file that holds a nul byte is not text and is neither read nor changed.
- the arguments of one call are limited by wraith to 256 kib, so that is the most `write` takes at once.

## configuration

```lua
require("shroud").setup({
	{
		"erdajt/quill.wraith",
		opts = {
			check = true, -- run the language's checker on a changed file; false for none
		},
	},
})
```

to leave the package out:

```lua
require("shroud").setup({
	{ "erdajt/quill.wraith", enabled = false },
})
```

an unknown option stops the package from loading, with a message that names it. requires wraith host api 2 with `wraith.capabilities.tool_inline`, `tool_changes` and `filesystem`; the checkers also need `process`.

## development

format lua with [stylua](https://github.com/JohnnyMorganz/StyLua) 2.6.0 using the repository's [configuration](stylua.toml):

```sh
stylua --check --verify lua
```

wraith's integration tests drive the pinned commit of this package through the host: readings whole and in parts, edits that match exactly, by a forgiven difference, twice and not at all, the refusals of `write`, a private value kept as its reference, and the syntax check.

licensed under [gnu gpl v3](LICENSE).
