local M = {}

---@class DiffSession
---@field pairs DiffPair[]
---@field index integer
---@field left_win integer
---@field right_win integer
---@field update_winbar fun(session: DiffSession)
---@field on_close fun()?
---@field attached table<integer, true>? Buffers this session mapped keys in.
---@field on_show fun(session: DiffSession)? Called each time a pair is shown.
---@field review DiffReview? Set when the split shows one diff of a review.

---What a split can ask of the review it is part of (lib.session-review).
---@class DiffReview
---@field step fun(direction: 1|-1) Check out and show the next or previous diff.
---@field set_viewed fun(viewed: boolean) Mark the shown file; when viewed, go to the next one.
---@field send fun() Send the comments made so far.
---@field comments DiffComments? Where comments on this diff go; nil for Phabricator drafts.

---@class DiffComments
---@field get fun(at: DiffCommentPlace): string? The comment already there.
---@field set fun(at: DiffCommentPlace, text: string) "" removes it.

---@class DiffCommentPlace
---@field file string
---@field is_new_file boolean Whether the lines are the new side's.
---@field line1 integer
---@field line2 integer

---@class DiffPair
---@field file string
---@field old_buf integer?
---@field new_buf integer?
---@field is_live boolean? If true, new_buf is a real file buffer — don't delete on cleanup.
---@field load fun(pair: DiffPair)?

---@type table<integer, DiffSession>
M.sessions = {}

function M.create_pair_wins()
	vim.cmd("rightbelow vsplit")
	local left_win = vim.api.nvim_get_current_win()
	vim.cmd("rightbelow vsplit")
	local right_win = vim.api.nvim_get_current_win()
	return left_win, right_win
end

---The session whose pane is the current window, if any.
---@return DiffSession?
local function current_session()
	local session = M.sessions[vim.api.nvim_get_current_tabpage()]
	local win = vim.api.nvim_get_current_win()
	if session and (win == session.left_win or win == session.right_win) then
		return session
	end
end

