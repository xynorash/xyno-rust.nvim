-- No edit is applied to a text it was not computed for.
--
-- A language server computes an edit from the text it has when it answers. By the time the edit is
-- applied the buffer may have moved on (typing while the server works, a menu or preview left open, a
-- reload from disk), and Neovim applies most of them anyway: the version of a WorkspaceEdit is checked
-- for its FIRST document only (the others are then applied: half a rename), the `changes` form and
-- TextEdit lists carry no version at all, and the quick fixes of cargo check describe an older text even
-- when they arrive (check_state.lua).
--
-- setup() guards every consumer at once (vim.lsp.buf.code_action / rename, rustaceanvim, pickers, our
-- own menus):
--   * requests to rust-analyzer and bacon-ls that answer with edits are stamped with the state of the
--     buffers when they were SENT
--   * compiler quick fixes that do not provably belong to the current text are not handed out
--   * apply_workspace_edit refuses, as a whole, an edit one of whose files changed since its stamp or
--     does not have the version the server named
local uri_of = require("xyno_rust.uri")
local check = require("xyno_rust.check_state")

local M = {}

local SERVERS = { ["rust-analyzer"] = true, bacon_ls = true }

--- Requests whose answer is applied to buffers, by what the answer is.
local METHODS = {
  ["textDocument/codeAction"] = "actions",
  ["codeAction/resolve"] = "action",
  ["textDocument/rename"] = "workspace",
  ["experimental/ssr"] = "workspace",
  ["workspace/willRenameFiles"] = "workspace",
  ["experimental/joinLines"] = "text",
  ["experimental/moveItem"] = "text",
  ["experimental/onEnter"] = "text",
  ["textDocument/onTypeFormatting"] = "text",
}

-- ------------------------------------------------------------------- stamps

-- The stamps live here and the protocol tables only carry an id: an action goes back to the server
-- (codeAction/resolve), and a map of buffer numbers cannot be sent as JSON.
local stamps, counter, KEEP = {}, 0, 2000

--- The state of every file buffer now.
function M.snapshot()
  local s = { time = check.now(), gens = {} }
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buftype == "" then
      s.gens[b] = check.generation(b)
    end
  end
  return s
end

local function keep(snap)
  counter = counter + 1
  stamps[tostring(counter)] = snap
  stamps[tostring(counter - KEEP)] = nil
  return tostring(counter)
end

--- Stamp a WorkspaceEdit or an action with `snap` (default: now). An earlier stamp stays.
function M.stamp(t, snap)
  if type(t) == "table" and not t._xynoStamp then
    t._xynoStamp = keep(snap or M.snapshot())
    if type(t.edit) == "table" then
      t.edit._xynoStamp = t._xynoStamp
    end
  end
  return t
end

--- Whether buffer `buf` still holds the text it had at the stamp of `t` (true for an unstamped `t`;
--- false for a stamp that has been forgotten).
function M.unchanged(t, buf)
  if type(t) ~= "table" or not t._xynoStamp then
    return true
  end
  local snap = stamps[t._xynoStamp]
  if not snap or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  return snap.gens[buf] == nil or snap.gens[buf] == check.generation(buf)
end

