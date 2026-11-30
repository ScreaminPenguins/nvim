-- =============================================================================
-- custom/dbstatus.lua
-- =============================================================================
-- Statusline segment for dadbod work, so a long query is visible at a glance
-- after stepping away:
--
--   󰆼 orders-prod 01:23            one query running (live elapsed time)
--   󰆼 3 running · 04:10            several (longest elapsed)
--   󰈝 orders-prod export 00:42     a :DBExport re-run
--   ✓ orders-prod 12.4s @14:02     last finished: ok / ✗ failed / ⊘ cancelled
--
-- The last result stays until the next run, a click on the segment, or
-- :DBStatusClear. lualine redraws once a second, which keeps the timer live.
--
-- Queries are tracked from dadbod's `User <output>/DBExecutePre|Post` events
-- (the output buffer's b:db carries runtime / exit_status / canceled by Post);
-- custom.dbexport reports its own jobs through start()/finish().
-- =============================================================================

local M = {}

local runs = {} -- id -> { label, kind, started (uv.now ms) }
local last -- { label, kind, state = "ok"|"failed"|"cancelled", secs, finished_at }
local next_id = 0

local ICON = { query = "󰆼", export = "󰈝" }
local STATE = { ok = "✓", failed = "✗", cancelled = "⊘" }

local function clock(secs)
	secs = math.floor(secs)
	local h, m, s = math.floor(secs / 3600), math.floor(secs % 3600 / 60), secs % 60
	return h > 0 and string.format("%d:%02d:%02d", h, m, s) or string.format("%02d:%02d", m, s)
end

local function duration(secs)
	return secs < 60 and string.format("%.1fs", secs) or clock(secs)
end

local function redraw()
	pcall(vim.cmd.redrawstatus)
end

--- Begin tracking a run; returns its id. `id` may be given to key it (a re-run
--- under the same id replaces the previous one).
function M.start(label, kind, id)
	if not id then
		next_id = next_id + 1
		id = next_id
	end
	runs[id] = { label = label or "query", kind = kind or "query", started = vim.uv.now() }
	redraw()
	return id
end

--- End a run. state: "ok" | "failed" | "cancelled"; secs defaults to the
--- elapsed time since start().
function M.finish(id, state, secs)
	local run = runs[id]
	if not run then
		return
	end
	runs[id] = nil
	last = {
		label = run.label,
		kind = run.kind,
		state = state,
		secs = secs or (vim.uv.now() - run.started) / 1000,
		finished_at = os.time(),
	}
	redraw()
end

function M.clear()
	last = nil
	redraw()
end

function M.visible()
	return next(runs) ~= nil or last ~= nil
end

local function running()
	local n, oldest = 0, nil
	for _, r in pairs(runs) do
		n = n + 1
		if not oldest or r.started < oldest.started then
			oldest = r
		end
	end
	return n, oldest
end

function M.statusline()
	local n, oldest = running()
	if n > 0 then
		local elapsed = clock((vim.uv.now() - oldest.started) / 1000)
		if n == 1 then
			local label = oldest.label .. (oldest.kind == "export" and " export" or "")
			return string.format("%s %s %s", ICON[oldest.kind] or ICON.query, label, elapsed)
		end
		return string.format("%s %d running · %s", ICON.query, n, elapsed)
	end
	if last then
		local label = last.label .. (last.kind == "export" and " export" or "")
		local what = last.state == "ok" and "" or (last.state .. " ")
		return string.format(
			"%s %s %s%s @%s",
			STATE[last.state] or "?",
			label,
			what,
			duration(last.secs),
			os.date("%H:%M", last.finished_at)
		)
	end
	return ""
end

local COLORS = { running = "roninYellow", ok = "springGreen", failed = "samuraiRed", cancelled = "samuraiRed" }

function M.color()
	local ok, colors = pcall(require, "kanagawa.colors")
	if not ok then
		return nil
	end
	local key = next(runs) ~= nil and "running" or (last and last.state) or "running"
	return { fg = colors.setup().palette[COLORS[key]] }
end

-- -----------------------------------------------------------------------------
-- dadbod hooks
-- -----------------------------------------------------------------------------

local group = vim.api.nvim_create_augroup("dbstatus", { clear = true })

vim.api.nvim_create_autocmd("User", {
	group = group,
	pattern = "*/DBExecutePre",
	callback = function(ev)
		local out = ev.match:gsub("/DBExecutePre$", "")
		local ok, name = pcall(function()
			return require("custom.dbwinbar").connection_name(vim.api.nvim_get_current_buf())
		end)
		M.start(ok and name or nil, "query", "db:" .. out)
	end,
})

vim.api.nvim_create_autocmd("User", {
	group = group,
	pattern = "*/DBExecutePost",
	callback = function(ev)
		local out = ev.match:gsub("/DBExecutePost$", "")
		local buf = vim.fn.bufnr(out)
		local q = buf > 0 and vim.fn.getbufvar(buf, "db", {}) or {}
		if type(q) ~= "table" then
			q = {}
		end
		local state = (q.canceled and q.canceled ~= 0) and "cancelled"
			or ((q.exit_status or 0) == 0 and "ok" or "failed")
		M.finish("db:" .. out, state, tonumber(q.runtime))
	end,
})

vim.api.nvim_create_user_command(
	"DBStatusClear",
	M.clear,
	{ desc = "Clear the last DB query result from the statusline" }
)

return M