---`review` actions are mapped only by a review's splits.
---@type table<string, {desc: string, run: fun(session: DiffSession), review: boolean?}>
local ACTIONS = {
	["]f"] = { desc = "Next diff file", run = function(s) M.cycle(s, 1) end },
	["[f"] = { desc = "Previous diff file", run = function(s) M.cycle(s, -1) end },
	["]F"] = { desc = "Last diff file", run = function(s) M.show_pair(s, #s.pairs) end },
	["[F"] = { desc = "First diff file", run = function(s) M.show_pair(s, 1) end },
	["gf"] = { desc = "Jump to diff file", run = function(s) M.jump_to_file(s) end },
	["gq"] = { desc = "Close diff", run = function(s) M.close(s) end },
	["]d"] = { desc = "Next diff in the review", review = true, run = function(s) s.review.step(1) end },
	["[d"] = { desc = "Previous diff in the review", review = true, run = function(s) s.review.step(-1) end },
	["]v"] = { desc = "Mark file viewed, go to the next", review = true, run = function(s) s.review.set_viewed(true) end },
	["[v"] = { desc = "Unmark file as viewed", review = true, run = function(s) s.review.set_viewed(false) end },
}

---@type table<integer, integer> Buffer -> sessions that mapped keys in it.
local attach_count = {}
---@type table<integer, table<string, table>> Buffer -> the buffer's own maps
--- the session keys replaced (e.g. LazyVim's treesitter ]f/[f), by key.
local replaced = {}

---Runs a map as if its key had been pressed.
---@param map table from nvim_get_keymap/nvim_buf_get_keymap
local function run_map(map)
	local rhs = map.rhs
	if map.callback then
		rhs = map.callback()
		if map.expr ~= 1 then
			return
		end
	end
	if rhs and rhs ~= "" then
		if map.expr == 1 and not map.callback then
			rhs = vim.api.nvim_eval(rhs)
		end
		-- "i": ahead of any typeahead, e.g. the second q of gqq
		vim.api.nvim_feedkeys(vim.keycode(rhs), map.noremap == 1 and "ni" or "mi", false)
	end
end

---What `key` does outside a diff pane: the map it replaced in `buf`, else a
---global map, else the built-in command.
---@param buf integer
---@param key string
local function run_usual(buf, key)
	local map = (replaced[buf] or {})[key]
	if not map then
		for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
			if m.lhs == key then
				map = m
				break
			end
		end
	end
	if map then
		return run_map(map)
	end
	local count = vim.v.count > 0 and tostring(vim.v.count) or ""
	vim.api.nvim_feedkeys(count .. key, "ni", false)
end

---@type table<integer, table<string, function>> Buffer -> our map callbacks, by key.
local ours = {}

---Maps session keys in `buf`, first saving the buffer's own maps for them that
---aren't ours.
---@param buf integer
---@param keys string[]
local function claim(buf, keys)
	for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
		if vim.list_contains(keys, map.lhs) and map.callback ~= ours[buf][map.lhs] then
			replaced[buf][map.lhs] = map
		end
	end
	for _, key in ipairs(keys) do
		local action = ACTIONS[key]
		local function callback()
			local session_here = current_session()
			if session_here and (session_here.review or not action.review) then
				return action.run(session_here)
			end
			run_usual(buf, key)
		end
		ours[buf][key] = callback
		vim.keymap.set("n", key, callback, { buffer = buf, desc = action.desc })
	end
end

---Maps the session keys in `buf` for `session`. A live file buffer can be in
---several sessions (one per tab) and in ordinary windows, so the maps look
---the session up from the current window when pressed, and fall back to the
---key's usual meaning outside diff panes. The buffer's own maps for those
---keys come back when the last session lets go of it.
---@param session DiffSession
---@param buf integer?
local function attach(session, buf)
	session.attached = session.attached or {}
	if not buf or session.attached[buf] then
		return
	end
	session.attached[buf] = true
	attach_count[buf] = (attach_count[buf] or 0) + 1
	ours[buf] = ours[buf] or {}
	replaced[buf] = replaced[buf] or {}
	local keys = {}
	for key, action in pairs(ACTIONS) do
		if not ours[buf][key] and (session.review or not action.review) then
			table.insert(keys, key)
		end
	end
	if #keys > 0 then
		claim(buf, keys)
	end
end

-- FileType handlers map keys in the buffer again, e.g. LazyVim's treesitter
-- ]f/[f when a live file is reloaded from disk; take the keys back after them.
vim.api.nvim_create_autocmd("FileType", {
	group = vim.api.nvim_create_augroup("lib.diff-session", {}),
	callback = function(ev)
		if attach_count[ev.buf] then
			vim.schedule(function()
				if attach_count[ev.buf] and vim.api.nvim_buf_is_valid(ev.buf) then
					claim(ev.buf, vim.tbl_keys(ours[ev.buf]))
				end
			end)
		end
	end,
})

---@param buf integer
local function detach(buf)
	attach_count[buf] = (attach_count[buf] or 1) - 1
	if attach_count[buf] > 0 then
		return
	end
	attach_count[buf] = nil
	local saved, mapped = replaced[buf], ours[buf]
	replaced[buf] = nil
	ours[buf] = nil
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	for key in pairs(mapped) do
		pcall(vim.keymap.del, "n", key, { buffer = buf })
	end
	vim.api.nvim_buf_call(buf, function()
		for _, map in pairs(saved) do
			vim.fn.mapset("n", false, map)
		end
	end)
end

---Maps the session keys in a pair's buffers; call once the pair has loaded.
---@param session DiffSession
---@param pair DiffPair
function M.attach_pair(session, pair)
	attach(session, pair.old_buf)
	attach(session, pair.new_buf)
end

---@param session DiffSession
---@param index integer
function M.show_pair(session, index)
	if
		not vim.api.nvim_win_is_valid(session.left_win)
		or not vim.api.nvim_win_is_valid(session.right_win)
	then
		vim.notify("Diff windows are no longer valid", vim.log.levels.WARN)
		M.close(session)
		return
	end

	local pair = session.pairs[index]
	-- set even if the pair can't be shown, so ]f/[f move past it
	session.index = index
	if not pair.old_buf or not vim.api.nvim_buf_is_valid(pair.old_buf) then
		if pair.load then
			pair.load(pair)
		end
		if not pair.old_buf or not vim.api.nvim_buf_is_valid(pair.old_buf) then
			vim.notify("Can't show " .. pair.file, vim.log.levels.WARN)
			return
		end
	end

	require("lib.diff-opts").show(session.left_win, pair.new_buf, session.right_win, pair.old_buf)
	session.update_winbar(session)
	vim.api.nvim_set_current_win(session.left_win)
	if session.on_show then
		session.on_show(session)
	end
end

---@param session DiffSession
---@param direction 1|-1
function M.cycle(session, direction)
	if #session.pairs <= 1 then
		vim.notify("Only one file in this diff", vim.log.levels.INFO)
		return
	end
	local n = #session.pairs
	local new_index = ((session.index - 1 + direction) % n) + 1
	M.show_pair(session, new_index)
end

function M.jump_to_file(session)
	---@type {index: integer, file: string}[]
	local items = {}
	for i, pair in ipairs(session.pairs) do
		table.insert(items, { index = i, file = pair.file })
	end

	vim.ui.select(items, {
		prompt = "Jump to file:",
		format_item = function(item)
			local marker = item.index == session.index and " (current)" or ""
			return string.format("[%d/%d] %s%s", item.index, #session.pairs, item.file, marker)
		end,
	}, function(choice)
		if choice then
			M.show_pair(session, choice.index)
		end
	end)
end

---@param session DiffSession
function M.cleanup(session)
	for buf in pairs(session.attached or {}) do
		detach(buf)
	end
	session.attached = {}
	for _, pair in ipairs(session.pairs) do
		if pair.old_buf and vim.api.nvim_buf_is_valid(pair.old_buf) then
			vim.api.nvim_buf_delete(pair.old_buf, { force = true })
		end
		if pair.new_buf and vim.api.nvim_buf_is_valid(pair.new_buf) and not pair.is_live then
			vim.api.nvim_buf_delete(pair.new_buf, { force = true })
		end
	end
	for key, s in pairs(M.sessions) do
		if s == session then
			M.sessions[key] = nil
			break
		end
	end
end

function M.close(session)
	if session.on_close then
		session.on_close()
	else
		M.cleanup(session)
	end
end

---@param key any
---@param session DiffSession
function M.register(key, session)
	M.sessions[key] = session
	for _, pair in ipairs(session.pairs) do
		M.attach_pair(session, pair)
	end
end

return M
