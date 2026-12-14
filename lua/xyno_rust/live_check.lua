-- Clippy as you type AND at once on save (bacon-ls, live mode).
--
-- bacon-ls has one quiet period (cargo.updateOnInsertDebounceMillis) for every change and nothing that
-- ends it: a save inside it only restores a link, so the diagnostics of the saved text still wait the whole
-- period. Here the period is kept on the editor's side instead (the server is configured with 0): the
-- newest text of each file is held until the typing stops, and a save sends it immediately. The same
-- number of cargo runs as before, in the same shadow workspace with the same warm target directory.
--
-- protect(client, ms) wraps client.notify, the one place every change and save goes through (Neovim's own
-- change tracking and BufWritePost handler, and auto-save's didSave).
local uri_of = require("xyno_rust.uri")
local check = require("xyno_rust.check_state")

local M = {}

local function buffer_of(uri)
  local ok, path = pcall(uri_of.to_fname, uri)
  return ok and check.buffer_of(path) or nil
end

local function stop_timer(state)
  state.seq = state.seq + 1
  if state.timer and not state.timer:is_closing() then
    state.timer:stop()
    state.timer:close()
  end
  state.timer = nil
end

local function drop(client, state, uri)
  local p = state.pending[uri]
  state.pending[uri] = nil
  state.order = vim.tbl_filter(function(u)
    return u ~= uri
  end, state.order)
  local buf = p and p.buf or buffer_of(uri)
  if buf then
    check.forget(client.id, buf)
  end
  state.saved[uri] = nil
  if #state.order == 0 then
    stop_timer(state)
  end
end

--- Send every held change of `client` now (nothing held: nothing to do). Returns the uris sent.
---@param client vim.lsp.Client
function M.flush(client)
  local state = rawget(client, "_xynoLive")
  if not state then
    return {}
  end
  stop_timer(state)
  local order, pending = state.order, state.pending
  state.order, state.pending = {}, {}
  if client:is_stopped() then
    return {}
  end
  for _, uri in ipairs(order) do
    local p = pending[uri]
    state.send(client, "textDocument/didChange", p.params, p.bufnr)
    if p.buf then
      check.sent(client.id, p.buf, p.gen)
    end
  end
  return order
end

--- Whether a change of buffer `buf` is still being held for `client`.
function M.held(client, buf)
  local state = rawget(client, "_xynoLive")
  for _, p in pairs(state and state.pending or {}) do
    if p.buf == buf then
      return true
    end
  end
  return false
end

local function hold(client, state, params, bufnr)
  local uri = params.textDocument.uri
  local buf = buffer_of(uri)
  if not state.pending[uri] then
    state.order[#state.order + 1] = uri
  end
  -- full-text sync: the newest change replaces the older one
  state.pending[uri] = { params = params, bufnr = bufnr, buf = buf, gen = buf and check.generation(buf) }
  if buf then
    check.holding(client.id, buf)
  end
  stop_timer(state)
  if state.ms <= 0 then
    return M.flush(client)
  end
  local seq = state.seq
  state.timer = assert(vim.uv.new_timer())
  state.timer:start(state.ms, 0, function()
    vim.schedule(function()
      -- a later change or flush made this expiry obsolete
      if seq == state.seq then
        M.flush(client)
      end
    end)
  end)
end

--- A successful check run ended. A file whose text was sent because of a save is handed back to the
--- on-disk version in the server's shadow (another didSave): only now, when no run is reading it.
local function run_done(client, state)
  if next(state.pending) then
    return
  end
  for uri, gen in pairs(state.saved) do
    local buf = buffer_of(uri)
    state.saved[uri] = nil
    if buf and not vim.bo[buf].modified and check.generation(buf) == gen and check.caught_up(client.id, buf) then
      state.send(client, "textDocument/didSave", { textDocument = { uri = uri } }, buf)
    end
  end
end

--- Hold the changes of `client` for `ms` milliseconds of quiet, and send them at once on save.
--- The server must be configured without a debounce of its own. Idempotent.
---@param client vim.lsp.Client
---@param ms integer
function M.protect(client, ms)
  if rawget(client, "_xynoLive") then
    return
  end
  local notify = client.notify
  local state = { pending = {}, order = {}, saved = {}, seq = 0, ms = ms, send = notify }
  rawset(client, "_xynoLive", state)
  check.on_run_done(client.id, function()
    run_done(client, state)
  end)
  rawset(client, "notify", function(self, method, params, bufnr)
    if method == "textDocument/didChange" then
      if self:is_stopped() then
        return false
      end
      hold(self, state, params, bufnr)
      return true
    end
    -- Neovim hands its own debounced change over first (into `pending`)
    local ok = notify(self, method, params, bufnr)
    local uri = type(params) == "table" and params.textDocument and params.textDocument.uri
    if method == "textDocument/didSave" and uri then
      for _, u in ipairs(M.flush(self)) do
        local buf = buffer_of(u)
        if u == uri and buf then
          state.saved[u] = check.generation(buf)
        end
      end
    elseif (method == "textDocument/didClose" or method == "textDocument/didOpen") and uri then
      drop(self, state, uri)
    end
    return ok
  end)
end

return M