--- The files a WorkspaceEdit changes text in: { { uri, version?, edits } }.
function M.touched(edit)
  local out = {}
  for _, dc in ipairs(edit.documentChanges or {}) do
    if not dc.kind and dc.textDocument then
      local v = dc.textDocument.version
      out[#out + 1] = { uri = dc.textDocument.uri, version = type(v) == "number" and v or nil, edits = dc.edits or {} }
    end
  end
  if not edit.documentChanges then
    for uri, edits in pairs(edit.changes or {}) do
      out[#out + 1] = { uri = uri, edits = edits }
    end
  end
  return out
end

--- Whether `edit` still fits every file it changes. `why` names the first file that does not.
---@return boolean ok, string? why
function M.verify(edit)
  local snap
  if edit._xynoStamp then
    snap = stamps[edit._xynoStamp]
    if not snap then
      return false, "this edit is too old"
    end
  end
  for _, c in ipairs(M.touched(edit)) do
    local path = uri_of.to_fname(c.uri)
    local buf = check.buffer_of(path)
    local name = vim.fn.fnamemodify(path, ":~:.")
    if buf then
      local have = vim.lsp.util.buf_versions[buf]
      -- Neovim's own rule (the buffer moved past the version the server worked on), for EVERY document
      if c.version and c.version > 0 and have and have > c.version then
        return false, name .. " changed since the server computed the edit"
      end
      if snap then
        local then_ = snap.gens[buf]
        if then_ and then_ ~= check.generation(buf) then
          return false, name .. " changed since the edit was asked for"
        end
        -- opened after the request: the server read the file from disk
        if not then_ and (vim.bo[buf].modified or (check.file_time(path) or 0) > snap.time) then
          return false, name .. " changed since the edit was asked for"
        end
      end
    elseif snap and (check.file_time(path) or 0) > snap.time then
      return false, name .. " changed on disk since the edit was asked for"
    end
  end
  return true
end

local told = {}

--- One warning per distinct refusal and moment.
function M.refused(why)
  local key = why .. math.floor(vim.uv.now() / 500)
  if told.last == key then
    return
  end
  told.last = key
  vim.notify("xyno-rust: not applied: " .. why .. ". Ask again.", vim.log.levels.WARN)
end

-- ------------------------------------------------------------- check fixes

--- A fix made from compiler output: an edit that is ready at once (nothing left to resolve) in the
--- plain `changes` form. rust-analyzer sends cargo check's suggestions so, and bacon-ls all of its fixes;
--- the server's own assists are lazy or `documentChanges`, computed from the text it has now.
local function precomputed(a)
  local edit = a.edit
  if type(edit) ~= "table" or a.data ~= nil or edit.documentChanges then
    return false
  end
  return next(edit.changes or {}) ~= nil
end

--- Why the fix of `a` cannot be trusted for the current text, or nil when it can.
---@return string?
function M.stale(client, a)
  if not precomputed(a) then
    return nil
  end
  for _, c in ipairs(M.touched(a.edit)) do
    local path = uri_of.to_fname(c.uri)
    local fresh = client.name == "bacon_ls" and check.fresh_bacon or check.fresh
    local ok, why = fresh(client.id, path)
    if not ok then
      return why
    end
    local buf = check.buffer_of(path)
    if buf then
      -- the diagnostics on the lines the fix touches must quote what is there
      for _, d in ipairs(vim.diagnostic.get(buf)) do
        local lsp = type(d.user_data) == "table" and (d.user_data.lsp or d.user_data) or {}
        local r = lsp.range
        if r and d.source ~= "rust-analyzer" then
          for _, e in ipairs(c.edits) do
            if r.start.line <= e.range["end"].line and e.range.start.line <= r["end"].line then
              local data = type(lsp.data) == "table" and lsp.data or {}
              local rendered = data.rendered or (client.name == "bacon_ls" and lsp.message or nil)
              if check.contradicts(buf, rendered) then
                return "the compiler saw another text"
              end
              break
            end
          end
        end
      end
    end
  end
  for _, d in ipairs(client.name == "bacon_ls" and a.diagnostics or {}) do
    local buf = check.buffer_of(uri_of.to_fname(M.touched(a.edit)[1].uri))
    if buf and check.contradicts(buf, d.message) then
      return "clippy saw another text"
    end
  end
end

--- How many fixes the last codeAction answer of a client left out, and why.
---@type table<integer, { count: integer, why: string }>
M.hidden = {}

--- bacon-ls takes rustc's columns, which count characters, for the protocol's code units: on a line with
--- a character outside the BMP (an emoji) its edit would start and end one unit early per such character.
--- Only for a fix that is current: the lines are then the ones rustc counted on.
local function character_columns(client, a)
  local enc = client.offset_encoding or "utf-16"
  if enc == "utf-32" or type(a.edit) ~= "table" then
    return
  end
  for uri, edits in pairs(a.edit.changes or {}) do
    local buf = check.buffer_of(uri_of.to_fname(uri))
    for _, e in ipairs(buf and edits or {}) do
      for _, p in ipairs({ e.range.start, e.range["end"] }) do
        local line = vim.api.nvim_buf_get_lines(buf, p.line, p.line + 1, false)[1] or ""
        local ok, byte = pcall(vim.str_byteindex, line, "utf-32", p.character, false)
        if ok then
          p.character = vim.str_utfindex(line, enc, byte, false)
        end
      end
    end
  end
end

local function actions_of(client, result, snap, invoked)
  local out, id = {}, keep(snap)
  local count, reason = 0, nil
  for _, a in ipairs(result) do
    local why = M.stale(client, a)
    if why then
      count, reason = count + 1, why
    else
      if client.name == "bacon_ls" then
        character_columns(client, a)
      end
      a._xynoStamp = id
      if type(a.edit) == "table" then
        a.edit._xynoStamp = id
      end
      out[#out + 1] = a
    end
  end
  M.hidden[client.id] = count > 0 and { count = count, why = reason } or nil
  if count > 0 and invoked then
    local key = client.id .. reason .. math.floor(vim.uv.now() / 1000)
    if told.hidden ~= key then
      told.hidden = key
      vim.schedule(function()
        vim.notify(
          ("xyno-rust: %d compiler quick fix%s not offered: %s"):format(count, count == 1 and "" or "es", reason),
          vim.log.levels.INFO
        )
      end)
    end
  end
  return out
end

-- -------------------------------------------------------------- the clients

local function buffer_number(bufnr)
  return (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
end

--- Guard the requests of one client (idempotent; also for in-process fake servers).
---@param client vim.lsp.Client
function M.protect(client)
  if rawget(client, "_xynoGuard") or not SERVERS[client.name] then
    return
  end
  rawset(client, "_xynoGuard", true)
  local request = client.request

  rawset(client, "request", function(self, method, params, handler, bufnr)
    local kind = METHODS[method]
    handler = kind and (handler or self.handlers[method] or vim.lsp.handlers[method]) or handler
    if not kind or not handler then
      return request(self, method, params, handler, bufnr)
    end
    local buf = buffer_number(bufnr)
    local snap = M.snapshot()

    if kind == "action" and params and params._xynoStamp and not M.unchanged(params, buf) then
      -- resolving now would compute the edit from the new text at the OLD range
      vim.schedule(function()
        M.refused("the text changed since this action was offered")
        handler(nil, { title = params.title, kind = params.kind }, {
          method = method,
          client_id = self.id,
          bufnr = buf,
          params = params,
        })
      end)
      return true, nil
    end

    return request(self, method, params, function(err, result, ctx, config)
      if not err and type(result) == "table" then
        if kind == "actions" then
          local c = params and params.context
          local invoked = not (c and (c.triggerKind == 2 or c._xynoQuiet))
          result = actions_of(self, result, snap, invoked)
        elseif kind == "action" then
          -- the resolve belongs to the request the action came from
          result._xynoStamp = params._xynoStamp or keep(snap)
          if type(result.edit) == "table" then
            result.edit._xynoStamp = result._xynoStamp
          end
        elseif kind == "workspace" then
          result._xynoStamp = keep(snap)
        elseif kind == "text" and next(result) and snap.gens[buf] ~= check.generation(buf) then
          M.refused("the text changed while the server was computing the edit")
          result = {}
        end
      end
      return handler(err, result, ctx, config)
    end, bufnr)
  end)

  -- own copy: the table may be the config's, shared by other clients
  client.handlers = vim.tbl_extend("force", {}, client.handlers or {})
  local publish = client.handlers["textDocument/publishDiagnostics"]
  client.handlers["textDocument/publishDiagnostics"] = function(err, result, ctx, config)
    if result and result.uri then
      check.published(client.id, result.uri)
    end
    local h = publish or vim.lsp.handlers["textDocument/publishDiagnostics"]
    return h(err, result, ctx, config)
  end
  local apply = client.handlers["workspace/applyEdit"]
  client.handlers["workspace/applyEdit"] = function(err, result, ctx, config)
    if result and result.edit then
      local ok, why = M.verify(result.edit)
      if not ok then
        M.refused(why)
        return { applied = false, failureReason = why }
      end
    end
    local h = apply or vim.lsp.handlers["workspace/applyEdit"]
    return h(err, result, ctx, config)
  end
end

local wrapped = false
local function wrap_apply()
  if wrapped then
    return
  end
  wrapped = true
  local apply = vim.lsp.util.apply_workspace_edit
  vim.lsp.util.apply_workspace_edit = function(edit, ...)
    if type(edit) == "table" then
      local ok, why = M.verify(edit)
      if not ok then
        return M.refused(why)
      end
    end
    return apply(edit, ...)
  end
end

function M.setup()
  check.setup()
  wrap_apply()
  local group = vim.api.nvim_create_augroup("xyno_rust_edit_guard", { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(ev)
      local client = vim.lsp.get_client_by_id(ev.data.client_id)
      if client then
        M.protect(client)
      end
    end,
  })
  for _, c in ipairs(vim.lsp.get_clients()) do
    M.protect(c)
  end
end

return M
