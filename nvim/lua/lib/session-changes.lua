-- What a Metamate session changed in its checkout, as a quickfix list: the
-- files its draft commits and its uncommitted edits touch (`sl status` against
-- the nearest public ancestor), each at its first changed line.
--
-- bin-macos/nvs-open sends this file's source to the workspace's nvim over RPC
-- and calls show(); it does not depend on the file being installed on the host.
-- show() returns at once and fills the list when `sl` answers, so the RPC call
-- does not wait on it. The list is pushed as a new one (`:colder` returns to the
-- one before), titled after the session.

local M = {}

local function run(cmd, cwd, on_done)
	vim.system(cmd, { cwd = cwd, text = true }, function(result)
		vim.schedule(function()
			on_done(result)
		end)
	end)
end

--- Quickfix items from `sl status` output ("M path", root-relative); removed
--- and untracked files are left out, as there is nothing to open.
---@param root string
---@param status string
---@return table[]
function M.items(root, status)
	local items = {}
	for line in status:gmatch("[^\n]+") do
		local code, file = line:match("^(%S) (.+)$")
		if code == "M" or code == "A" then
			table.insert(items, { filename = root .. "/" .. file, lnum = 1, text = code == "A" and "added" or "modified" })
		end
	end
	return items
end

--- The first changed line of each file, from a zero-context diff.
---@param items table[]
---@param diff string
function M.first_lines(items, diff)
	local first = {}
	local current
	for line in diff:gmatch("[^\n]+") do
		local file = line:match("^%+%+%+ b/(.+)$")
		if file then
			current = file
		else
			local start = line:match("^@@ %-%d+,?%d* %+(%d+)")
			if start and current and not first[current] then
				first[current] = math.max(tonumber(start), 1)
			end
		end
	end
	for _, item in ipairs(items) do
		for file, lnum in pairs(first) do
			if item.filename:sub(-#file - 1) == "/" .. file then
				item.lnum = lnum
			end
		end
	end
end

local BASE = "max(public() & ::.)"

---@param path string a folder in the checkout
---@param title string|nil
function M.show(path, title)
	run({ "sl", "root" }, path, function(root_result)
		if root_result.code ~= 0 then
			return
		end
		local root = vim.trim(root_result.stdout)
		run({ "sl", "status", "--root-relative", "--rev", BASE }, root, function(status)
			if status.code ~= 0 then
				vim.notify("sl status failed in " .. root .. ": " .. (status.stderr or ""), vim.log.levels.WARN)
				return
			end
			local items = M.items(root, status.stdout)
			local list_title = title or ("Changes in " .. root)
			if #items == 0 then
				vim.notify(list_title .. ": no changes")
				return
			end
			run({ "sl", "diff", "--rev", BASE, "-U0", "--git" }, root, function(diff)
				if diff.code == 0 then
					M.first_lines(items, diff.stdout)
				end
				vim.fn.setqflist({}, " ", { title = list_title, items = items })
				vim.cmd("botright copen")
			end)
		end)
	end)
	return ""
end

return M
