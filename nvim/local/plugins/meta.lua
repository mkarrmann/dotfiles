local META_NVIM_DIR = vim.fn.isdirectory("/usr/share/fb-editor-support/nvim") == 1
	and "/usr/share/fb-editor-support/nvim"
	or "/usr/local/share/fb-editor-support/nvim"

return {
	{
		-- npm on a devserver is a stub that refuses to install anything, so Mason
		-- can never install the npm tools LazyVim's markdown extra asks for, and
		-- would retry and fail on every start. Markdown linting uses rumdl
		-- instead (plugins/overrides.lua).
		"mason-org/mason.nvim",
		opts = function(_, opts)
			if vim.fn.has("mac") == 1 then
				return
			end
			local npm_only = { ["markdownlint-cli2"] = true, ["markdown-toc"] = true }
			opts.ensure_installed = vim.tbl_filter(function(tool)
				return not npm_only[tool]
			end, opts.ensure_installed or {})
		end,
	},
	{
		dir = META_NVIM_DIR,
		name = "meta.nvim",
		cond = function() return vim.fn.isdirectory(META_NVIM_DIR) == 1 end,
		-- meta.nvim's init requires null-ls (meta/null-ls/init.lua), so none-ls
		-- has to be on the runtimepath first.
		dependencies = { "nvimtools/none-ls.nvim" },
		init = function()
			-- meta.nvim's init runs require("meta.hg").setup(). lib.meta-hg is our
			-- fork of that module; serve it instead, so only one implementation
			-- registers sign and blame autocmds.
			package.preload["meta.hg"] = function()
				return require("lib.meta-hg")
			end
		end,
		config = function()
			require("lib.meta-root").setup()
			local meta = require("meta")
			meta.setup()

			require("null-ls").register({
				meta.null_ls.diagnostics.arclint,
				meta.null_ls.formatting.arclint,
			})

			-- arclint's formatter registers for every filetype but refuses to run
			-- in fbsource, which leaves none-ls holding LazyVim's primary format
			-- slot and doing nothing. Give linttool the slot where it attaches.
			require("lib.meta-format").setup()
		end,
	},
}
