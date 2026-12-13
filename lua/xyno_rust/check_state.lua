-- Do the compiler's diagnostics (and the quick fixes made from them) describe the text that is there NOW?
--
-- rust-analyzer's own diagnostics and assists are computed on demand from the current text and carry a
-- document version. The fixes of `cargo check` / clippy are not: the server keeps the edit the compiler
-- suggested, with no version, and goes on offering it after the text has changed, until the next check
-- has reported. Applied then, it deletes or rewrites whatever now stands at the old positions (seen on
-- rust-analyzer 1.100: for ~100 ms after `:w`, and for as long as a changed buffer stays unsaved).
-- bacon-ls does the same with the ranges inside the diagnostics the client sends back to it.
--
-- So such a fix counts only when the check that produced it is known to have read this very text:
--   * rust-analyzer (checks the files on disk): the buffer equals the file, no check is running, and
--     the newest finished check STARTED after the file last changed
--   * bacon-ls (checks the buffers): nothing was typed since it last reported
-- and in both cases the source lines the compiler quoted must still be the buffer's lines.
local uri_of = require("xyno_rust.uri")
local M = {}

---@type table<integer, { active: table<string, number>, last: number?, gens: table<integer, integer>?, begun: table<string, table<integer, integer>>, sent: table<integer, integer>, unsent: table<integer, boolean>, published: table<integer, integer>, done: fun()? }>
local state = {}

local function st(id)
  state[id] = state[id] or { active = {}, begun = {}, sent = {}, unsent = {}, published = {} }
  return state[id]
end

--- Wall clock in nanoseconds, comparable with file times.
function M.now()
  local t = assert(vim.uv.clock_gettime("realtime"))
  return t.sec * 1e9 + t.nsec
end

--- When the file last changed (content or metadata), nil when it is not there.
function M.file_time(path)
  local s = vim.uv.fs_stat(path)
  if not s then
    return nil
  end
  return math.max(s.mtime.sec * 1e9 + s.mtime.nsec, s.ctime.sec * 1e9 + s.ctime.nsec)
end

-- ------------------------------------------------------------------ buffers

local gens, attached = {}, {}

--- A counter of the text changes of a loaded buffer. Not b:changedtick: writing bumps that too, and
--- an auto-save between a request and its answer would make every edit look stale.
---@param buf integer
---@return integer
function M.generation(buf)
  if not attached[buf] then
    gens[buf] = (gens[buf] or 0) + 1
    local function bump()
      gens[buf] = gens[buf] + 1
    end
    attached[buf] = vim.api.nvim_buf_attach(buf, false, {
      on_lines = bump,
      on_reload = bump,
      on_detach = function()
        attached[buf] = nil
        bump()
      end,
    }) or nil
  end
  return gens[buf]
end

--- One spelling of a path: Windows names a file in any case (the server's "c:" is the buffer's "C:").
local function spelled(path)
  path = vim.fs.normalize(path)
  return vim.fn.has("win32") == 1 and path:lower() or path
end

