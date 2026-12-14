-- Server-readiness indicator for the statusline: rust-analyzer (starting /
-- indexing N% / ready, plus its health) and bacon-ls (clippy running / failed
-- / stale / fresh). Purely event driven (LspProgress, experimental/serverStatus,
-- window/showMessage, TextChanged) - nothing runs at idle. The one exception is
-- "deps resolving" (below), which arms a grace timer and a 120 s ceiling while it is shown.
--
-- rustaceanvim handles experimental/serverStatus itself but keeps no state, so
-- the client's handler is wrapped once on attach. bacon-ls reports each clippy
-- run as $/progress; "stale" means the buffer's text changed after the last
-- finished run started, i.e. the clippy diagnostics on screen predate your
-- edit. Edits are counted with nvim_buf_attach (not b:changedtick, which a
-- write also bumps: every auto-save would have left "stale" up for good). When cargo cannot run at all (broken manifest, cyclic
-- dependency) bacon-ls ends the run normally and only sends an error
-- window/showMessage: that is "failed". "stopped" is a server that exited
-- (rust_restart.lua records it and restarts it).
-- "deps resolving" is shown from the save of a Cargo.toml/Cargo.lock (rust_restart.lua calls
-- deps_begin) until rust-analyzer's workspace load finishes: during that window the new
-- dependency is unknown to both servers and a red "cannot find crate" is transient. It ends
-- at the first quiescent=true report after a busy one, 6 s after the write when rust-analyzer
-- never went busy (nothing to reload), at 120 s, on a restart or when the buffer is wiped.
local M = {}

local DEPS_GRACE_MS, DEPS_TIMEOUT_MS = 6000, 120000
---@type table<string, { buf: integer?, busy: boolean, token: table }>
local deps = {} -- workspace root -> pending resolution

---@type table<integer, { tokens: table<string, table>, last: string?, health: string?, quiescent: boolean?, message: string?, failed: boolean?, begin_ticks: table<integer, integer>?, ticks: table<integer, integer>?, wrapped: boolean? }>
local state = {}

local function st(id)
  state[id] = state[id] or { tokens = {} }
  return state[id]
end

--- buf -> number of text changes seen since the buffer was first attached.
--- Only ever grows: the remembered tick of the last clippy run is compared to
--- it, and a counter that restarted at 0 after `:edit!` (which detaches the
--- buffer) hid "stale" for the next N edits.
---@type table<integer, integer>
local edits = {}
---@type table<integer, boolean>
local counting = {}

local function count_edits(buf)
  if counting[buf] then
    return
  end
  counting[buf] = true
  edits[buf] = edits[buf] or 0
  local function bump()
    edits[buf] = (edits[buf] or 0) + 1
  end
  vim.api.nvim_buf_attach(buf, false, {
    on_lines = bump,
    on_reload = bump,
    on_detach = function()
      counting[buf] = nil
    end,
  })
end

-- rust-analyzer reports progress many times a second while indexing: one redraw per tick of
-- the loop is enough however many events arrived in it.
local redraw_pending = false
local function redraw()
  if redraw_pending then
    return
  end
  redraw_pending = true
  vim.schedule(function()
    redraw_pending = false
    vim.cmd.redrawstatus()
  end)
end

--- Forget the state of clients that no longer exist (it was kept for ever: one table per restart).
local function prune()
  for id in pairs(state) do
    if not vim.lsp.get_client_by_id(id) then
      state[id] = nil
    end
  end
end

--- "Indexing 42%" / "Fetching" for the newest progress item of a client.
local function progress_text(s)
  local p = s.last and s.tokens[s.last]
  if not p then
    return nil
  end
  local text = p.title or p.message or "working"
  if p.percentage then
    text = text .. " " .. p.percentage .. "%"
  end
  return text
end

--- True when the server `name` exited under this buffer (see rust_restart.lua).
local function stopped(bufnr, name)
  local flags = vim.b[bufnr].xyno_rust_stopped
  return flags ~= nil and flags[name] == true
end

local ra_checked = { at = 0, ok = true }
--- Whether a rust-analyzer binary is on PATH (looked up at most once every 5 s: the statusline asks on every redraw).
function M.ra_installed()
  local now = vim.uv.now()
  if now - ra_checked.at > 5000 or ra_checked.at == 0 then
    ra_checked = { at = now, ok = vim.fn.executable("rust-analyzer") == 1 }
  end
  return ra_checked.ok
