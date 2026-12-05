-- Asks before dadbod-ui runs SQL that writes, and wires connections, tunnels and keychain passwords.
local M = {}

local DANGER = { "delete", "drop", "truncate" }
local CHANGE = { "update", "insert", "merge", "alter", "create", "grant", "revoke", "copy", "vacuum", "reindex" }

-- Connection list lives outside the config repo because it names hosts and users.
M.connections_file = vim.fn.stdpath("data") .. "/db_connections.lua"

local function has_word(stmt, word)
    return stmt:find("%f[%w_]" .. word .. "%f[^%w_]") ~= nil
end

local function strip(sql)
    sql = sql:lower()
    sql = sql:gsub("/%*.-%*/", " ")
    sql = sql:gsub("%-%-[^\n]*", " ")
    sql = sql:gsub("%$(%w*)%$.-%$%1%$", "''")
    sql = sql:gsub("'[^']*'", "''")
    sql = sql:gsub('"[^"]*"', '""')
    -- Row locks are reads, not writes.
    sql = sql:gsub("%f[%w_]for%s+no%s+key%s+update%f[^%w_]", " ")
    sql = sql:gsub("%f[%w_]for%s+update%f[^%w_]", " ")
    return sql
end

-- Returns one line per statement that changes data or schema.
function M.scan(sql)
    local findings = {}
    for raw in (strip(sql) .. ";"):gmatch("([^;]*);") do
        local stmt = raw:gsub("%s+", " "):gsub("^ ", "")
        local hit, danger = nil, false
        for _, w in ipairs(DANGER) do
            if has_word(stmt, w) then
                hit, danger = w, true
                break
            end
        end
        if not hit then
            for _, w in ipairs(CHANGE) do
                if has_word(stmt, w) then
                    hit = w
                    break
                end
            end
        end
        if hit then
            local line = (danger and "DANGER " or "CHANGE ") .. stmt:sub(1, 90)
            if (stmt:find("^delete") or stmt:find("^update")) and not has_word(stmt, "where") then
                line = line .. "   <- no WHERE, hits every row"
            end
            findings[#findings + 1] = line
        end
    end
    return findings
end

local function load_connections()
    local ok, list = pcall(dofile, M.connections_file)
    if not ok then
        vim.notify("db_guard: cannot load " .. M.connections_file .. ": " .. tostring(list), vim.log.levels.WARN)
        return {}
    end
    return list
end

-- Finds the policy for a DBUI buffer by the longest connection name its key starts with.
local function policy_for(key)
    local best
    for _, c in ipairs(M.connections or {}) do
        if key and key:sub(1, #c.name) == c.name and (not best or #c.name > #best.name) then
            best = c
        end
    end
    return best or {}
end

local function ask(conn_name, findings, word)
    local msg = "Connection: " .. conn_name .. "\n\n" .. table.concat(findings, "\n")
    if word then
        local typed = vim.fn.input(msg .. "\n\nType '" .. word .. "' to run it: ")
        return typed == word
    end
    return vim.fn.confirm(msg .. "\n\nRun it?", "&No\n&Yes", 1, "Warning") == 2
end

function M.execute(visual)
    local key = vim.b.dbui_db_key_name
    if not key then
        return vim.notify("Not a DBUI query buffer", vim.log.levels.WARN)
    end
    local lines
    if visual then
        lines = vim.fn.getregion(vim.fn.getpos("'<"), vim.fn.getpos("'>"), { type = vim.fn.visualmode() })
    else
        lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    end
    local findings = M.scan(table.concat(lines, "\n"))
    if #findings > 0 then
        local policy = policy_for(key)
        if not ask(policy.name or key, findings, policy.confirm) then
            return vim.notify("Query not run", vim.log.levels.WARN)
        end
    end
    vim.cmd("normal " .. (visual and "gv" or "") .. vim.keycode("<Plug>(DBUI_ExecuteQuery)"))
end

-- A new-query buffer gets DBUI's named save; an already saved query is just written.
function M.save_query()
    vim.cmd("stopinsert")
    if vim.fn.maparg("<Plug>(DBUI_SaveQuery)", "n") ~= "" then
        vim.cmd("normal " .. vim.keycode("<Plug>(DBUI_SaveQuery)"))
    else
        vim.cmd("write")
    end
end

function M.map_buffer(buf)
    local o = { buffer = buf, silent = true }
    vim.keymap.set("n", "<leader>S", function()
        M.execute(false)
    end, vim.tbl_extend("force", o, { desc = "Execute query (guarded)" }))
    vim.keymap.set(
        "x",
        "<leader>S",
        ":<C-u>lua require('db_guard').execute(true)<CR>",
        vim.tbl_extend("force", o, { desc = "Execute selection (guarded)" })
    )
    -- Ghostty sends F5 for Cmd+R; <D-r> covers GUI Neovim.
    for _, lhs in ipairs({ "<F5>", "<D-r>" }) do
        vim.keymap.set("n", lhs, function()
            M.execute(false)
        end, vim.tbl_extend("force", o, { desc = "Execute query (guarded)" }))
        vim.keymap.set(
            "x",
            lhs,
            ":<C-u>lua require('db_guard').execute(true)<CR>",
            vim.tbl_extend("force", o, { desc = "Execute selection (guarded)" })
        )
    end
    vim.keymap.set({ "n", "i", "x" }, "<F6>", function()
        M.save_query()
    end, vim.tbl_extend("force", o, { desc = "Save query" }))
    vim.keymap.set("n", "<leader>W", "<Plug>(DBUI_SaveQuery)", vim.tbl_extend("force", o, { desc = "Save query" }))
    vim.keymap.set(
        "n",
        "<leader>E",
        "<Plug>(DBUI_EditBindParameters)",
        vim.tbl_extend("force", o, { desc = "Edit bind parameters" })
    )
end

local function keychain(service)
    local out = vim.fn.system({ "security", "find-generic-password", "-s", service, "-w" })
    if vim.v.shell_error ~= 0 then
        vim.notify("db_guard: no keychain item '" .. service .. "'", vim.log.levels.WARN)
        return ""
    end
    return (
        out:gsub("%s+$", ""):gsub("[^%w%-%._~]", function(ch)
            return string.format("%%%02X", ch:byte())
        end)
    )
end

local function port_open(port)
    return vim.system({ "nc", "-z", "-G", "1", "127.0.0.1", tostring(port) }):wait().code == 0
end

-- Tunnels live as long as this Neovim; a port another Neovim already forwards is reused.
local function start_tunnel(c)
    local t = c.tunnel
    if port_open(t.port) then
        return
    end
    local cmd = { "ssh", "-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes" }
    if t.key then
        vim.list_extend(cmd, { "-i", vim.fn.expand(t.key) })
    end
    vim.list_extend(cmd, { "-L", t.port .. ":" .. t.target, t.host })
    vim.system(cmd, { text = true }, function(res)
        if res.code ~= 0 and res.signal == 0 then
            vim.schedule(function()
                vim.notify("Tunnel for " .. c.name .. " failed: " .. (res.stderr or ""), vim.log.levels.ERROR)
            end)
        end
    end)
end

function M.setup()
    -- Only dadbod's psql uses this rc; terminal psql keeps ~/.psqlrc.
    vim.env.PSQLRC = vim.fn.stdpath("config") .. "/psqlrc"
    M.connections = load_connections()
    local dbs = {}
    for _, c in ipairs(M.connections) do
        local url = c.url
        if c.secret then
            url = url:gsub("{password}", keychain(c.secret))
        end
        dbs[#dbs + 1] = { name = c.name, url = url }
        if c.tunnel then
            start_tunnel(c)
        end
    end
    vim.g.dbs = dbs
end

return M
