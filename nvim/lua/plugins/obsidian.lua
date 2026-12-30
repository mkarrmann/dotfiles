return {
	{
		"obsidian-nvim/obsidian.nvim",
		event = { "BufReadPre *.md", "BufNewFile *.md" },
		cmd = "Obsidian",
		config = function()
			vim.api.nvim_create_autocmd("FileType", {
				pattern = "markdown",
				callback = function()
					vim.opt_local.conceallevel = 2
				end,
			})
			vim.api.nvim_create_autocmd("User", {
				pattern = "ObsidianNoteEnter",
				callback = function(ev)
					vim.keymap.set("n", "<leader>ch", "<cmd>Obsidian toggle_checkbox<cr>", {
						buffer = ev.buf,
						desc = "Toggle checkbox",
					})
				end,
			})

			local vault = require("lib.agent-session").resolve_vault_root()
			require("obsidian").setup({
				legacy_commands = false,
				workspaces = { { name = "default", path = vault } },
				notes_subdir = "Pad",
				new_notes_location = "notes_subdir",
				frontmatter = { enabled = false },
				note_id_func = function(title)
					if title then
						return title:lower():gsub("%s+", "-"):gsub("[^%w%-_]", "")
					end
					return tostring(os.time())
				end,
				open_notes_in = "current",
				ui = { enable = true },
				picker = { name = "telescope.nvim" },
			})
		end,
	},
}
