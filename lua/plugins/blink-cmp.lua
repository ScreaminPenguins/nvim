-- blink.cmp — completion engine
-- https://github.com/saghen/blink.cmp

require("blink.cmp").setup({
  keymap = { preset = "super-tab" },

  -- auto_show defaults to true — explicitly disabled here
  completion = {
    documentation = { auto_show = false },
  },

  sources = {
    per_filetype = {
      lua = { inherit_defaults = true, "lazydev" },
      -- vim-dadbod-completion: table/column completion in DB buffers;
      -- dbfuncs: the connected server's functions with argument snippets.
      sql = { inherit_defaults = true, "dadbod", "dbfuncs" },
      mysql = { inherit_defaults = true, "dadbod", "dbfuncs" },
      plsql = { inherit_defaults = true, "dadbod", "dbfuncs" },
    },
    providers = {
      lazydev = {
        name = "LazyDev",
        module = "lazydev.integrations.blink",
        score_offset = 100, -- float lazydev items above LSP items in lua buffers
      },
      dadbod = {
        name = "Dadbod",
        module = "vim_dadbod_completion.blink",
      },
      dbfuncs = {
        name = "DBFuncs",
        module = "custom.dbfuncs",
      },
    },
  },

  fuzzy = { implementation = "prefer_rust" },
})
