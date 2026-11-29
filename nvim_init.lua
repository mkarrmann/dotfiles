local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not (vim.uv or vim.loop).fs_stat(lazypath) then
	local lazyrepo = "https://github.com/folke/lazy.nvim.git"
	local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "--branch=stable", lazyrepo, lazypath })
	if vim.v.shell_error ~= 0 then
		vim.api.nvim_echo({
			{ "Failed to clone lazy.nvim:\n", "ErrorMsg" },
			{ out, "WarningMsg" },
			{ "\nPress any key to exit...", "MoreMsg" },
		}, true, {})
		-- Headless (bin/nvim-plugins-ensure) has nobody to press a key, and
		-- getchar() would block it forever.
		if #vim.api.nvim_list_uis() == 0 then
			vim.cmd([[cquit 1]])
		end
		vim.fn.getchar()
		vim.cmd([[quit]])
		return
	end
end
vim.opt.rtp:prepend(lazypath)

require("config.lazy")
