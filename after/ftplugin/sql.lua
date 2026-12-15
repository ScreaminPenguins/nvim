local set = vim.opt_local

set.expandtab = true
set.shiftwidth = 2
set.tabstop = 2
set.foldmethod = "indent"

-- K on a table name shows its columns (custom.dbmeta); elsewhere falls back to
-- LSP hover / keywordprg. config/lsp.lua re-applies this on LspAttach.
vim.keymap.set("n", "K", function()
	require("custom.dbmeta").smart_k()
end, { buffer = true, desc = "Database: table columns / LSP hover" })
