-- lib.session-review: moving through a checked-out stack, viewed marks,
-- comments to the session, and picking up new versions. agentcloudctl is faked:
-- it records its arguments and the message, and fails when told to.
local H = dofile(os.getenv("NVIM_META_HG_LIB"))

H.run(function()
	local review = require("lib.session-review")
	local diff_session = require("lib.diff-session")
	local SESSION = "11111111-2222-3333-4444-555555555555"

	local bin, sent = H.tmp .. "/bin", H.tmp .. "/sent"
	vim.fn.mkdir(bin, "p")
	H.write(bin .. "/agentcloudctl", table.concat({
		"#!/bin/sh",
		'if [ -f "' .. sent .. '.fail" ]; then echo "no such session" >&2; exit 1; fi',
		'echo "$*" > "' .. sent .. '.args"',
		'cp "$5" "' .. sent .. '"',
		"",
	}, "\n"))
	vim.uv.fs_chmod(bin .. "/agentcloudctl", 493)
	vim.env.PATH = bin .. ":" .. vim.env.PATH

	-- base <- D1 (someone else's) <- D2 (two files) <- D3 (changes one again, adds one)
	local root = H.tmp .. "/stack"
	vim.fn.mkdir(root, "p")
	root = vim.uv.fs_realpath(root)
	H.sh({ "sl", "init", "--config", "init.prefer-git=false", "." }, root)
	local function commit(message, files)
		for name, text in pairs(files) do
			H.write(root .. "/" .. name, text)
		end
		H.sh({ "sl", "commit", "-A", "-m", message }, root)
		return vim.trim(H.sh({ "sl", "log", "-r", ".", "-T", "{node|short}" }, root))
	end
	local base = commit("base", { ["a.txt"] = "1\n2\n3\n", ["b.txt"] = "b\n" })
	local c1 = commit("one", { ["other.txt"] = "x\n" })
	local c2 = commit("two", { ["a.txt"] = "1\nTWO\n3\n", ["b.txt"] = "b\nb2\n" })
	local c3 = commit("three", { ["a.txt"] = "1\nTWO\n3\n4\n", ["new.txt"] = "n\n" })

	local function file(name, key)
		return { file = name, added = 1, removed = 0, key = key }
	end
	local function data()
		return {
			session = SESSION,
			title = "Fix it",
			root = H.tmp,
			repo_root = root,
			diffs = {
				{ id = "D1", diff = "D1", hash = c1, parent = base, title = "[x] feat(y): Someone's", submitted = false, mine = false, outdated = false, files = { file("other.txt", "o1") } },
				{ id = "D2", diff = "D2", hash = c2, parent = c1, title = "[x][y] Two", submitted = true, mine = true, outdated = false, files = { file("a.txt", "a2"), file("b.txt", "b2") } },
				{ id = "D3", diff = "D3", hash = c3, parent = c2, title = "Three", submitted = true, mine = true, outdated = false, files = { file("a.txt", "a3"), file("new.txt", "n3") } },
			},
			others = { { diff = "D9", title = "[z] Elsewhere", count = 2, repo = "configerator", newer = true } },
			skipped = {},
		}
	end
	local function at()
		return vim.trim(H.sh({ "sl", "log", "-r", ".", "-T", "{node|short}" }, root))
	end
	local function press(key)
		local map = vim.fn.maparg(key, "n", false, true)
		assert(map.callback, key .. " is not mapped here")
		map.callback()
	end
	local function shown()
		local s = H.session()
		return s.pairs[s.index].file
	end
	local function panel()
		return H.lines(review.reviews[SESSION].panel_buf)
	end
	local function said(text)
		return vim.iter(H.notifications):any(function(n)
			return n.msg:find(text, 1, true) ~= nil
		end)
	end

	-- Opens on the first diff the session submitted, checked out.
	review.show(data())
	local r = review.reviews[SESSION]
	H.eq(at(), c2, "opens with the session's first diff checked out")
	H.eq(#H.wins(), 3, "a panel and two panes")
	local s = H.session()
	H.check(s.pairs[1].is_live, "the new side is the file on disk")
	H.eq(H.lines(s.pairs[1].old_buf), "1\n2\n3", "against the commit under it")
	H.eq(vim.fn.line("."), 2, "opens a file at its first change")
	H.eq(vim.api.nvim_win_get_width(r.panel_win), 48, "panel width")
	H.check(vim.wo[s.left_win].number and not vim.wo[r.panel_win].number, "the panel's options stay in the panel")
	H.check(panel():find("  D1 0/1 Someone's", 1, true), "lists what the stack sits on, titles without their tags")
	H.check(panel():find("▸  D2 0/2 Two", 1, true), "marks the diff checked out")
	H.check(panel():find("D9 (2) newer Elsewhere", 1, true), "lists the session's other stacks")

	-- ]d checks out the next diff; files both change are reloaded.
	press("]d")
	H.eq(at(), c3, "]d checks out the next diff")
	s = H.session()
	H.eq(H.lines(s.pairs[1].new_buf), "1\nTWO\n3\n4", "its version of a file the last diff also changed")
	press("]f")
	H.eq(shown(), "new.txt", "]f shows a file only this diff has")
	press("]d")
	H.eq(at(), c3, "]d at the end stays")
	H.notifications = {}
	press("[d")
	H.eq(at(), c2, "[d goes back")
	H.eq(H.lines(H.session().pairs[1].new_buf), "1\nTWO\n3", "with that version on disk")
	H.eq(vim.fn.bufnr(root .. "/new.txt"), -1, "the buffer of a file this commit lacks is gone")
	H.eq(#H.notifications, 0, "without complaints")

	-- ]v marks and moves on, through the files and then to the next diff.
	press("]v")
	H.eq(shown(), "b.txt", "]v goes to the next file")
	press("[v")
	press("]v")
	H.eq(at(), c3, "]v on the last file goes to the next diff")
	H.check(panel():find("✓ D2 2/2", 1, true), "whose predecessor is done")
	H.eq(vim.json.decode(H.read(vim.env.XDG_STATE_HOME .. "/session-review/" .. SESSION .. "/state.json")).viewed.D2, { ["a.txt"] = "a2", ["b.txt"] = "b2" }, "marks are saved")

	-- A comment stays here until sent; commenting on the line again edits it.
	local function comment(line, text)
		vim.api.nvim_set_current_win(H.session().left_win)
		vim.cmd(line .. "HgInlineComment")
		local before = H.lines(0)
		vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
		vim.cmd.stopinsert()
		vim.api.nvim_win_close(0, true)
		vim.wait(50)
		return before
	end
	comment(2, "why TWO?")
	H.eq(comment("2,3", "why TWO?\nreally"), "why TWO?", "the comment there opens for editing")
	comment(4, "four")
	H.check(panel():find("2 comments to send", 1, true), "counted in the panel")
	local marks = vim.api.nvim_buf_get_extmarks(H.session().pairs[1].new_buf, vim.api.nvim_create_namespace("session_review_comments"), 0, -1, { details = true })
	H.eq(vim.tbl_map(function(m)
		return { m[2] + 1, m[4].virt_text[1][1] }
	end, marks), { { 2, "▍ why TWO? …" }, { 4, "▍ four" } }, "shown on their lines")
	local row
	for lnum, line in ipairs(vim.api.nvim_buf_get_lines(r.panel_buf, 0, -1, false)) do
		row = line:find("▍4 four", 1, true) and lnum or row
	end
	H.check(row, "listed under their file in the panel")
	press("]f")
	vim.api.nvim_set_current_win(r.panel_win)
	vim.api.nvim_win_set_cursor(0, { row, 0 })
	press("<CR>")
	H.eq({ shown(), vim.fn.line(".") }, { "a.txt", 4 }, "and <CR> there goes to the line")
	comment(4, "")
	H.eq(#r.state.comments, 1, "emptying a comment removes it")

	-- Failing to send keeps it.
	H.write(sent .. ".fail", "")
	vim.cmd("HgPublishDrafts")
	vim.wait(2000, function()
		return not r.busy
	end)
	H.check(#r.state.comments == 1 and said("no such session"), "a failed send keeps the comment and says why")
	os.remove(sent .. ".fail")
	vim.cmd("HgPublishDrafts")
	vim.wait(2000, function()
		return not r.busy
	end)
	H.eq(#r.state.comments, 0, "a send clears it")
	H.eq(H.read(sent), table.concat({
		"Review comment from Neovim:",
		"",
		"1. D3 `a.txt:2` (commit " .. c3 .. ")",
		"```",
		"TWO",
		"```",
		"why TWO?",
		"really",
		"",
	}, "\n"), "the message")
	H.check(H.read(sent .. ".args"):find("^send %-%-session " .. SESSION:gsub("%-", "%%-") .. " "), "to this session")

	-- Someone else's diff takes Phabricator drafts, not comments to the session.
	review.go(r, 1)
	H.eq(at(), c1, "a diff that isn't the session's can be opened too")
	H.eq(H.session().review.comments, nil, "comments there are left to Phabricator")
	H.eq(H.lines(vim.fn.bufnr(root .. "/b.txt")), "b", "a file that isn't on screen is reloaded too")

	-- The session rebases: same changes, new commits.
	review.go(r, 3, 1)
	H.sh({ "sl", "goto", c2 }, root)
	H.sh({ "sl", "commit", "--amend", "--no-rebase", "-m", "two, reworded" }, root)
	local n2 = vim.trim(H.sh({ "sl", "log", "-r", ".", "-T", "{node|short}" }, root))
	H.sh({ "sl", "rebase", "-s", c3, "-d", n2 }, root)
	local n3 = vim.trim(H.sh({ "sl", "log", "-r", "children(" .. n2 .. ")", "-T", "{node|short}" }, root))
	H.sh({ "sl", "goto", c3, "--hidden" }, root)
	c2, c3 = n2, n3
	local newer = data()
	newer.diffs[2].files[2].key = "b2 changed"
	review.show(newer)
	H.eq(at(), n3, "a refresh checks out the new version of the diff being read")
	H.eq(shown(), "a.txt", "on the same file")
	H.check(panel():find("  D2 1/2", 1, true), "only the file whose lines changed is unviewed again")
	H.notifications = {}
	vim.api.nvim_win_set_cursor(H.session().left_win, { 3, 0 })
	review.show(newer)
	H.check(said("No new versions") and vim.api.nvim_win_get_cursor(H.session().left_win)[1] == 3, "nothing moves when nothing is new")

	-- An uncommitted edit the checkout would overwrite stops the move.
	H.write(root .. "/a.txt", "mine\n")
	vim.cmd.checktime()
	H.notifications = {}
	press("[d")
	H.check(at() == n3 and H.read(root .. "/a.txt") == "mine\n", "an edit in the way is kept, and the checkout stays")
	H.check(said("Can't check out D2"), "and it says so")

	-- Closing the tab ends the review; opening it again resumes.
	H.sh({ "sl", "revert", "--all", "--no-backup" }, root)
	vim.cmd.checktime()
	vim.cmd.tabclose()
	vim.wait(100)
	H.eq(review.reviews[SESSION], nil, "closing the tab ends the review")
	review.show(newer)
	H.eq(at(), n3, "it resumes on the diff it was on")
	H.eq(vim.tbl_count(diff_session.sessions), 1, "with one split")
end)
