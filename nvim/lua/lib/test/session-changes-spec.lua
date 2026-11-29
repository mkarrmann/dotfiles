-- Headless test for lib.session-changes.
-- nvim --headless -u NONE --cmd "set rtp+=$HOME/dotfiles/nvim" -c "lua require('lib.test.session-changes-spec').run()" -c "qa!"

local M = {}

local function assert_eq(actual, expected, label)
	if not vim.deep_equal(actual, expected) then
		error(string.format("%s: expected %s, got %s", label, vim.inspect(expected), vim.inspect(actual)))
	end
end

function M.run()
	local changes = require("lib.session-changes")

	local items = changes.items("/r", "M fbcode/a.cpp\nA fbcode/new.h\nR fbcode/gone.cpp\n? junk.txt\n! missing.txt\n")
	assert_eq(items, {
		{ filename = "/r/fbcode/a.cpp", lnum = 1, text = "modified" },
		{ filename = "/r/fbcode/new.h", lnum = 1, text = "added" },
	}, "modified and added files only, at line 1")

	changes.first_lines(items, table.concat({
		"diff --git a/fbcode/a.cpp b/fbcode/a.cpp",
		"--- a/fbcode/a.cpp",
		"+++ b/fbcode/a.cpp",
		"@@ -10,2 +12,3 @@ int f() {",
		"@@ -40 +43 @@",
		"diff --git a/fbcode/new.h b/fbcode/new.h",
		"new file mode 100644",
		"--- /dev/null",
		"+++ b/fbcode/new.h",
		"@@ -0,0 +1,5 @@",
	}, "\n"))
	assert_eq(items[1].lnum, 12, "a modified file opens at its first hunk")
	assert_eq(items[2].lnum, 1, "a new file opens at its top")

	local deletion = { { filename = "/r/x.py", lnum = 1, text = "modified" } }
	changes.first_lines(deletion, "+++ b/x.py\n@@ -5,2 +4,0 @@\n")
	assert_eq(deletion[1].lnum, 4, "a pure deletion opens where the lines were")

	local zero = { { filename = "/r/y.py", lnum = 1, text = "modified" } }
	changes.first_lines(zero, "+++ b/y.py\n@@ -1 +0,0 @@\n")
	assert_eq(zero[1].lnum, 1, "a deletion at the top opens at line 1, not 0")

	print("session-changes spec: ok")
end

return M
