-- Review the diffs a Metamate session submitted, one checked-out commit at a time.
--
-- bin/session-review finds the session's stack, makes its worktree and calls
-- open_file() here over RPC; alt-e on the Mac (bin-macos/nvs-open) is what runs
-- it. The review is a tab: a panel listing the stack's diffs on the left, and
-- meta-hg's side-by-side split of the current diff beside it.
--
-- Moving to a diff runs `sl goto`, so the split's new side is always the file on
-- disk and language servers, builds and edits all see the commit being read.
--
-- Comments (:HgInlineComment) on your own diffs collect here and go to the
-- session as one message; on anyone else's they are Phabricator drafts as
-- usual. Files marked viewed stay so until their changed lines change. Both are
-- kept in ~/.local/state/session-review/<session>/state.json.

local M = {}

---@class Review.File
---@field file string
---@field old_file string?
---@field added integer
---@field removed integer
---@field key string Hash of the changed lines.

---@class Review.Diff
---@field id string The diff, or the commit when it was never submitted.
---@field diff string?
---@field hash string
---@field parent string
---@field title string
---@field submitted boolean By this session.
---@field mine boolean
---@field on string? What it sits on, when that isn't the diff listed before it.
---@field outdated boolean It sits on an older version of `on`.
---@field files Review.File[]

---@class Review.Data What `session-review load` prints.
---@field session string
---@field title string
---@field root string
---@field repo_root string
---@field diffs Review.Diff[]
---@field others { diff: string, title: string, count: integer, repo: string, newer: boolean }[]
---@field skipped { diff: string, repo: string }[]

---@class Review.Comment : DiffCommentPlace
---@field id string The diff commented on.
---@field hash string The commit it was made on.
---@field code string[] The lines commented on.
---@field text string

---@class Review.State
---@field at string? The diff last checked out here.
---@field viewed table<string, table<string, string>> Diff id -> file -> its key when viewed.
---@field comments Review.Comment[]

---@class Review.Row What a panel line stands for.
---@field diff integer?
---@field file integer?
---@field comment Review.Comment?
---@field stack string? A diff of another stack.

---@class Review
---@field data Review.Data
---@field state Review.State
---@field index integer The diff checked out.
---@field tab integer
---@field panel_win integer
---@field panel_buf integer
---@field rows table<integer, Review.Row> By panel line.
---@field busy boolean A refresh or a send is running.

---@type table<string, Review>
M.reviews = {}

local PANEL_WIDTH = 48
local PANEL_NS = vim.api.nvim_create_namespace("session_review_panel")
local COMMENT_NS = vim.api.nvim_create_namespace("session_review_comments")
local GOTO_TIMEOUT_MS = 120000
local SCRIPT = vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)):gsub("nvim/lua/lib/[^/]+$", "bin/session-review")

local function warn(msg)
	vim.notify(msg, vim.log.levels.WARN)
end

-- ── State ────────────────────────────────────────────────────────────

---@param session string
local function state_path(session)
	return vim.fs.joinpath(vim.env.XDG_STATE_HOME or vim.fs.normalize("~/.local/state"), "session-review", session, "state.json")
end

---@param session string
---@return Review.State
local function read_state(session)
	local file = io.open(state_path(session), "r")
	local ok, state = pcall(vim.json.decode, file and file:read("*a") or "")
	if file then
		file:close()
	end
	state = ok and state or {}
	return { at = state.at, viewed = state.viewed or {}, comments = state.comments or {} }
end

---@param r Review
local function save(r)
	local path = state_path(r.data.session)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	local file = assert(io.open(path .. ".tmp", "w"))
	file:write(vim.json.encode({
		at = r.state.at,
		viewed = next(r.state.viewed) and r.state.viewed or vim.empty_dict(),
		comments = r.state.comments,
	}))
	file:close()
	assert(vim.uv.fs_rename(path .. ".tmp", path))
end

---@param r Review
---@param d Review.Diff
---@param f Review.File
local function is_viewed(r, d, f)
	return (r.state.viewed[d.id] or {})[f.file] == f.key
end

---The first file of `d` not viewed yet, looking from `from` on and then from the top.
---@param r Review
---@param d Review.Diff
---@param from integer
---@return integer?
local function next_unviewed(r, d, from)
	for step = 0, #d.files - 1 do
		local i = (from - 1 + step) % #d.files + 1
		if not is_viewed(r, d, d.files[i]) then
			return i
		end
	end
end

-- ── The panel ────────────────────────────────────────────────────────

