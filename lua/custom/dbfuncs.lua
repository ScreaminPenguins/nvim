-- =============================================================================
-- custom/dbfuncs.lua
-- =============================================================================
-- blink.cmp source: built-in (and user-defined) SQL functions for the server a
-- dadbod query buffer is connected to (b:db), with their argument lists as
-- snippet placeholders — typing `date_su` offers `date_sub(date, INTERVAL expr
-- unit)` and <Tab> walks the arguments.
--
-- The list comes from the server's own catalog, so it matches its version:
--   MySQL     mysql.help_topic (the tables behind HELP; the Syntax: block
--             gives the argument forms, the rest is the documentation)
--   Postgres  pg_proc (pg_get_function_arguments / _result, obj_description),
--             minus type I/O, operator and internal-only functions, plus the
--             few that are SQL syntax (COALESCE, NULLIF, GREATEST, LEAST, ...)
-- BigQuery buffers are covered by bqls; other types get nothing from here.
--
-- Fetched in the background on first completion for a server and cached on
-- disk per server (Postgres: per database, which has its own functions) in
-- stdpath("cache")/dbfuncs/. Refetched after MAX_AGE_DAYS, or with
-- :DBFunctionsRefresh in a query buffer.
--
-- Inserted names follow the case you typed: `date_su` → date_sub(…),
-- `DATE_SU` → DATE_SUB(…).
-- =============================================================================

local M = {}

local DIR = vim.fn.stdpath("cache") .. "/dbfuncs"
local MAX_AGE_DAYS = 30
local TIMEOUT_MS = 60000

local catalogs = {} -- server key -> { items = {...}, fetched = epoch }
local pending = {} -- server key -> true while a fetch runs

-- -----------------------------------------------------------------------------
-- Which server a buffer talks to
-- -----------------------------------------------------------------------------

local KINDS = { mysql = "mysql", mariadb = "mysql", postgresql = "postgres", postgres = "postgres" }

--- kind, server key for a b:db URL; nil when this source does not apply. The
--- key has no credentials: scheme://host:port (Postgres: plus /database).
local function server_of(url)
	if type(url) ~= "string" then
		return nil
	end
	local scheme, rest = url:match("^([%w+.-]+)://(.*)$")
	local kind = scheme and KINDS[scheme]
	if not kind then
		return nil
	end
	rest = rest:gsub("[?#].*$", "")
	local authority, path = rest:match("^([^/]*)(.*)$")
	authority = authority:gsub("^.*@", "")
	local key = kind .. "://" .. authority
	if kind == "postgres" then
		key = key .. (path:match("^/[^/]*") or "")
	end
	return kind, key
end

-- -----------------------------------------------------------------------------
-- Catalog queries
-- -----------------------------------------------------------------------------

local MYSQL_SQL = [[
SELECT c.name, t.name, t.description
FROM mysql.help_topic t JOIN mysql.help_category c USING (help_category_id)
WHERE (c.name LIKE '%Functions%' OR c.name LIKE '%Operators%')
  AND c.name <> 'Internal Functions'
ORDER BY t.name]]

local PG_SQL = [[
SELECT n.nspname, p.proname, pg_get_function_arguments(p.oid), pg_get_function_result(p.oid),
       p.prokind, regexp_replace(coalesce(obj_description(p.oid, 'pg_proc'), ''), '\s+', ' ', 'g')
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prokind IN ('f', 'a', 'w')
  AND n.nspname <> 'information_schema'
  AND n.nspname NOT LIKE 'pg\_toast%' AND n.nspname NOT LIKE 'pg\_temp%'
  AND p.prorettype::regtype::text NOT IN ('internal', 'cstring', 'trigger', 'event_trigger',
      'language_handler', 'fdw_handler', 'index_am_handler', 'table_am_handler', 'tsm_handler')
  AND NOT p.proargtypes::oid[] && ARRAY['internal'::regtype::oid, 'cstring'::regtype::oid]
  AND coalesce(obj_description(p.oid, 'pg_proc'), '') NOT LIKE 'implementation of %'
ORDER BY p.proname]]

-- Postgres parses these as syntax, so pg_proc doesn't list them.
local PG_SYNTAX = {
	{ "coalesce", "value, value, ...", { "value", "value" }, "Returns the first non-NULL argument." },
	{ "nullif", "value1, value2", { "value1", "value2" }, "NULL if value1 = value2, else value1." },
	{ "greatest", "value, value, ...", { "value", "value" }, "Largest argument, ignoring NULLs." },
	{ "least", "value, value, ...", { "value", "value" }, "Smallest argument, ignoring NULLs." },
	{ "cast", "value AS type", { "value AS type" }, "Convert value to type." },
	{
		"extract",
		"field FROM source",
		{ "field FROM source" },
		"Subfield (year, month, epoch, ...) of a date/time or interval, as numeric.",
	},
}

