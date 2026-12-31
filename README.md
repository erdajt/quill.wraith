# quill

the assistant's hands on your files: `read`, `grep`, `glob`, `edit` and `write`. quill looks at the files before anybody is asked, so a question shows the text the assistant would get, or the diff of the change. it asks nothing itself: that is what [approval.wraith](https://github.com/erdajt/approval.wraith) does, by your mode. a change is never written by quill: it works out the file as it would be, and wraith writes exactly that once it is allowed and can undo it.

quill ships with wraith and loads through Shroud. without it the assistant searches and changes files with `sed`, heredocs and redirects in commands, and there is no `/undo`.

## the tools

| tool | what it does |
| --- | --- |
| `read` | returns the lines of a file, each with its number, or the names in a directory. `offset` is the line to start at, and a negative one counts back from the last line. `limit` is how many lines; without one the reply takes as many as the conversation has room for and says which offset to ask for next |
| `grep` | finds the lines a `pattern` fits, an [RE2 expression](https://github.com/google/re2/wiki/Syntax), in a file or below a directory. `glob` narrows the files, `ignore_case` and `context` do what they say, and `offset` passes over matches already seen |
| `glob` | finds files by name, such as `**/*.go`, the ones changed last first |
| `edit` | makes one or more `edits` in a file, each of which replaces `old_string` with `new_string`. the text must stand in one place, unless `replace_all` is set |
| `write` | creates a file, or replaces one whole, with `content` |

all are answered in place: no job, one row in the transcript, such as `read scan.go · lines 1-80 of 412`, `grep "func Key" in src · 12 matches in 4 files` or `edit scan.go · +3 −1`. each call counts toward `execution.tool_calls` for the turn. `za` on the row of a change opens its diff. `enter` on a completed change opens the file’s current text in your configured editor; on a change waiting in blocks mode it opens the proposed text.

what happens to a change is for the approval package to decide, by your mode: in `manual` you see the diff and apply it, open it in your editor to change it yourself, or reject it; in `auto` a change inside the working directory is made without a question, and one outside it, under `.git` or to wraith's configuration asks; `dangerous` asks for none. without an approval package every reading and every change goes ahead. a search is a reading: `manual` shows how much was found before the assistant is given it.

## searching

wraith goes through the folders itself, so nothing has to be installed and nothing runs in a shell. what git ignores is left out, by the same files git reads, also where there is no repository; name an ignored folder as `path` to look into it. a `.git` directory, links and files that are not text are left out too, and files over 4 mib, which the reply counts.

```
"func Key" in src · matches 1-200 in 31 files; more follow: repeat the call with offset 200:
src/app.go:12: func Key(name string) string {
```

a glob is read from the searched directory. one that begins with the whole path of it is taken too, and one that leads anywhere else is refused with the reason. an expression is compared with one line at a time.

up to 200 matches or files are told at once, and at most 32 kib of them. `offset` goes up to 10,000; past that the reply says to narrow the pattern. a line longer than 512 bytes is cut around its match. `glob` has no next page: the reply says to narrow the pattern. after 20 seconds or 100,000 files a search ends and says so.

## undo

`/undo` puts the files of the assistant's last turn back as they were, also those a command named as places it writes to, and says which:

```
scan.go is as it was before the last turn · left alone, changed since: notes.txt
```

a file that changed again since is left alone. while a reply is written it waits for the reply; while a command runs or a call waits it says so and does nothing. a second `/undo` does not go back another turn. wraith keeps the files, puts them back and tells the assistant; quill asks for it and words the outcome, over `wraith.files.restore`.

## while the assistant writes

each generating request names its path as it arrives. `write` shows the received content, and `edit` shows the old and new fragments of its first edit side by side in fullscreen; the question afterwards shows them all. those fragments are what the assistant has supplied, not a computed diff of the whole file. previewing never reads the named path or runs the tool.

`enter` or a click on a generating row opens the internal fullscreen preview. vim motions, search, visual selection and yank work there; `:q` returns to the conversation. `alt+x` rejects the unfinished response, and `alt+r` stops it and focuses your draft so you can send revised instructions. these keys are configurable in wraith as `keys.preview_reject` and `keys.preview_revise`; `appearance.preview_lines` sets the inline tail height, with zero hiding it. a generating request is never opened in the external editor.

## finding the text of an edit

one call may hold up to 50 edits of a file. they are made in order, each in what the one before left, and are one change: one diff, one question, one `/undo`, one check of the syntax. when one cannot be made none is, and the reply says which and why.

an edit names the text it replaces. quill looks for it exactly as written. when it is not there, a few differences a model makes without meaning them are forgiven, each only when it leaves exactly one place:

1. line numbers: the text was copied from a reading with its numbers, a number and a tab before every line.
2. spaces at the end of a line.
3. indentation: the text is indented differently from the file. the new text is given the file's indentation, level by level between tabs and spaces.
4. curly quotes where the file has straight ones, or the other way round.

the reply says when one of these was needed, so the assistant copies more carefully the next time. with `replace_all` every such place is changed. a file with windows line ends keeps them, whatever the assistant wrote. nothing is guessed: text that stands in two places changes nothing and the reply names the lines of each, and text that is nowhere changes nothing and the reply says at which lines the closest text is.

```
nothing was changed: old_string matches 2 places in scan.go, at lines 12, 48. add the lines around the one you mean until it matches one place, or set replace_all to change them all.
```

## what write refuses

- a file that exists and that the assistant has not read in this conversation, or that is no longer as it last had it: as it was read, or as its own last change left it. it is told to read it first, or to use `edit`. after you changed its text in the editor before applying it, it reads the file again; an `edit` of a part does not count as reading the rest.
- content in which a line stands for text that was left out, such as `// ... rest of the file ...`: a line of words that opens with an ellipsis, or a comment that opens with such words and ends with one. a spread, a variadic or a message that trails off is code and is written.

`edit` needs no reading first: the text it names either stands in the file or it does not. when it does not, the assistant is told at which lines the closest text is, and is shown them only where a reading gave it those lines. an edit of a file the assistant never read does not count as having read it.

both leave a file alone that was saved, replaced or removed while they worked, for example during the syntax check, and tell the assistant to read it again.

## what the assistant is shown

a reading and the reply to a change go through wraith like any tool's reply, so a private value of yours in a file is shown to the assistant as its reference, `wraith::NAME`, and an edit that names the reference finds the value. a search sees the references only: no pattern finds a value or tells that it is there, and `wraith::NAME` finds its places. in the `path` of a search it is filled in, so a file with a value in its name can be searched. a value of several lines counts as one line in every reply. a long line has its references before it is cut, so no half of a value is left over.

an edit is made in the text as the assistant sees it first: one that names part of a value finds nothing, whether the guess is right or not. some references stand for a text no conversation can fill in, such as one a package hides. a change that would write such a reference where the text stands is refused, and so is one that names it in `old_string`; what is around it can be edited.

three places of wraith's own are neither read, searched nor changed, by their path or through a link to it: the directory of your private values, `config.yaml` with its earlier copies, which may hold a provider's key, and the directory of a chatgpt sign-in. other files are read locally before you are asked whether the assistant gets them, outside the working directory too. the question shows what it would get, and that is what it gets, also when the file changes while the question waits. when to ask is a setting of the approval package, `packages.approval.share`.

after a change, when the language's own checker is installed, quill runs it on the file as it would stand and tells the assistant what it found, so a missing bracket is fixed in the next step and not three steps later. the change is still made: a file is often broken halfway through a larger change. a file that did not parse before the change either is not reported: it is written in a dialect the checker does not read, such as jsx in a `.js` file or comments in json, or was broken already.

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

- a file of a little under 1 mib is changed; a larger one is left to a command. up to 4 mib is read, in parts.
- a line longer than 2,000 bytes is cut in a reading, and the reading says so.
- a file that holds a nul byte is not text and is neither read nor changed. neither is anything that is not a file: a pipe, a device.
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

an unknown option stops the package from loading, with a message that names it. requires wraith host api 2 with `wraith.capabilities.tool_change_counts`, `files_restore`, `files_search`, `standins_redact`, `text_hash` and `filesystem`; the checkers also need `process`.

## development

format lua with [stylua](https://github.com/JohnnyMorganz/StyLua) 2.6.0 using the repository's [configuration](stylua.toml):

```sh
stylua --check --verify lua
```

wraith's integration tests drive the pinned commit of this package through the host: readings whole and in parts, searches in pages and past what git ignores, several edits in one call, edits that match exactly, by a forgiven difference, twice and not at all, windows line ends, the refusals of `write`, wraith's private places, `/undo` with each of its outcomes, a private value kept as its reference, and the syntax check. set `WRAITH_QUILL_SOURCE` to a checkout and run `go test ./internal/ui` in wraith's repository to test that instead of the pinned commit.

licensed under [gnu gpl v3](LICENSE).