---A title without its leading "[tag]"s and "feat(scope): ", which every diff of
---a stack tends to share.
---@param title string
function M.short_title(title)
	local short = title
	while short:find("^%[[^%]]+%]%s*") do
		short = short:gsub("^%[[^%]]+%]%s*", "")
	end
	short = short:gsub("^%l+%([^)]*%)!?:%s*", ""):gsub("^%l+!?:%s*", "")
	return short ~= "" and short or title
end

---The directory every file is under, "" when there is none.
---@param files Review.File[]
local function common_dir(files)
	local common
	for _, f in ipairs(files) do
		local parts = vim.split(vim.fs.dirname(f.file), "/", { plain = true })
		if not common then
			common = parts
		end
		for i = 1, #common do
			if common[i] ~= parts[i] then
				common = vim.list_slice(common, 1, i - 1)
				break
			end
		end
	end
	return table.concat(common or {}, "/")
end

---@param r Review
local function render(r)
	if not vim.api.nvim_buf_is_valid(r.panel_buf) then
		return
	end
	local lines, marks, rows = {}, {}, {}
	---@param chunks { [1]: string, [2]: string? }[] Text and its highlight.
	---@param row table?
	local function add(chunks, row)
		local text = ""
		for _, chunk in ipairs(chunks) do
			if chunk[2] then
				table.insert(marks, { #lines, #text, #text + #chunk[1], chunk[2] })
			end
			text = text .. chunk[1]
		end
		table.insert(lines, text)
		rows[#lines] = row
	end

	local split = require("lib.diff-session").sessions[r.tab]
	local shown = split and split.review and split.index
	add({ { " " .. r.data.title, "Title" } })
	add({ { " ? for keys", "Comment" } })
	add({ { "" } })
	local cursor
	for i, d in ipairs(r.data.diffs) do
		local viewed = #vim.tbl_filter(function(f)
			return is_viewed(r, d, f)
		end, d.files)
		local done = #d.files > 0 and viewed == #d.files
		local plain = d.submitted and "Identifier" or "Comment"
		local count = string.format(" %d/%d ", viewed, #d.files)
		add({
			{ i == r.index and "▸" or " ", "DiagnosticOk" },
			{ done and "✓ " or "  ", "DiagnosticOk" },
			{ d.diff or d.hash, plain },
			{ count, done and "DiagnosticOk" or "Comment" },
			{ M.short_title(d.title), not d.submitted and "Comment" or nil },
		}, { diff = i })
		if d.on then
			add({ { "     ↳ on " .. (d.outdated and "an old version of " or "") .. d.on, d.outdated and "DiagnosticWarn" or "Comment" } }, { diff = i })
		end
		if i == r.index then
			cursor = #lines
			local common = common_dir(d.files)
			for j, f in ipairs(d.files) do
				local dir = vim.fs.dirname(f.file):sub(#common + 1):gsub("^/", "")
				add({
					{ is_viewed(r, d, f) and "   ✓ " or "     ", "DiagnosticOk" },
					{ vim.fs.basename(f.file), j == shown and "CursorLineNr" or nil },
					{ f.added > 0 and " +" .. f.added or "", "Added" },
					{ f.removed > 0 and " −" .. f.removed or "", "Removed" },
					{ dir ~= "." and "  " .. dir or "", "Comment" },
				}, { diff = i, file = j })
				if j == shown then
					cursor = #lines
				end
				for _, c in ipairs(r.state.comments) do
					if c.id == d.id and c.file == f.file then
						add({ { "       ▍", "DiagnosticInfo" }, { c.line1 .. " ", "Comment" }, { (c.text:gsub("\n.*", " …")) } }, { diff = i, file = j, comment = c })
					end
				end
			end
		end
	end
	if #r.state.comments > 0 then
		add({ { "" } })
		add({ { string.format(" %d comment%s to send", #r.state.comments, #r.state.comments == 1 and "" or "s"), "DiagnosticInfo" }, { "  <leader>hC", "Comment" } })
	end
	if #r.data.others > 0 then
		add({ { "" } })
		add({ { " This session's other stacks", "Comment" } })
		for _, other in ipairs(r.data.others) do
			add({
				{ "   " .. other.diff, "Identifier" },
				{ string.format(" (%d) ", other.count), "Comment" },
				{ other.newer and "newer " or "", "DiagnosticInfo" },
				{ M.short_title(other.title) },
			}, { stack = other.diff })
		end
	end
	for _, skipped in ipairs(r.data.skipped) do
		add({ { string.format("   %s is in %s, not shown", skipped.diff, skipped.repo), "Comment" } })
	end

	r.rows = rows
	vim.bo[r.panel_buf].modifiable = true
	vim.api.nvim_buf_set_lines(r.panel_buf, 0, -1, false, lines)
	vim.bo[r.panel_buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(r.panel_buf, PANEL_NS, 0, -1)
	for _, mark in ipairs(marks) do
		vim.api.nvim_buf_set_extmark(r.panel_buf, PANEL_NS, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
	end
	-- Follow the file being read, but leave a cursor that is in the panel alone.
	if cursor and vim.api.nvim_win_is_valid(r.panel_win) and vim.api.nvim_get_current_win() ~= r.panel_win then
		vim.api.nvim_win_set_cursor(r.panel_win, { cursor, 0 })
	end
end

-- ── Comments ─────────────────────────────────────────────────────────

---Where commented code is now in a buffer: its line, or the nearest one that
---reads the same after a rebase moved it. nil when it is gone.
---@param lines string[]
---@param comment Review.Comment
---@return integer?
function M.locate(lines, comment)
	for distance = 0, #lines do
		for _, lnum in ipairs({ comment.line1 + distance, comment.line1 - distance }) do
			if lines[lnum] == comment.code[1] and lnum >= 1 then
				return lnum
			end
		end
	end
end

---Shows the comments on the file in the split's panes.
---@param r Review
---@param split DiffSession
local function show_comments(r, split)
	local pair, d = split.pairs[split.index], r.data.diffs[r.index]
	for _, side in ipairs({ { buf = pair.new_buf, new = true }, { buf = pair.old_buf, new = false } }) do
		vim.api.nvim_buf_clear_namespace(side.buf, COMMENT_NS, 0, -1)
		local lines
		for _, comment in ipairs(r.state.comments) do
			if comment.id == d.id and comment.file == pair.file and comment.is_new_file == side.new then
				lines = lines or vim.api.nvim_buf_get_lines(side.buf, 0, -1, false)
				local lnum = M.locate(lines, comment)
				if lnum then
					vim.api.nvim_buf_set_extmark(side.buf, COMMENT_NS, lnum - 1, 0, {
						virt_text = { { "▍ " .. comment.text:gsub("\n.*", " …"), "DiagnosticVirtualTextInfo" } },
						-- At the pane's edge: past the end of a long line it would be out of sight.
						virt_text_pos = "right_align",
					})
				end
			end
		end
	end
end

---@param r Review
---@return DiffComments
local function comment_store(r)
	---@param at DiffCommentPlace
	local function find(at)
		local id = r.data.diffs[r.index].id
		for i, c in ipairs(r.state.comments) do
			if c.id == id and c.file == at.file and c.is_new_file == at.is_new_file and c.line1 <= at.line1 and at.line1 <= c.line2 then
				return i, c
			end
		end
	end
	return {
		get = function(at)
			local _, comment = find(at)
			return comment and comment.text
		end,
		set = function(at, text)
			local d, split = r.data.diffs[r.index], require("lib.diff-session").sessions[r.tab]
			local i, comment = find(at)
			if text == "" then
				table.remove(r.state.comments, i)
			elseif comment then
				comment.text = text
			else
				local pair = split.pairs[split.index]
				local buf = at.is_new_file and pair.new_buf or pair.old_buf
				table.insert(r.state.comments, {
					id = d.id,
					hash = d.hash,
					file = at.file,
					is_new_file = at.is_new_file,
					line1 = at.line1,
					line2 = at.line2,
					code = vim.api.nvim_buf_get_lines(buf, at.line1 - 1, at.line2, false),
					text = text,
				})
			end
			save(r)
			show_comments(r, split)
			render(r)
		end,
	}
end

---The message that sends `comments` to the session.
---@param comments Review.Comment[]
function M.message(comments)
	local parts = { #comments == 1 and "Review comment from Neovim:" or string.format("%d review comments from Neovim:", #comments) }
	for i, c in ipairs(comments) do
		local lines = c.line1 == c.line2 and tostring(c.line1) or (c.line1 .. "-" .. c.line2)
		local code = table.concat(c.code, "\n")
		local fence = "```"
		while code:find(fence, 1, true) do
			fence = fence .. "`"
		end
		local where = c.is_new_file and "commit " .. c.hash or "the old side of commit " .. c.hash
		table.insert(parts, string.format("%d. %s `%s:%s` (%s)\n%s\n%s\n%s\n%s", i, c.id, c.file, lines, where, fence, code, fence, c.text))
	end
	return table.concat(parts, "\n\n")
end

---@param r Review
local function send(r)
	local sending = vim.list_slice(r.state.comments)
	if #sending == 0 then
		return vim.notify("No comments to send; make one with <leader>hc")
	end
	if r.busy then
		return warn("Still busy with the last send or refresh")
	end
	r.busy = true
	local text = M.message(sending)
	local file = vim.fn.tempname()
	vim.fn.writefile(vim.split(text, "\n"), file)
	vim.system({
		"agentcloudctl", "send",
		"--session", r.data.session,
		"--text-file", file,
		-- The same comments sent again, after an answer that never came, arrive once.
		"--idempotency-key", "nvim-review-" .. vim.fn.sha256(text):sub(1, 32),
	}, { text = true, timeout = 60000 }, vim.schedule_wrap(function(out)
		r.busy = false
		os.remove(file)
		if out.code ~= 0 then
			local why = vim.trim(out.stderr or "")
			return vim.notify("Comments not sent, and kept here: " .. (why ~= "" and why or "exit " .. out.code), vim.log.levels.ERROR)
		end
		r.state.comments = vim.tbl_filter(function(c)
			return not vim.list_contains(sending, c)
		end, r.state.comments)
		save(r)
		local split = require("lib.diff-session").sessions[r.tab]
		if split and split.review then
			show_comments(r, split)
		end
		render(r)
		vim.notify(string.format("Sent %d comment%s to the session", #sending, #sending == 1 and "" or "s"))
	end))
end

-- ── Moving between diffs ─────────────────────────────────────────────

---Buffers of the review's files on disk.
---@param r Review
local function live_buffers(r)
	return vim.tbl_filter(function(buf)
		return vim.api.nvim_buf_is_loaded(buf)
			and vim.bo[buf].buftype == ""
			and vim.startswith(vim.api.nvim_buf_get_name(buf), r.data.repo_root .. "/")
	end, vim.api.nvim_list_bufs())
end

---@param r Review
local function ensure_panel(r)
	if not vim.api.nvim_win_is_valid(r.panel_win) then
		vim.cmd("topleft vsplit")
		r.panel_win = vim.api.nvim_get_current_win()
	end
	vim.api.nvim_win_set_buf(r.panel_win, r.panel_buf)
	-- [0]: for the panel's buffer only, so splits made from it start clean.
	local wo = vim.wo[r.panel_win][0]
	wo.wrap, wo.number, wo.relativenumber = false, false, false
	wo.cursorline, wo.signcolumn, wo.statuscolumn, wo.list = true, "no", "", false
	vim.w[r.panel_win].custom_winbar_text = " Review"
end

---@param r Review
---@param file integer
local function open_split(r, file)
	local d = r.data.diffs[r.index]
	ensure_panel(r)
	vim.api.nvim_set_current_win(r.panel_win)
	if #d.files == 0 then
		render(r)
		return vim.notify((d.diff or d.hash) .. " changes no files")
	end
	require("lib.meta-hg").open_diff_split({
		files = vim.tbl_map(function(f)
			return { file = f.file, old_file = f.old_file }
		end, d.files),
		index = file,
		target = { hash = d.hash, is_current = true, diff = d.diff },
		parent_rev = d.parent,
		repo_root = r.data.repo_root,
		split_from = r.panel_win,
		review = {
			step = function(direction)
				M.step(r, direction)
			end,
			set_viewed = function(viewed)
				M.set_viewed(r, viewed)
			end,
			send = function()
				send(r)
			end,
			comments = d.mine and comment_store(r) or nil,
		},
		on_show = function(split)
			show_comments(r, split)
			render(r)
			if vim.fn.diff_hlID(1, 1) == 0 then
				vim.cmd("silent! normal! ]czz")
			end
		end,
	})
	vim.wo[r.panel_win].winfixwidth = true
	vim.api.nvim_win_set_width(r.panel_win, PANEL_WIDTH)
	vim.cmd("wincmd =")
end

---Checks out diff `index` and shows it.
---@param r Review
---@param index integer
---@param file integer? Defaults to the first file not viewed yet.
---@return boolean moved
function M.go(r, index, file)
	local d = r.data.diffs[index]
	for _, buf in ipairs(live_buffers(r)) do
		if vim.bo[buf].modified then
			warn("Save " .. vim.fn.bufname(buf) .. " first")
			return false
		end
	end
	local out = vim.system({ "sl", "goto", d.hash }, { cwd = r.data.repo_root, text = true }):wait(GOTO_TIMEOUT_MS)
	if out.code ~= 0 then
		warn(string.format("Can't check out %s: %s", d.diff or d.hash, vim.trim(out.stderr or "")))
		return false
	end
	r.index = index
	r.state.at = d.id
	save(r)

	local diff_session = require("lib.diff-session")
	if diff_session.sessions[r.tab] then
		diff_session.close(diff_session.sessions[r.tab])
	end
	for _, buf in ipairs(live_buffers(r)) do
		if vim.fn.filereadable(vim.api.nvim_buf_get_name(buf)) == 0 and #vim.fn.win_findbuf(buf) == 0 then
			-- This commit doesn't have the file; reloading would only complain.
			vim.api.nvim_buf_delete(buf, {})
		else
			-- By number: a bare :checktime skips buffers that aren't in a window.
			vim.cmd("silent! checktime " .. buf)
		end
	end
	open_split(r, file or next_unviewed(r, d, 1) or 1)
	return true
end

---@param r Review
---@param direction 1|-1
function M.step(r, direction)
	local index = r.index + direction
	if not r.data.diffs[index] then
		return vim.notify(direction == 1 and "This is the last diff" or "This is the first diff")
	end
	M.go(r, index)
end

---Marks the shown file, or unmarks it. After marking, shows the next file not
---viewed yet, moving on to the next diff when this one is done.
---@param r Review
---@param viewed boolean
function M.set_viewed(r, viewed)
	local diff_session = require("lib.diff-session")
	local split, d = diff_session.sessions[r.tab], r.data.diffs[r.index]
	local f = d.files[split.index]
	r.state.viewed[d.id] = r.state.viewed[d.id] or {}
	r.state.viewed[d.id][f.file] = viewed and f.key or nil
	save(r)
	if not viewed then
		return render(r)
	end
	local file = next_unviewed(r, d, split.index)
	if file then
		return diff_session.show_pair(split, file)
	end
	render(r)
	for step = 1, #r.data.diffs - 1 do
		local index = (r.index - 1 + step) % #r.data.diffs + 1
		local other = r.data.diffs[index]
		if other.submitted and next_unviewed(r, other, 1) then
			M.go(r, index)
			return
		end
	end
	vim.notify("Every file of the session's diffs is viewed")
end

-- ── Opening and refreshing ───────────────────────────────────────────

local HELP = {
	" In the diff                            ",
	"   ]d [d   check out the next/previous diff",
	"   ]f [f   next/previous file",
	"   ]v      mark the file viewed, go on",
	"   [v      unmark it",
	"   <leader>hc  comment (or edit the one there)",
	"   <leader>hC  send the comments",
	"   gq      close the diff",
	" Here",
	"   <CR>    go to what is on the line",
	"   gx      open the diff on Phabricator",
	"   r       look for new versions",
}

---Runs `session-review load` again, for new versions or for another stack.
---@param r Review
---@param on string? A diff of the stack wanted; defaults to the current one.
local function refresh(r, on)
	if r.busy then
		return warn("Still busy with the last send or refresh")
	end
	r.busy = true
	vim.notify("Reading the session's diffs…")
	-- No diff is current when the first checkout was refused.
	local current = r.data.diffs[r.index] or r.data.diffs[1]
	local cmd = { SCRIPT, "load", "--on", on or current.id, r.data.session }
	vim.system(cmd, { text = true }, vim.schedule_wrap(function(out)
		r.busy = false
		if out.code ~= 0 then
			local lines = vim.split(vim.trim(out.stderr or ""), "\n")
			return warn(lines[#lines])
		end
		M.show(vim.json.decode(out.stdout, { luanil = { object = true, array = true } }))
	end))
end

---@param r Review
local function map_panel(r)
	local function map(lhs, desc, run)
		vim.keymap.set("n", lhs, run, { buffer = r.panel_buf, nowait = true, desc = desc })
	end
	local function row()
		return r.rows[vim.api.nvim_win_get_cursor(0)[1]] or {}
	end
	map("<CR>", "Go to diff, file or stack", function()
		local at = row()
		local split = require("lib.diff-session").sessions[r.tab]
		if at.stack then
			refresh(r, at.stack)
		elseif at.diff == r.index and at.file and split then
			require("lib.diff-session").show_pair(split, at.file)
		elseif at.diff then
			M.go(r, at.diff, at.file)
		end
		split = require("lib.diff-session").sessions[r.tab]
		if at.comment and split then
			local win = at.comment.is_new_file and split.left_win or split.right_win
			vim.api.nvim_set_current_win(win)
			local lnum = M.locate(vim.api.nvim_buf_get_lines(0, 0, -1, false), at.comment)
			if lnum then
				vim.api.nvim_win_set_cursor(win, { lnum, 0 })
				vim.cmd("normal! zz")
			end
		end
	end)
	map("gx", "Open diff on Phabricator", function()
		local at = row()
		local diff = at.stack or (at.diff and r.data.diffs[at.diff].diff)
		if diff then
			require("meta.util").open_url("https://www.internalfb.com/diff/" .. diff)
		end
	end)
	map("]d", "Next diff", function()
		M.step(r, 1)
	end)
	map("[d", "Previous diff", function()
		M.step(r, -1)
	end)
	map("r", "Look for new versions", function()
		refresh(r)
	end)
	map("<leader>hC", "Send comments to the session", function()
		send(r)
	end)
	map("?", "Show keys", function()
		vim.lsp.util.open_floating_preview(HELP, "", { border = "rounded", focusable = false })
	end)
end

---@param data Review.Data
---@return Review
local function create(data)
	vim.cmd("tabnew")
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_name(buf, "review://" .. data.session)
	vim.bo[buf].filetype = "sessionreview"
	---@type Review
	local r = {
		data = data,
		state = read_state(data.session),
		index = 0,
		tab = vim.api.nvim_get_current_tabpage(),
		panel_win = vim.api.nvim_get_current_win(),
		panel_buf = buf,
		rows = {},
		busy = false,
	}
	vim.t[r.tab].tab_name = "review: " .. data.title
	local empty = vim.api.nvim_win_get_buf(r.panel_win)
	ensure_panel(r)
	pcall(vim.api.nvim_buf_delete, empty, {})
	map_panel(r)
	vim.api.nvim_create_autocmd("TabClosed", {
		callback = function()
			if vim.api.nvim_tabpage_is_valid(r.tab) then
				return
			end
			if vim.api.nvim_buf_is_valid(buf) then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
			M.reviews[data.session] = nil
			return true
		end,
	})
	M.reviews[data.session] = r
	return r
end

---Opens the session's review, or brings the open one up to date.
---@param data Review.Data
function M.show(data)
	local r = M.reviews[data.session]
	local before = r and r.data
	local was = before and before.diffs[r.index]
	if r then
		r.data = data
	else
		r = create(data)
	end

	local index, first
	for i, d in ipairs(data.diffs) do
		index = d.id == (was and was.id or r.state.at) and i or index
		first = first or (d.submitted and i)
	end
	index = index or first or 1
	local d = data.diffs[index]
	if was and was.hash == d.hash and before.repo_root == data.repo_root then
		-- What is on screen is still right; leave it, and the cursor, alone.
		r.index = index
		render(r)
		local changed = not vim.deep_equal(before.diffs, data.diffs)
		return vim.notify(changed and "Updated the diffs around this one" or "No new versions")
	end

	local split = require("lib.diff-session").sessions[r.tab]
	local file, view
	if was and was.id == d.id and split then
		for i, f in ipairs(d.files) do
			file = f.file == split.pairs[split.index].file and i or file
		end
		vim.api.nvim_win_call(split.left_win, function()
			view = vim.fn.winsaveview()
		end)
	end
	vim.api.nvim_set_current_tabpage(r.tab)
	if not M.go(r, index, file) then
		-- Still on the old commit, whose diff is on screen.
		r.data = before or data
		return render(r)
	end
	if file then
		vim.fn.winrestview(view)
	end
	if was and was.id == d.id then
		vim.notify("Now on the new version of " .. (d.diff or d.hash))
	end
end

---RPC entry point for bin/session-review; returns at once.
---@param path string The file holding a Review.Data.
---@return string result "ok", or "error: <reason>"
function M.open_file(path)
	local ok, data = pcall(function()
		return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
	end)
	if not ok then
		return "error: " .. tostring(data)
	end
	local function show()
		M.show(data)
	end
	if #vim.api.nvim_list_uis() > 0 then
		vim.schedule(show)
	else
		-- A server just started has no terminal yet: windows would get sizes for
		-- one it doesn't have, and plugins are still waiting for it to load.
		vim.api.nvim_create_autocmd("UIEnter", { once = true, callback = vim.schedule_wrap(show) })
	end
	return "ok"
end

return M
