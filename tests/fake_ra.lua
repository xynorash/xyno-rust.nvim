-- An in-process stand-in for rust-analyzer / bacon-ls, attached with vim.lsp.start, so that requests
-- travel through the real Neovim client (and the guards on it). It behaves like the real server where
-- it matters for stale edits: the fixes of the last check are served until the next check reports,
-- whatever the buffer looks like by then, with no document version.
--
--   local ra = require("xyno_rust_test.fake_ra").start(buf, root)
--   ra:check()              one check run: begin, publish for the text ON DISK, end
--   ra.answers[method]      function(params, reply) overrides a request
--   ra.run_on_request       runFlycheck runs a check (default true)
local F = {}

local Server = {}
Server.__index = Server

local function lines_on_disk(path)
  return vim.fn.readfile(path)
end

--- One fix per unused `use` line of `lines`: remove the line.
local function compile(lines)
  local out = {}
  for i, l in ipairs(lines) do
    local name = l:match("^use std::%w+::(%w+);$")
    if name then
      local lnum = i - 1
      out[#out + 1] = {
        diagnostic = {
          range = { start = { line = lnum, character = 4 }, ["end"] = { line = lnum, character = #l - 1 } },
          severity = 2,
          source = "rustc",
          message = "unused import: `" .. name .. "`",
          data = {
            rendered = ("warning: unused import: `%s`\n --> src/lib.rs:%d:5\n  |\n%d | %s\n  |     ^^^^^^^^^^^^^^\n"):format(
              name,
              i,
              i,
              l
            ),
          },
        },
        action = {
          title = "remove the whole `use` item",
          kind = "quickfix",
          isPreferred = true,
          range = { start = lnum, stop = lnum },
          edit = {
            range = { start = { line = lnum, character = 0 }, ["end"] = { line = lnum + 1, character = 0 } },
            newText = "",
          },
        },
      }
    end
  end
  return out
end
F.compile = compile

function Server:notify(method, params)
  self.dispatch.notification(method, params)
end

function Server:progress(kind, token)
  self:notify("$/progress", {
    token = token or "rust-analyzer/flycheck/0",
    value = { kind = kind, title = kind == "begin" and "cargo check" or nil },
  })
end

function Server:publish(diags)
  self:notify("textDocument/publishDiagnostics", { uri = self.uri, diagnostics = diags })
end

--- Publish the diagnostics of the last check again (rust-analyzer does, with its native ones).
function Server:republish()
  self:publish(vim.tbl_map(function(f)
    return f.diagnostic
  end, self.fixes))
end

--- A check of the file as it is on disk now.
function Server:check()
  self.checks = self.checks + 1
  self:progress("begin")
  self.fixes = compile(lines_on_disk(self.path))
  self:republish()
  self:progress("end")
end

--- The fixes of the last check that touch `range`, as rust-analyzer serves them.
function Server:actions(params)
  local out = {}
  for _, f in ipairs(self.fixes) do
    local a = f.action
    if params.range.start.line <= a.range.stop and a.range.start <= params.range["end"].line then
      out[#out + 1] = {
        title = a.title,
        kind = a.kind,
        isPreferred = a.isPreferred,
        edit = { changes = { [self.uri] = { vim.deepcopy(a.edit) } } },
      }
    end
  end
  return out
end

---@param buf integer
---@param root string
---@param opts? { name?: string, on_exit?: function }
function F.start(buf, root, opts)
  opts = opts or {}
  local self = setmetatable({
    buf = buf,
    path = vim.api.nvim_buf_get_name(buf),
    uri = vim.uri_from_bufnr(buf),
    fixes = {},
    checks = 0,
    answers = {},
    requests = {},
    notified = {},
    run_on_request = true,
  }, Server)
  local closing = false
  local function cmd(dispatch)
    self.dispatch = dispatch
    local id = 0
    local srv = {}
    function srv.request(method, params, callback, done)
      id = id + 1
      local this = id
      self.requests[#self.requests + 1] = { method = method, params = params }
      local function reply(result, err)
        vim.schedule(function()
          callback(err, result, this)
          if done then
            done(this)
          end
        end)
      end
      if method == "initialize" then
        reply({
          capabilities = {
            textDocumentSync = { openClose = true, change = 1, save = true },
            codeActionProvider = { resolveProvider = true },
            renameProvider = true,
          },
        })
      elseif self.answers[method] then
        self.answers[method](params, reply)
      elseif method == "textDocument/codeAction" then
        reply(self:actions(params))
      elseif method == "codeAction/resolve" then
        reply(nil, { code = -32602, message = "code action without data" }) -- what RA says to an eager fix
      else
        reply(vim.NIL)
      end
      return true, this
    end
    function srv.notify(method, params)
      self.notified[#self.notified + 1] = { method = method, params = params }
      if method == "rust-analyzer/runFlycheck" and self.run_on_request then
        vim.schedule(function()
          self:check()
        end)
      elseif method == "exit" then
        closing = true
        dispatch.on_exit(0, 0)
      end
      return true
    end
    function srv.is_closing()
      return closing
    end
    function srv.terminate()
      closing = true
      dispatch.on_exit(0, 15)
    end
    return srv
  end
  self.id = assert(
    vim.lsp.start(
      { name = opts.name or "rust-analyzer", cmd = cmd, root_dir = root, on_exit = opts.on_exit },
      { bufnr = buf }
    )
  )
  vim.wait(2000, function()
    local c = vim.lsp.get_client_by_id(self.id)
    return c ~= nil and c.initialized and c.attached_buffers[buf] ~= nil
  end, 5)
  self.client = vim.lsp.get_client_by_id(self.id)
  return self
end

function Server:stop()
  self.client:stop(true)
  vim.wait(2000, function()
    return vim.lsp.get_client_by_id(self.id) == nil
  end, 5)
end

return F
