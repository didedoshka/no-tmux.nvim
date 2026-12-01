-- Per-project server support: SSH_AUTH_SOCK pinning, :Restart with layout,
-- and hopping the UI between servers (:Connect / :FzfConnect).
local M = {}

local function servers_dir()
    return vim.fs.joinpath(vim.fn.stdpath("cache"), "no-tmux")
end

local function project_label(socket)
    local prefix = socket:match("^(.*)%.sock$")
    local file = prefix and io.open(prefix .. ".project", "rb")
    if not file then
        return nil
    end
    local label = file:read("*a")
    file:close()
    return label ~= "" and label or nil
end

local function other_servers()
    local servers = {}
    for name in vim.fs.dir(servers_dir()) do
        local path = vim.fs.joinpath(servers_dir(), name)
        if path ~= vim.v.servername then
            local label = project_label(path)
            if label then
                table.insert(servers, { path = path, label = label })
            end
        end
    end
    return servers
end

local function find_socket(label)
    for _, server in ipairs(other_servers()) do
        if server.label == label then
            return server.path
        end
    end
end

-- nil when this instance's socket does not live in the servers dir (a server
-- started outside `nt` has no label to pin)
local function current_label()
    local name = vim.v.servername or ""
    if vim.fs.dirname(name) ~= servers_dir() then
        return nil
    end
    return project_label(name)
end

-- true only in a server `nt` started, which is the one place where quitting is
-- the wrong reflex (habit.lua) -- a throwaway `nvim file.txt` is not one
function M.is_nt_server()
    return current_label() ~= nil
end

local function set_server_priority()
    local pid = vim.fn.getpid()
    -- Arm reset-on-fork before raising the editor's priority. A replacement server
    -- starts at nice 0 just like any other child and sets its own priority here.
    local ok, output = pcall(vim.fn.system, { "chrt", "--other", "--reset-on-fork", "--pid", "0", tostring(pid) })
    if not ok or vim.v.shell_error ~= 0 then
        vim.notify("no-tmux: cannot set reset-on-fork: " .. vim.trim(output), vim.log.levels.WARN)
        return
    end
    local _, err = vim.uv.os_setpriority(pid, -10)
    if err then
        vim.notify("no-tmux: cannot set server niceness to -10: " .. err, vim.log.levels.WARN)
    end
end

-- One UI per server (tmux attach -d): detach whatever is attached to the
-- target before swinging ours there -- nvim sizes the shared grid to the
-- smallest attached UI, so a stale client clamps every later one. The
-- detached client exits 0 like :detach (measured live).
-- Through an external client process with a timeout, never a blocking
-- rpcrequest from this server: a target wedged mid-command (half-typed
-- count, hit-enter prompt) queues RPC without serving it, and the
-- synchronous version froze this server and every UI on it until the
-- target got a key (measured live, 2026-08-17). On timeout the hop
-- proceeds anyway -- a clamped grid beats a freeze.
local DETACH_EXPR = [[luaeval("(function() for _, ui in ipairs(vim.api.nvim_list_uis()) do vim.fn.chanclose(ui.chan) end return 0 end)()")]]
local function detach_uis(path, then_cb)
    local started = pcall(vim.system,
        { "nvim", "-u", "NONE", "--server", path, "--remote-expr", DETACH_EXPR },
        { timeout = 1000 },
        function()
            vim.schedule(then_cb)
        end)
    if not started then
        then_cb()
    end
end

local function hop(path)
    detach_uis(path, function()
        vim.cmd("connect " .. vim.fn.fnameescape(path))
    end)
end

-- poll cond every 100ms until it holds (-> ok) or tries run out (-> fail);
-- cond runs on the uv thread, so libuv only in there
local function poll(tries, cond, ok, fail)
    local timer = assert(vim.uv.new_timer())
    timer:start(100, 100, function()
        if cond() then
            timer:close()
            vim.schedule(ok)
        else
            tries = tries - 1
            if tries <= 0 then
                timer:close()
                vim.schedule(fail)
            end
        end
    end)
end