--- Split on commas outside (), [] and quotes.
local function split_args(s)
	local out, depth, cur, quote = {}, 0, {}, nil
	for ch in s:gmatch(".") do
		if quote then
			quote = ch ~= quote and quote or nil
		elseif ch == "'" or ch == '"' then
			quote = ch
		elseif ch == "(" or ch == "[" then
			depth = depth + 1
		elseif ch == ")" or ch == "]" then
			depth = depth - 1
		elseif ch == "," and depth == 0 then
			table.insert(out, vim.trim(table.concat(cur)))
			cur = {}
			goto continue
		end
		table.insert(cur, ch)
		::continue::
	end
	table.insert(out, vim.trim(table.concat(cur)))
	return vim.tbl_filter(function(a)
		return a ~= ""
	end, out)
end

--- Required arguments of a MySQL syntax form: optional [ … ] parts and
--- trailing "..." repetition dropped.
local function mysql_required(args)
	local s = args:gsub("%b[]", ""):gsub("%.%.%.", "")
	return split_args(s)
end

--- Required arguments of a pg_get_function_arguments() string: OUT params
--- and those with DEFAULT dropped.
local function pg_required(args)
	local out = {}
	for _, a in ipairs(split_args(args)) do
		if not a:match("^OUT ") and not a:match(" DEFAULT ") then
			table.insert(out, a)
		end
	end
	return out
end

local function unescape_mysql(s)
	return (s:gsub("\\(.)", { n = "\n", t = "\t", ["0"] = "", ["\\"] = "\\" }))
end

--- MySQL topic rows -> items. One item per syntax form, so overloads
--- (SUBSTRING(str,pos) / SUBSTRING(str,pos,len)) can be picked directly.
local function parse_mysql(out)
	local items, seen = {}, {}
	for line in out:gmatch("[^\n]+") do
		local category, _, desc = unpack(vim.split(line, "\t", { plain = true }))
		desc = desc and unescape_mysql(desc) or ""
		local body = desc:match("^Syntax:\n(.*)$")
		if body then
			local forms, rest = {}, {}
			local in_syntax = true
			for l in (body .. "\n"):gmatch("(.-)\n") do
				if in_syntax and l == "" then
					-- blank lines between forms (CONVERT) stay in the block
				elseif in_syntax and l:match("^%u[%u%d_]*%(") then
					for name, args in l:gmatch("(%u[%u%d_]*)(%b())") do
						table.insert(forms, { name = name, args = args:sub(2, -2) })
					end
				else
					in_syntax = false
					table.insert(rest, l)
				end
			end
			local syntax = table.concat(
				vim.tbl_map(function(f)
					return f.name .. "(" .. f.args .. ")"
				end, forms),
				"\n"
			)
			local doc = "```sql\n" .. syntax .. "\n```\n\n" .. vim.trim(table.concat(rest, "\n"))
			for _, f in ipairs(forms) do
				local id = f.name .. "(" .. f.args .. ")"
				if not seen[id] then
					seen[id] = true
					table.insert(items, {
						name = f.name,
						args = f.args,
						required = mysql_required(f.args),
						group = category,
						doc = doc,
					})
				end
			end
		end
	end
	return items
end

local PG_KIND = { a = "aggregate", w = "window" }

local function parse_pg(out)
	local items, seen = {}, {}
	for _, f in ipairs(PG_SYNTAX) do
		table.insert(items, {
			name = f[1],
			args = f[2],
			required = f[3],
			group = "SQL syntax",
			doc = "```sql\n" .. f[1] .. "(" .. f[2] .. ")\n```\n\n" .. f[4],
		})
	end
	for line in out:gmatch("[^\n]+") do
		local schema, name, args, result, prokind, comment = unpack(vim.split(line, "\t", { plain = true }))
		if name and args then
			local id = schema .. "." .. name .. "(" .. args .. ")"
			if not seen[id] then
				seen[id] = true
				local where = schema == "pg_catalog" and "" or (schema .. ".")
				local group = PG_KIND[prokind] or "function"
				table.insert(items, {
					name = name,
					args = args,
					required = pg_required(args),
					group = schema == "pg_catalog" and group or (schema .. " " .. group),
					doc = "```sql\n"
						.. where
						.. name
						.. "("
						.. args
						.. ") → "
						.. (result or "")
						.. "\n```"
						.. ((comment and comment ~= "") and ("\n\n" .. comment) or ""),
				})
			end
		end
	end
	return items
end

local function command_for(kind, url)
	if kind == "mysql" then
		return vim.list_extend(vim.fn["db#adapter#mysql#interactive"](url), { "-B", "-N", "-e", MYSQL_SQL }),
			parse_mysql
	end
	return vim.fn["db#adapter#postgresql#interactive"](url, { "-X", "-q", "-A", "-t", "-F", "\t", "-c", PG_SQL }),
		parse_pg
end

-- -----------------------------------------------------------------------------
-- Disk cache
-- -----------------------------------------------------------------------------

local function cache_path(key)
	return DIR
		.. "/"
		.. key:gsub("[^%w%-_.]", function(c)
			return string.format("%%%02X", string.byte(c))
		end)
		.. ".json"