--- The loaded buffer of `path`, or nil. (bufnr() takes a pattern, so names are compared.)
function M.buffer_of(path)
  local want = spelled(path)
  local real = spelled(vim.uv.fs_realpath(path) or path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        name = spelled(name)
        if name == want or name == real then
          return b
        end
      end
    end
  end
end

--- Whether the file on disk holds exactly the buffer's lines.
local function disk_is_buffer(path, buf)
  local ok, disk = pcall(vim.fn.readfile, path)
  if not ok then
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #disk == 0 then
    disk = { "" }
  end
  if #disk ~= #lines then
    return false
  end
  disk[1] = disk[1]:gsub("^\239\187\191", "")
  for i, l in ipairs(disk) do
    if l ~= lines[i] and l:gsub("\r$", "") ~= lines[i] then
      return false
    end
  end
  return true
end

-- ------------------------------------------------------------------- checks

--- Whether rust-analyzer client `id` (or bacon-ls) has ever reported a check run.
function M.ran(id)
  return st(id).last ~= nil or next(st(id).active) ~= nil
end

function M.running(id)
  return next(st(id).active) ~= nil
end

-- What bacon-ls has been sent, where xyno_rust.live_check holds changes back.

--- A change of `buf` is held: the server does not have the buffer's text.
function M.holding(id, buf)
  st(id).unsent[buf] = true
end

--- The text of generation `gen` of `buf` went to the server.
function M.sent(id, buf, gen)
  st(id).sent[buf], st(id).unsent[buf] = gen, nil
end

--- The server read `buf` from disk again (didOpen) or closed it.
function M.forget(id, buf)
  st(id).sent[buf], st(id).unsent[buf] = nil, nil
end

--- `fn` runs after every successful check run of bacon-ls client `id`.
function M.on_run_done(id, fn)
  st(id).done = fn
end

--- The generation of `buf` a run that starts now will read.
local function read_generation(s, buf)
  return s.sent[buf] or (s.unsent[buf] and -1 or M.generation(buf))
end

--- Feed one $/progress of a client (the LspProgress autocmd of setup(); specs call it directly).
--- Only the check runs matter: rust-analyzer's "flycheck" tokens, every token of bacon-ls.
---@param client { id: integer, name: string, attached_buffers?: table }
---@param message? string bacon-ls names the runs it gave up on here
function M.progress(client, token, kind, message)
  local bacon = client.name == "bacon_ls"
  if not bacon and not token:find("flycheck", 1, true) then
    return
  end
  local s = st(client.id)
  if kind == "begin" then
    s.active[token] = M.now()
    if bacon then
      s.begun[token] = {}
      for b in pairs(client.attached_buffers or {}) do
        if vim.api.nvim_buf_is_loaded(b) then
          s.begun[token][b] = read_generation(s, b)
        end
      end
    end
  elseif kind == "end" and s.active[token] then
    if bacon and message and (message:find("cancel", 1, true) or message:find("superseded", 1, true)) then
      -- a run a newer one replaced reported nothing about any text
      s.active[token], s.begun[token] = nil, nil
      return
    end
    -- the START of the finished run: a run that was cancelled because the file was saved again
    -- started before that save, and so does not count for the new text
    s.last = math.max(s.last or 0, s.active[token])
    s.active[token] = nil
    if bacon then
      s.gens, s.begun[token] = s.begun[token], nil
      if not next(s.active) and s.done then
        vim.schedule(s.done)
      end
    end
  end
end

--- A publishDiagnostics of client `id` arrived for `uri`: note how far the buffer's text had got.
function M.published(id, uri)
  local ok, path = pcall(uri_of.to_fname, uri)
  local buf = ok and M.buffer_of(path)
  if buf then
    st(id).published[buf] = M.generation(buf)
  end
end

--- Has rust-analyzer's newest check read the text of `path` as the editor shows it now?
---@return boolean ok, string? why
function M.fresh(id, path)
  local s = st(id)
  local buf = M.buffer_of(path)
  if buf and vim.bo[buf].modified then
    return false, "the file has unsaved changes"
  end
  if next(s.active) then
    return false, "cargo check is still running"
  end
  local changed = M.file_time(path)
  if not (changed and s.last and s.last > changed) then
    return false, "cargo check has not run since the file changed"
  end
  if buf and not disk_is_buffer(path, buf) then
    return false, "the file on disk differs from the buffer"
  end
  return true
end

--- The same for bacon-ls, which checks the buffers as they are typed.
---@return boolean ok, string? why
function M.fresh_bacon(id, path)
  local s = st(id)
  local buf = M.buffer_of(path)
  if not buf then
    return false, "the file is not open"
  end
  if next(s.active) then
    return false, "clippy is still running"
  end
  local now = M.generation(buf)
  if
    s.unsent[buf]
    or (s.published[buf] and s.published[buf] ~= now)
    or (s.gens and s.gens[buf] and s.gens[buf] ~= now)
  then
    return false, "the text changed since clippy reported"
  end
  return true
end

--- Whether a finished bacon-ls run has read the text `buf` holds now (and reported on it).
function M.caught_up(id, buf)
  local s = st(id)
  if next(s.active) or s.unsent[buf] or not s.gens then
    return false
  end
  local read = s.gens[buf]
  if read == nil then
    -- attached after the run had started: it read the file
    return not vim.bo[buf].modified and disk_is_buffer(vim.api.nvim_buf_get_name(buf), buf)
  end
  return read == M.generation(buf)
end

-- ------------------------------------------------------------ quoted source

--- The source lines a rendered compiler diagnostic quotes for its primary span:
--- { [line number] = text }, and the file they are in.
---@param rendered string
---@return table<integer, string> lines, string? file
function M.quoted(rendered)
  local out, file = {}, nil
  for line in (rendered .. "\n"):gmatch("([^\n]*)\n") do
    local arrow = line:match("^%s*%-%->%s+(.-):%d+:%d+%s*$")
    if arrow then
      if file then
        break
      end
      file = arrow
    elseif file then
      local n, code = line:match("^%s*(%d+)%s*|(.*)$")
      if n then
        out[tonumber(n)] = code:sub(2)
      elseif not (line:find("^%s*|") or line:find("^%s*%.%.%.")) then
        break -- the help / note sections quote the SUGGESTED text, not the source
      end
    end
  end
  return out, file
end

--- Whether a diagnostic's quoted source disagrees with the buffer: the compiler saw another text.
--- rustc prints tabs as four spaces, adds a margin for multi-line spans and trims very long lines,
--- so a quoted line must be CONTAINED in the buffer line.
---@param buf integer
---@param rendered? string
function M.contradicts(buf, rendered)
  if type(rendered) ~= "string" then
    return false
  end
  local lines, file = M.quoted(rendered)
  if not file then
    return false
  end
  local name = vim.fs.normalize(vim.api.nvim_buf_get_name(buf))
  file = vim.fs.normalize(file)
  if name ~= file and name:sub(-#file - 1) ~= "/" .. file then
    return false -- quotes another file
  end
  for lnum, code in pairs(lines) do
    code = code:gsub("^%.%.%.", ""):gsub("%.%.%.%s*$", ""):gsub("^[%s|/_]+", ""):gsub("%s+$", "")
    local here = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1]
    if code ~= "" and not (here and (here:gsub("\t", "    ")):find(code, 1, true)) then
      return true
    end
  end
  return false
end

-- -------------------------------------------------------------------- setup

function M.setup()
  local group = vim.api.nvim_create_augroup("xyno_rust_check_state", { clear = true })
  vim.api.nvim_create_autocmd("LspProgress", {
    group = group,
    callback = function(ev)
      local client = vim.lsp.get_client_by_id(ev.data.client_id)
      if client and (client.name == "rust-analyzer" or client.name == "bacon_ls") then
        local v = ev.data.params.value
        v = type(v) == "table" and v or {}
        M.progress(client, tostring(ev.data.params.token), v.kind or "", v.message)
      end
    end,
  })
end

return M