end

local explained = {} -- root -> "<mtime>|<message>" already reported

--- rust-analyzer says "Failed to load workspaces" and nothing else (rustaceanvim's toast adds "Run
--- :RustLsp logFile"). Ask cargo what is wrong with the manifests and say that: a broken Cargo.toml
--- reads "TOML parse error at line 6", a bad feature "feature `a` includes `nope`". One report per
--- root and state of the manifest. `cargo metadata --no-deps` neither builds nor resolves dependencies,
--- so it needs no network.
---@param root string?
---@param message string? rust-analyzer's own text
function M.explain(root, message)
  if not (root and vim.fn.executable("cargo") == 1) then
    return
  end
  local stat = vim.uv.fs_stat(root .. "/Cargo.toml")
  local key = (stat and stat.mtime.sec or 0) .. "|" .. tostring(message)
  if explained[root] == key then
    return
  end
  explained[root] = key
  require("xyno_rust.cargo").metadata_async(root, function(meta, err)
    if meta then
      local first = vim.split(vim.trim(message or ""), "\n")[1]
      return vim.notify(
        "rust-analyzer could not load the workspace"
          .. (first ~= "" and (": " .. first) or "")
          .. " (cargo reads the manifests fine). :RustLsp logFile has the details.",
        vim.log.levels.WARN,
        { title = "rust-analyzer" }
      )
    end
    local lines = {}
    for _, l in ipairs(vim.split(tostring(err), "\n", { trimempty = true })) do
      l = vim.trim(l)
      if l ~= "" and l ~= "Caused by:" and not l:match("^|") and not l:match("^%d+ |") then
        lines[#lines + 1] = (l:gsub("^error: ", ""):gsub("^%-%-> ", "at "))
      end
      if #lines >= 4 then
        break
      end
    end
    vim.notify(
      "rust-analyzer cannot load this project, cargo says: "
        .. table.concat(lines, " | ")
        .. "\nFix Cargo.toml and save: it reloads by itself.",
      vim.log.levels.ERROR,
      { title = "Cargo.toml" }
    )
  end, { refresh = true })
end

--- Whether the rust-analyzer of `bufnr` says it is still loading (its answers may be incomplete). False when
--- nothing was reported.
function M.ra_loading(bufnr)
  local c = vim.lsp.get_clients({ bufnr = bufnr or 0, name = "rust-analyzer" })[1]
  local s = c and state[c.id]
  return s ~= nil and (s.quiescent == false or progress_text(s) ~= nil)
end

function M.rust_analyzer(bufnr)
  local c = vim.lsp.get_clients({ bufnr = bufnr or 0, name = "rust-analyzer" })[1]
  if not c then
    if stopped(bufnr or 0, "rust-analyzer") then
      return "RA stopped"
    end
    -- no server and no binary to start: nothing else on screen says so after rustaceanvim's one toast
    local b = bufnr or 0
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "rust" and not M.ra_installed() then
      return "RA missing"
    end
    return nil
  end
  local s = st(c.id)
  local busy = progress_text(s)
  if s.quiescent == nil then
    return "RA " .. (busy or "starting")
  elseif not s.quiescent or busy then
    return "RA " .. (busy or "loading")
  elseif s.health == "error" then
    -- a standalone script (rust-script, a lone .rs): no workspace to load is not a failure
    if (s.message or ""):find("Failed to discover workspace", 1, true) then
      return "RA detached"
    end
    return "RA error"
  elseif s.health == "warning" then
    return "RA ready (warn)"
  end
  return "RA ready"
end

--- Whether the last bacon-ls run of client `id` failed (cargo exited with an error).
function M.bacon_failed(id)
  return st(id).failed == true
end

function M.bacon(bufnr)
  local c = vim.lsp.get_clients({ bufnr = bufnr or 0, name = "bacon_ls" })[1]
  if not c then
    return stopped(bufnr or 0, "bacon_ls") and "clippy stopped" or nil
  end
  local s = st(c.id)
  if next(s.tokens) then
    return "clippy running"
  elseif s.failed then
    return "clippy failed"
  end
  local buf = bufnr and bufnr ~= 0 and bufnr or vim.api.nvim_get_current_buf()
  local seen = s.ticks and s.ticks[buf]
  if seen and (edits[buf] or 0) > seen then
    return "clippy stale"
  end
  -- "ok" meant "finished", also with errors on screen: say how many
  local ERROR = vim.diagnostic.severity.ERROR
  local has_ns, ns = pcall(vim.lsp.diagnostic.get_namespace, c.id)
  local errors = has_ns
      and vim.api.nvim_buf_is_valid(buf)
      and vim.diagnostic.count(buf, { namespace = ns, severity = ERROR })[ERROR]
    or 0
  if errors > 0 then
    return ("clippy %dE"):format(errors)
  end
  return "clippy ok"
end

--- Whether some rust-analyzer client that covers `root` is idle (quiescent) right now.
local function ra_idle(root)
  local any = false
  for _, c in ipairs(vim.lsp.get_clients({ name = "rust-analyzer" })) do
    local r = require("xyno_rust.rust_context").canon(c.config and c.config.root_dir)
    if not r or root:sub(1, #r + 1) == r .. "/" or r:sub(1, #root + 1) == root .. "/" or r == root then
      any = true
      if state[c.id] == nil or state[c.id].quiescent ~= true then
        return false
      end
    end
  end
  return any
end

local function stop_timers(d)
  for _, t in ipairs(d and d.timers or {}) do
    if not t:is_closing() then
      t:stop()
      t:close()
    end
  end
end

--- Ends the pending resolution of `root` (all of them without argument) and closes its timers.
function M.deps_clear(root)
  if root then
    root = require("xyno_rust.rust_context").canon(root)
    stop_timers(deps[root])
    deps[root] = nil
  else
    for _, d in pairs(deps) do
      stop_timers(d)
    end
    deps = {}
  end
  redraw()
end

--- A Cargo.toml/Cargo.lock under `root` was saved: show "deps resolving" until
--- rust-analyzer has reloaded the workspace. Never sticks: see the header.
--- (A second save in the same workspace replaces the first one's timers: a burst of saves used to
--- leave two timers per save registered for up to 120 s.)
---@param root string workspace root
---@param buf integer? the manifest buffer (its wipe ends the wait)
function M.deps_begin(root, buf)
  root = require("xyno_rust.rust_context").canon(root) -- one key, one spelling to compare names with
  local token = {}
  local busy = false
  for _, c in ipairs(vim.lsp.get_clients({ name = "rust-analyzer" })) do
    if state[c.id] and state[c.id].quiescent == false then
      busy = true -- already loading: its next quiescent=true is the end
    end
  end
  stop_timers(deps[root])
  local d = { buf = buf, busy = busy, token = token, timers = {} }
  deps[root] = d
  local function alive()
    return deps[root] and deps[root].token == token
  end
  d.timers[1] = vim.defer_fn(function()
    if alive() and not deps[root].busy and (ra_idle(root) or #vim.lsp.get_clients({ name = "rust-analyzer" }) == 0) then
      M.deps_clear(root)
    end
  end, DEPS_GRACE_MS)
  d.timers[2] = vim.defer_fn(function()
    if alive() then
      M.deps_clear(root)
    end
  end, DEPS_TIMEOUT_MS)
  redraw()
end

--- "deps resolving" while a manifest below which `bufnr`'s file lives is being resolved.
function M.deps(bufnr)
  if next(deps) == nil then
    return nil
  end
  local name = require("xyno_rust.rust_context").canon(vim.api.nvim_buf_get_name(bufnr or 0))
  for root in pairs(deps) do
    if name:sub(1, #root + 1) == root .. "/" then
      return "deps resolving"
    end
  end
  return nil
end

--- rust-analyzer reported its status: ends the waits it has finished.
local function deps_status(client, quiescent)
  for root, d in pairs(deps) do
    local r = require("xyno_rust.rust_context").canon(client.config and client.config.root_dir)
    if not r or root:sub(1, #r + 1) == r .. "/" or r:sub(1, #root + 1) == root .. "/" or r == root then
      if quiescent == false then
        d.busy = true
      elseif quiescent == true and d.busy then
        M.deps_clear(root)
      end
    end
  end
end

--- Parts a config adds in front of the server states (e.g. "restricted" for an untrusted workspace).
--- fn(bufnr) -> string ("" for nothing). A failing part is skipped.
local extra = {}
function M.add_part(fn)
  if not vim.tbl_contains(extra, fn) then
    table.insert(extra, fn)
  end
end

--- Combined lualine string ("" hides the component outside Rust buffers). It is statusline syntax: a `%` in it
--- ("Indexing 19%") is doubled, else Neovim rejects the whole line (E539).
function M.component()
  local parts = {}
  for _, f in ipairs(extra) do
    local ok, s = pcall(f, vim.api.nvim_get_current_buf())
    if ok and type(s) == "string" and s ~= "" then
      parts[#parts + 1] = s
    end
  end
  for _, f in ipairs({ M.deps, M.rust_analyzer, M.bacon }) do
    parts[#parts + 1] = f()
  end
  return (table.concat(parts, " | "):gsub("%%", "%%%%"))
end

--- Number of clients with remembered state (for the health check and the specs).
function M._state_size()
  return vim.tbl_count(state)
end

function M.setup()
  local group = vim.api.nvim_create_augroup("xyno_rust_lsp_status", { clear = true })

  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(ev)
      prune() -- a restart leaves the old client's state behind
      local client = vim.lsp.get_client_by_id(ev.data.client_id)
      if not client then
        return
      end
      -- a restarted/attached server is no longer "stopped"
      local flags = vim.b[ev.buf].xyno_rust_stopped
      if flags and flags[client.name] then
        flags[client.name] = nil
        vim.b[ev.buf].xyno_rust_stopped = flags
      end
      if client.name == "bacon_ls" then
        local s = st(client.id)
        s.ticks = s.ticks or {}
        count_edits(ev.buf)
        s.ticks[ev.buf] = s.ticks[ev.buf] or edits[ev.buf]
        if not s.wrapped then
          s.wrapped = true
          local orig = client.handlers["window/showMessage"] or vim.lsp.handlers["window/showMessage"]
          client.handlers["window/showMessage"] = function(err, result, ctx, config)
            -- type 1 = Error: "cargo exited with exit status: 101: ..."
            if result and result.type == vim.lsp.protocol.MessageType.Error then
              s.failed = true
              redraw()
            end
            if orig then
              return orig(err, result, ctx, config)
            end
          end
        end
      elseif client.name == "rust-analyzer" and not st(client.id).wrapped then
        local s = st(client.id)
        s.wrapped = true
        local orig = client.handlers["experimental/serverStatus"] or vim.lsp.handlers["experimental/serverStatus"]
        client.handlers["experimental/serverStatus"] = function(err, result, ctx, config)
          if result then
            s.health, s.quiescent, s.message = result.health, result.quiescent, result.message
            deps_status(client, result.quiescent)
            if
              result.health == "error"
              and result.quiescent
              and not (result.message or ""):find("Failed to discover workspace", 1, true)
            then
              vim.schedule(function()
                M.explain(client.root_dir or (client.config or {}).root_dir, result.message)
              end)
            end
            redraw()
          end
          if orig then
            return orig(err, result, ctx, config)
          end
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function()
      vim.schedule(prune) -- the client is dropped from the list a tick after the detach
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      edits[ev.buf] = nil
      for root, d in pairs(deps) do
        if d.buf == ev.buf then
          M.deps_clear(root)
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("LspProgress", {
    group = group,
    callback = function(ev)
      local client = vim.lsp.get_client_by_id(ev.data.client_id)
      if not (client and (client.name == "rust-analyzer" or client.name == "bacon_ls")) then
        return
      end
      local s = st(client.id)
      local token, v = tostring(ev.data.params.token), ev.data.params.value
      if v.kind == "end" then
        s.tokens[token] = nil
        if s.last == token then
          s.last = next(s.tokens)
        end
        -- the finished run saw every buffer as of its begin
        if client.name == "bacon_ls" and not next(s.tokens) and s.begin_ticks then
          s.ticks = s.begin_ticks
        end
      else
        if v.kind == "begin" and client.name == "bacon_ls" then
          s.failed = false
          s.begin_ticks = {}
          for b in pairs(client.attached_buffers) do
            s.begin_ticks[b] = edits[b] or 0
          end
        end
        local p = s.tokens[token] or {}
        p.title = v.title or p.title
        p.message = v.message or p.message
        p.percentage = v.percentage or p.percentage
        s.tokens[token] = p
        s.last = token
      end
      redraw()
    end,
  })

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    callback = function(ev)
      -- "stale" is derived from the edit counter when drawn
      if #vim.lsp.get_clients({ bufnr = ev.buf, name = "bacon_ls" }) > 0 then
        redraw()
      end
    end,
  })
end

return M