local function start_and_hop(label)
    if vim.fn.isdirectory(label) == 0 then
        vim.notify(label .. ": directory gone, cannot start", vim.log.levels.WARN)
        return
    end
    local launcher = vim.api.nvim_get_runtime_file("bin/nt-server", false)[1]
    vim.notify("starting server for " .. label)
    vim.system({ launcher, label }, { text = true }, function(result)
        vim.schedule(function()
            if result.code == 0 then
                hop(vim.trim(result.stdout))
            else
                vim.notify(vim.trim(result.stderr), vim.log.levels.WARN)
            end
        end)
    end)
end

-- Sent over RPC to the server being restarted. Self-contained on purpose:
-- the target is still running whatever plugin version it loaded at startup,
-- so nothing here may call into no-tmux on that side.
local SAVE_AND_DESCRIBE = [[
    local file = ...
    local saved = vim.o.sessionoptions
    vim.opt.sessionoptions:remove("terminal")
    vim.cmd("mksession! " .. vim.fn.fnameescape(file))
    vim.o.sessionoptions = saved
    return { argv = vim.v.argv, cwd = vim.fn.getcwd() }
]]

-- Restart a server this UI is not attached to. :restart itself is out: with
-- no UI to handle the "restart" event it leaves a dangling server process
-- (:h :restart). So by hand, the way `nt` would: save its session over RPC,
-- :qall it (quitguard may refuse -- then it is skipped), respawn its own
-- argv in its own cwd, and source the session back. done(nil) on success,
-- done(reason) otherwise.
function M.restart_other(s, done)
    local connected, chan = pcall(vim.fn.sockconnect, "pipe", s.path, { rpc = true })
    if not connected or chan == 0 then
        return done(s.label .. ": dead socket, skipped")
    end
    local sess = vim.fs.joinpath(vim.fn.stdpath("state"),
        "restart-session-" .. vim.fs.basename(s.path) .. ".vim")
    local saved, info = pcall(vim.rpcrequest, chan, "nvim_exec_lua", SAVE_AND_DESCRIBE, { sess })
    if not saved then
        pcall(vim.fn.chanclose, chan)
        return done(s.label .. ": session save failed, skipped")
    end
    -- notify, not request: on a clean quit the reply channel dies with the server.
    -- g:quitguard_auto keeps the guard non-interactive: a busy target with a UI
    -- attached elsewhere must refuse and be skipped, not pop a prompt over there
    vim.rpcnotify(chan, "nvim_exec_lua",
        [[vim.g.quitguard_auto = 1; pcall(vim.cmd, "qall"); vim.g.quitguard_auto = nil]], {})
    poll(30, function()
        return not vim.uv.fs_stat(s.path)
    end, function()
        -- jobstart sets $NVIM in the job's env, and a respawn that sees it
        -- becomes a flatten guest and dies before its socket appears (the
        -- nt.fish trap, measured live) -- jobstart cannot unset a var, so
        -- strip it with an env(1) wrapper instead
        local cmd = vim.list_extend({ "env", "-u", "NVIM" }, info.argv)
        local spawned, job = pcall(vim.fn.jobstart, cmd, { cwd = info.cwd, detach = true })
        if not spawned or job <= 0 then
            return done(s.label .. ": did not respawn")
        end
        poll(100, function()
            return vim.uv.fs_stat(s.path) ~= nil
        end, function()
            local reachable, chan2 = pcall(vim.fn.sockconnect, "pipe", s.path, { rpc = true })
            if not reachable or chan2 == 0 then
                return done(s.label .. ": respawned but unreachable")
            end
            vim.rpcnotify(chan2, "nvim_command", "source " .. vim.fn.fnameescape(sess))
            pcall(vim.fn.chanclose, chan2)
            done(nil)
        end, function()
            done(s.label .. ": did not come back up")
        end)
    end, function()
        pcall(vim.fn.chanclose, chan)
        done(s.label .. ": still running (quitguard blocking?), skipped")
    end)
end