end

local function read_cache(key)
	local f = io.open(cache_path(key), "r")
	if not f then
		return nil
	end
	local ok, data = pcall(vim.json.decode, f:read("*a"))
	f:close()
	return ok and type(data) == "table" and type(data.items) == "table" and data or nil
end

local function write_cache(key, data)
	vim.fn.mkdir(DIR, "p", tonumber("700", 8))
	local path = cache_path(key)
	local tmp = path .. ".tmp"
	vim.fn.writefile({ vim.json.encode(data) }, tmp)
	vim.uv.fs_chmod(tmp, tonumber("600", 8))
	vim.uv.fs_rename(tmp, path)
end

--- Fetch a server's catalog in the background; `notify` reports the result.
local function fetch(kind, key, url, notify)
	if pending[key] then
		return
	end
	local ok, cmd, parse = pcall(command_for, kind, url)
	if not ok then
		return
	end
	pending[key] = true
	vim.system(cmd, { text = true, timeout = TIMEOUT_MS }, function(res)
		vim.schedule(function()
			pending[key] = nil
			if res.code ~= 0 or res.signal ~= 0 then
				-- Only the first stderr line: never echo the command (it has the URL).
				local msg = vim.trim((res.stderr or ""):gsub("mysql: %[Warning%][^\n]*\n?", ""):match("[^\n]*") or "")
				if notify then
					vim.notify("dbfuncs: " .. (msg ~= "" and msg or "fetch failed"), vim.log.levels.WARN)
				end
				-- Remember the failure for this session so completion doesn't retry per keystroke.
				catalogs[key] = catalogs[key] or { items = {}, fetched = os.time() }
				return
			end
			local items = parse(res.stdout or "")
			local data = { items = items, fetched = os.time() }
			catalogs[key] = data
			write_cache(key, data)
			if notify then
				vim.notify(string.format("dbfuncs: %d functions for %s", #items, key))
			end
		end)
	end)
end

--- The catalog for a buffer's server: memory, then disk, else start a fetch.
local function catalog(kind, key, url)
	local data = catalogs[key]
	if not data then
		data = read_cache(key)
		catalogs[key] = data
	end
	if not data or os.time() - data.fetched > MAX_AGE_DAYS * 86400 then
		fetch(kind, key, url, false)
	end
	return data
end

-- -----------------------------------------------------------------------------
-- Completion items
-- -----------------------------------------------------------------------------

local function snippet_escape(s)
	return (s:gsub("[%$}\\]", "\\%0"))
end

local Kind = vim.lsp.protocol.CompletionItemKind
local Format = vim.lsp.protocol.InsertTextFormat

local item_cache = {} -- key .. case -> items (rebuilt when the catalog changes)

local function to_items(key, data, upper)
	local ck = key .. (upper and ":U" or ":l")
	local hit = item_cache[ck]
	if hit and hit.data == data then
		return hit.items
	end
	local items = {}
	for _, f in ipairs(data.items) do
		local name = upper and f.name:upper() or f.name:lower()
		local placeholders = {}
		for i, a in ipairs(f.required) do
			table.insert(placeholders, "${" .. i .. ":" .. snippet_escape(a) .. "}")
		end
		table.insert(items, {
			label = name,
			filterText = name,
			labelDetails = { detail = "(" .. f.args .. ")", description = f.group },
			kind = Kind.Function,
			insertTextFormat = Format.Snippet,
			insertText = snippet_escape(name)
				.. "("
				.. (#placeholders > 0 and table.concat(placeholders, ", ") or "$1")
				.. ")$0",
			documentation = { kind = "markdown", value = f.doc },
		})
	end
	item_cache[ck] = { data = data, items = items }
	return items
end

-- -----------------------------------------------------------------------------
-- blink.cmp source
-- -----------------------------------------------------------------------------

function M.new()
	return setmetatable({}, { __index = M })
end

function M:enabled()
	return server_of(vim.b.db) ~= nil
end

function M:get_completions(ctx, callback)
	local url = vim.b[ctx.bufnr].db
	local kind, key = server_of(url)
	local data = kind and catalog(kind, key, url)
	if not data then
		-- Still fetching: ask again on the next keystroke.
		callback({ items = {}, is_incomplete_forward = true, is_incomplete_backward = true })
		return
	end
	local typed = ctx.line:sub(ctx.bounds.start_col, ctx.bounds.start_col + ctx.bounds.length - 1)
	local upper = typed:match("%u") ~= nil and typed:match("%l") == nil
	callback({
		items = to_items(key, data, upper),
		is_incomplete_forward = false,
		is_incomplete_backward = false,
	})
end

vim.api.nvim_create_user_command("DBFunctionsRefresh", function()
	local url = vim.b.db
	local kind, key = server_of(url)
	if not kind then
		return vim.notify("dbfuncs: not a MySQL/Postgres query buffer", vim.log.levels.WARN)
	end
	fetch(kind, key, url, true)
end, { desc = "Refetch the SQL function list for this buffer's server" })

return M
