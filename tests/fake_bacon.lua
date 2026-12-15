-- An in-process stand-in for bacon-ls in live mode, attached with vim.lsp.start beside (or without)
-- fake_ra, so that changes, saves and code actions travel through the real Neovim client and the
-- guards on it. Like the real 0.31.0:
--   * a run reads the text it was SENT (didChange), not the buffer; a newer one cancels it, and the
--     cancelled run ends with "cancelled by user" and publishes nothing
--   * columns count characters (rustc's), not UTF-16 code units
--   * code actions are made from `data.corrections` of the diagnostics the client sends back
--
--   local b = require("xyno_rust_test.fake_bacon").start(buf, root)
--   b.run_ms    how long a run takes (20), false: it never ends
--   b.sent      the texts received by didChange, in order
--   b.ignore_changes   a didChange starts no run (to order runs by hand)
--   b.saves     how many didSave arrived
--   b.log       "didChange" / "didSave" / "didClose" in order of arrival
local F = {}

local Server = {}
Server.__index = Server

--- One lint per `.len() == 0` of `lines`, with its machine-applicable replacement.
local function lint(lines)
  local out = {}
  for i, l in ipairs(lines) do
    local from = 1
    while true do
      local s, e, name = l:find("([%a_]+)%.len%(%) == 0", from)
      if not s then
        break
      end
      from = e + 1
      local function chars(byte)
        return vim.str_utfindex(l, "utf-32", byte, false)
      end
      local range =
        { start = { line = i - 1, character = chars(s - 1) }, ["end"] = { line = i - 1, character = chars(e) } }
      out[#out + 1] = {
        range = range,
        severity = 2,
        source = "bacon-ls",
        message = ("warning: length comparison to zero\n --> src/lib.rs:%d:%d\n  |\n%d | %s\n  |     ^^^^"):format(
          i,
          range.start.character + 1,
          i,
          l
        ),
        data = {
          corrections = {
            {
              label = "Replace with: " .. name .. ".is_empty()",
              edits = { { range = range, new_text = name .. ".is_empty()" } },
            },
          },
        },
      }
    end
  end
  return out
end
F.lint = lint

function Server:notify(method, params)
  self.dispatch.notification(method, params)
end

function Server:progress(kind, token, message)
  self:notify("$/progress", {
    token = token,
    value = { kind = kind, title = kind == "begin" and "checking" or nil, message = message },
  })
end

--- A run over `lines`: begin now, report after run_ms. A newer run cancels it.
function Server:run(lines)
  if self.current then
    local old = self.current
    self.current = nil
    self:progress("end", old, "cancelled by user")
  end
  self.runs = self.runs + 1
  local token = self.runs
  self.current = token
  self:progress("begin", token)
  if self.run_ms == false then
    return
  end
  vim.defer_fn(function()
    if self.current ~= token or self.closing then
      return
    end
    self.current = nil
    self:notify("textDocument/publishDiagnostics", { uri = self.uri, diagnostics = lint(lines) })
    self:progress("end", token, "done")
  end, self.run_ms)
end

function Server:actions(params)
  local out = {}
  for _, d in ipairs(params.context.diagnostics) do
    for _, c in ipairs(d.source == "bacon-ls" and d.data and d.data.corrections or {}) do
      local edits = vim.tbl_map(function(e)
        return { range = vim.deepcopy(e.range), newText = e.new_text }
      end, c.edits)
      out[#out + 1] = {
        title = c.label,
        kind = "quickfix",
        isPreferred = true,
        diagnostics = { d },
        edit = { changes = { [self.uri] = edits } },
      }
    end
  end
  return out
end

---@param buf integer
---@param root string
function F.start(buf, root)
  local self = setmetatable({
    buf = buf,
    uri = vim.uri_from_bufnr(buf),
    run_ms = 20,
    runs = 0,
    sent = {},
    saves = 0,
    log = {},
    answers = {},
  }, Server)
  local function cmd(dispatch)
    self.dispatch = dispatch
    local id = 0
    local srv = {}
    function srv.request(method, params, callback, done)
      id = id + 1
      local this = id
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
            codeActionProvider = true,
          },
        })
      elseif self.answers[method] then
        self.answers[method](params, reply)
      elseif method == "textDocument/codeAction" then
        reply(self:actions(params))
      else
        reply(vim.NIL)
      end
      return true, this
    end
    function srv.notify(method, params)
      local short = method:match("^textDocument/(did%a+)$")
      if short then
        self.log[#self.log + 1] = short
      end
      if method == "textDocument/didChange" then
        local text = params.contentChanges[1].text
        self.sent[#self.sent + 1] = text
        local lines = vim.split((text:gsub("\n$", "")), "\n", { plain = true })
        if not self.ignore_changes then
          vim.schedule(function()
            self:run(lines)
          end)
        end
      elseif method == "textDocument/didSave" then
        self.saves = self.saves + 1
      elseif method == "exit" then
        self.closing = true
        dispatch.on_exit(0, 0)
      end
      return true
    end
    function srv.is_closing()
      return self.closing
    end
    function srv.terminate()
      self.closing = true
      dispatch.on_exit(0, 15)
    end
    return srv
  end
  self.id = assert(vim.lsp.start({ name = "bacon_ls", cmd = cmd, root_dir = root }, { bufnr = buf }))
  vim.wait(2000, function()
    local c = vim.lsp.get_client_by_id(self.id)
    return c ~= nil and c.initialized and c.attached_buffers[buf] ~= nil
  end, 5)
  self.client = vim.lsp.get_client_by_id(self.id)
  return self
end

--- The first run, over the text the buffer has now (bacon-ls runs one on initialized).
function Server:check()
  local runs = self.runs
  self:run(vim.api.nvim_buf_get_lines(self.buf, 0, -1, false))
  vim.wait(2000, function()
    return self.runs > runs and not self.current
  end, 5)
  vim.wait(30, function()
    return false
  end)
end

function Server:stop()
  self.client:stop(true)
  vim.wait(2000, function()
    return vim.lsp.get_client_by_id(self.id) == nil
  end, 5)
end

return F