-- Kill another server, from the picker: ask first, naming what still runs
-- there -- its quitguard's own list, through a client process with a timeout
-- since a wedged server never answers (see detach_uis) -- then :qa! it,
-- which its quitguard logs to killed-jobs.txt. Waits for the socket to go,
-- so the picker's reload no longer lists it. Returns the picker's footer.
local BUSY_EXPR = [[luaeval("require('no-tmux.quitguard').busy()")]]
local function kill(label)
    local path = find_socket(label)
    if not path then
        return label .. ": server is down"
    end
    local lines = { ("kill server %s?"):format(label) }
    local busy = vim.system({ "nvim", "-u", "NONE", "--server", path, "--remote-expr", BUSY_EXPR },
        { text = true, timeout = 1000 }):wait()
    if busy.code == 0 and vim.trim(busy.stdout) ~= "" then
        table.insert(lines, "  running: " .. vim.trim(busy.stdout))
    end
    if not require("no-tmux.quitguard").ask(lines, "kill") then
        return nil
    end
    local connected, chan = pcall(vim.fn.sockconnect, "pipe", path, { rpc = true })
    if not connected or chan == 0 then
        -- nobody listens: a server that died without removing its socket
        vim.uv.fs_unlink(path)
        return "removed the dead socket of " .. label
    end
    -- g:quitguard_auto: a UI attached over there must not get a prompt
    vim.rpcnotify(chan, "nvim_exec_lua", [[vim.g.quitguard_auto = 1; vim.cmd("qall!")]], {})
    local gone = vim.wait(3000, function()
        return not vim.uv.fs_stat(path)
    end, 50)
    pcall(vim.fn.chanclose, chan)
    return gone and ("killed " .. label) or (label .. " did not quit")
end

-- The server list as an fzf-pin source: pins first (chars persisted globally
-- by project label -- sockets churn on restarts, labels do not), then this
-- server and the other live ones. A free char pins the highlighted server;
-- ctrl-x unpins a pin and kills an unpinned server.
M.source = {
    prompt = "servers> ",
    list = function()
        local pins = require("fzf-pin.store").load("servers")
        local servers = other_servers()
        local live = {}
        for _, s in ipairs(servers) do
            live[s.label] = true
        end
        local cur = current_label()
        local chars = vim.tbl_keys(pins)
        table.sort(chars)
        local items, pinned = {}, {}
        for _, c in ipairs(chars) do
            local label = pins[c]
            pinned[label] = true
            local state = label == cur and "  (this)"
                or not live[label] and "  (down)" or ""
            table.insert(items, { label = label .. state, char = c, data = label })
        end
        -- this server too, so a free char can pin it
        if cur and not pinned[cur] then
            table.insert(items, { label = cur .. "  (this)", data = cur })
        end
        for _, s in ipairs(servers) do
            if not pinned[s.label] then
                table.insert(items, { label = s.label, data = s.label })
            end
        end
        return items
    end,
    activate = function(item)
        if item.data == current_label() then
            return
        end
        local path = find_socket(item.data)
        if path then
            hop(path)
        else
            start_and_hop(item.data)
        end
    end,
    -- what pin and unpin return is the picker's footer: the window stays up
    pin = function(char, item)
        if not item then
            return "nothing highlighted to pin"
        end
        if item.char then
            return "already on " .. item.char .. " (ctrl-x it to move)"
        end
        local store = require("fzf-pin.store")
        local pins = store.load("servers")
        pins[char] = item.data
        store.save("servers", pins)
        return ("pinned %s to %s"):format(item.data, char)
    end,
    unpin = function(item)
        if item.char then
            local store = require("fzf-pin.store")
            local pins = store.load("servers")
            pins[item.char] = nil
            store.save("servers", pins)
            return nil
        end
        -- the picker itself runs in this server
        if item.data == current_label() then
            return "this is the server you are in: :qa! kills it"
        end
        return kill(item.data)
    end,
}

function M.setup()
    if vim.fn.has("linux") == 1 and M.is_nt_server() then
        set_server_priority()
    end

    -- nt (fish/nt.fish) repoints ~/.ssh/no-tmux-agent.sock at every ssh login
    -- it runs in; pinning the env to that stable path keeps ssh -A working in
    -- every terminal buffer however old the server is (tmux did this with
    -- set-environment -g). The link is no-tmux's own, so whatever the user
    -- does with SSH_AUTH_SOCK outside the servers is left alone. lstat, not
    -- stat: the link dangles whenever the session that created its
    -- /tmp/ssh-*/agent.* target has ended, and a server started in that
    -- window must still pin -- the next login makes it valid. Only a box
    -- where nt never saw an agent skips the pin.
    local auth_sock = vim.fs.normalize("~/.ssh/no-tmux-agent.sock")
    if vim.uv.fs_lstat(auth_sock) then
        vim.env.SSH_AUTH_SOCK = auth_sock
    end

    -- 'shell' is seeded from $SHELL, inherited from whatever spawned this
    -- server -- and a respawn chain that once passed through a bash
    -- environment (a :terminal running Claude Code, a restart_other jobstart)
    -- leaks bash into every :term from then on. Pin both to fish, the way
    -- tmux's default-shell did; $SHELL too so respawns inherit the fix.
    local fish = vim.fn.exepath("fish")
    if fish ~= "" then
        vim.env.SHELL = fish
        vim.o.shell = fish
    end

    -- :restart with the layout preserved: plain :restart forgets everything,
    -- so save a session first and source it in the new server. Terminal
    -- buffers are kept out of the session -- restoring them would respawn
    -- their jobs, and under the liter model terminals are disposable anyway.
    -- The quit kills them silently (quitguard is exempt on a restart), so
    -- they are listed (quitguard.describe: cwd, commands, screen) and
    -- confirmed first with enter; a UI-less instance never restarts over a
    -- terminal.
    if vim.fn.exists(":restart") == 2 then
        vim.api.nvim_create_user_command("Restart", function()
            local lines, count = {}, 0
            for _, b in ipairs(vim.api.nvim_list_bufs()) do
                if vim.bo[b].buftype == "terminal" and vim.bo[b].filetype ~= "fzf" then
                    count = count + 1
                    vim.list_extend(lines, require("no-tmux.quitguard").describe(b))
                end
            end
            if count > 0 then
                table.insert(lines, 1, ("Restart kills %d terminal(s):"):format(count))
                if not require("no-tmux.quitguard").ask(lines, "restart") then
                    return
                end
            end
            local file = vim.fs.joinpath(vim.fn.stdpath("state"), "restart-session.vim")
            local saved = vim.o.sessionoptions
            vim.opt.sessionoptions:remove("terminal")
            vim.cmd("mksession! " .. vim.fn.fnameescape(file))
            vim.o.sessionoptions = saved
            vim.cmd("restart source " .. vim.fn.fnameescape(file))
        end, {})

        -- :Restart for the whole fleet: the other servers first (in
        -- parallel), this one last -- its restart tears the UI down, so it
        -- must not cut the timers driving the others. If anything was
        -- skipped, this server stays up so the report stays readable.
        vim.api.nvim_create_user_command("RestartAll", function()
            local servers = other_servers()
            if #servers == 0 then
                vim.cmd("Restart")
                return
            end
            local pending, skipped = #servers, {}
            local function done(reason)
                if reason then
                    table.insert(skipped, reason)
                end
                pending = pending - 1
                if pending > 0 then
                    return
                end
                if #skipped == 0 then
                    vim.cmd("Restart")
                    return
                end
                vim.notify("RestartAll:\n" .. table.concat(skipped, "\n")
                    .. "\nthis server kept alive -- :Restart it yourself",
                    vim.log.levels.WARN)
            end
            vim.notify(("RestartAll: restarting %d other servers"):format(#servers))
            for _, s in ipairs(servers) do
                M.restart_other(s, done)
            end
        end, {})
    end

    -- Hop this UI to another project's server (sockets live where `nt` puts
    -- them) -- the tmux switch-client analogue.
    if vim.fn.exists(":connect") == 2 then
        vim.api.nvim_create_user_command("Connect", function()
            local servers = other_servers()
            if #servers == 0 then
                vim.notify("no other servers", vim.log.levels.WARN)
                return
            end
            vim.ui.select(servers, {
                prompt = "connect to server",
                format_item = function(s)
                    return s.label
                end,
            }, function(s)
                if s then
                    hop(s.path)
                end
            end)
        end, {})

        vim.api.nvim_create_user_command("FzfConnect", function()
            if #M.source.list() == 0 then
                vim.notify("no other servers", vim.log.levels.WARN)
                return
            end
            require("fzf-pin").pick(M.source)
        end, {})
    end
end

return M
