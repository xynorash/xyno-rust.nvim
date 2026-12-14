-- One undo step for a WorkspaceEdit that touches several files, file renames included.
--
-- Neovim keeps one undo tree per buffer and no undo at all for file operations, so after a project-wide
-- rename `u` puts back one file and leaves the others renamed. `apply()` records, per file, the text and
-- undo position before and after, and the file operations it did; `u` / `<C-r>` in any of those files
-- (while it still sits where the edit left it) then takes all of them back / forward together:
--   * a file with no later change goes back through its own undo tree
--   * a file edited since keeps the later edit; only the places the edit changed are put back
--   * file operations are reversed (a moved module is moved back, its buffer with it)
-- Anything else is the stock `u` (or whatever `u` was mapped to before).
-- Nothing written after the edit is destroyed: a created file that has content is not removed, a path
-- that exists again is not overwritten, a changed file is not deleted.
local uri_of = require("xyno_rust.uri")
local guard = require("xyno_rust.edit_guard")
local check = require("xyno_rust.check_state")

local M = {}

M.stack = {} ---@type table[] newest last
M.MAX = 20
local ns = vim.api.nvim_create_namespace("xyno_rename_txn")

-- ------------------------------------------------------------------ helpers

local function seq(buf)
  return vim.api.nvim_buf_call(buf, function()
    local t = vim.fn.undotree()
    return t.seq_cur, t.seq_last
  end)
end

local function lines_of(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function path_of(uri)
  return vim.fs.normalize(uri_of.to_fname(uri))
end

local function real(p)
  return vim.fs.normalize(vim.uv.fs_realpath(p) or p)
end

local function exists(p)
  return vim.uv.fs_stat(p) ~= nil
end

local function notify(msg, level)
  vim.notify("xyno-rust: " .. msg, level or vim.log.levels.INFO)
end

--- The edit as an ordered list: { uri, edits } for text, { op } for a file operation. Text edits of one
--- uri that are not separated by a file operation are merged.
---@param edit table WorkspaceEdit
function M.changes(edit)
  local out, open = {}, {}
  local function add(uri, edits, version)
    local c = open[uri]
    if not c then
      c = { uri = uri, edits = {}, version = version }
      open[uri] = c
      out[#out + 1] = c
    end
    vim.list_extend(c.edits, edits)
  end
  if edit.documentChanges then
    for _, dc in ipairs(edit.documentChanges) do
      if dc.kind then
        out[#out + 1] = { op = dc }
        open = {}
      elseif dc.textDocument and dc.edits then
        add(dc.textDocument.uri, dc.edits, dc.textDocument.version)
      end
    end
  else
    local uris = vim.tbl_keys(edit.changes or {})
    table.sort(uris)
    for _, uri in ipairs(uris) do
      add(uri, edit.changes[uri])
    end
  end
  return out
end

--- The name a path had before the file renames of `ops` (applied in order) moved it there.
local function before_renames(path, ops)
  for i = #ops, 1, -1 do
    local op = ops[i]
    if op.kind == "rename" then
      local new, old = path_of(op.newUri), path_of(op.oldUri)
      if path == new or vim.startswith(path, new .. "/") then
        path = old .. path:sub(#new + 1)
      end
    end
  end
  return path
end

--- { row, col, end_row, end_col } in bytes (0-based) of an LSP range in `lines`.
local function byte_range(lines, range, enc)
  local function pos(p)
    local row = p.line
    local line = lines[row + 1]
    if not line then
      return math.max(#lines - 1, 0), #(lines[#lines] or "")
    end
    return row, vim.str_byteindex(line, enc, p.character, false)
  end
  local r, c = pos(range.start)
  local er, ec = pos(range["end"])
  return r, c, er, ec
end
M.byte_range = byte_range

local function read_file(p)
  local f = io.open(p, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

--- `created`: the file was made by the edit itself, after its buffer was loaded; a plain :write then
--- refuses (E13, "File exists") and the new file stayed empty on disk.
local function write(buf, created)
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    local bang = created and read_file(vim.api.nvim_buf_get_name(buf)) == ""
    vim.cmd(bang and "silent keepalt write!" or "silent keepalt write")
  end)
  if not ok then
    notify(("could not write %s: %s"):format(vim.api.nvim_buf_get_name(buf), err), vim.log.levels.WARN)
  end
  return ok
end

--- Run `fn` without the "written" messages Neovim prints when it moves a file's buffer (a module rename
--- would otherwise end in a press-ENTER prompt).
local function quietly(fn)
  local old = vim.o.shortmess
  vim.opt.shortmess:append("W")
  local ok, res = pcall(fn)
  vim.o.shortmess = old
  if not ok then
    error(res, 0)
  end
  return res
end

local function separate_undo_block(buf)
  vim.bo[buf].undolevels = vim.bo[buf].undolevels
end

--- The loaded file buffers under `old` (a file or a directory), with the names a move to `new` gives them.
local function buffers_under(old, new)
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.fs.normalize(vim.api.nvim_buf_get_name(buf))
    local under = name == old or vim.startswith(name, old .. "/")
    if under and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" then
      out[#out + 1] = { buf = buf, from = name, to = new .. name:sub(#old + 1) }
    end
  end
  return out
end

--- Move `buf` (the file `from`) to `to` when the file moved there and the buffer did not follow. Neovim's own
--- rename leaves it behind on Windows (vim.lsp.util.rename, 0.12 and 0.13, splits fs_realpath's backslashed
--- path at "/" and finds no buffer under it), and its next :write would bring the old file back.
function M.follow(buf, from, to)
  if not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf)) then
    return
  end
  if vim.fs.normalize(vim.api.nvim_buf_get_name(buf)) ~= from or exists(from) or not exists(to) then
    return
  end
  local old_name = vim.api.nvim_buf_get_name(buf)
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("silent keepalt saveas! " .. vim.fn.fnameescape(to))
  end)
  if not ok then
    return notify(("%s was moved; its buffer keeps the old name: %s"):format(from, err), vim.log.levels.WARN)
  end
  local left = vim.fn.bufnr("^" .. vim.fn.fnameescape(old_name) .. "$")
  if left > 0 and left ~= buf then
    pcall(vim.api.nvim_buf_delete, left, { force = true }) -- :saveas keeps the old name as an alternate buffer
  end
end

-- ------------------------------------------------------------------- apply

--- Apply `edit` and remember how to take it back.
---@param edit table WorkspaceEdit (not modified)
---@param enc? string offset encoding
---@param opts? { apply?: function, save?: boolean }  save (default true): write the files that had no
---  unsaved changes before, so disk, the moved files and the editor agree (as VS Code does)
---@return table? txn
function M.apply(edit, enc, opts)
  opts = opts or {}
  enc = enc or "utf-16"
  local fits, why = guard.verify(edit)
  if not fits then
    guard.refused(why)
    return nil
  end
  edit = vim.deepcopy(edit)
  local changes = M.changes(edit)
  local txn = { entries = {}, ops = {}, undone = false }
  local by_buf, ops_so_far = {}, {}

  for _, c in ipairs(changes) do
    if c.op then
      ops_so_far[#ops_so_far + 1] = c.op
      local rec = { op = c.op }
      if c.op.kind == "delete" then
        local p = path_of(c.op.uri)
        local f = io.open(p, "rb")
        if f then
          rec.content = f:read("*a")
          f:close()
        end
      elseif c.op.kind == "create" then
        rec.existed = exists(path_of(c.op.uri))
      elseif c.op.kind == "rename" then
        rec.old, rec.new = path_of(c.op.oldUri), path_of(c.op.newUri)
      end
      txn.ops[#txn.ops + 1] = rec
    else
      local path = before_renames(path_of(c.uri), ops_so_far)
      -- the same lookup Neovim applies with, unless the uri names what a rename op will only create
      local buf = path == path_of(c.uri) and uri_of.to_buf(c.uri) or vim.fn.bufadd(path)
      local e = by_buf[buf]
      if not e then
        local loaded = vim.api.nvim_buf_is_loaded(buf)
        if not loaded then
          vim.fn.bufload(buf)
        end
        separate_undo_block(buf)
        e = {
          buf = buf,
          before_lines = lines_of(buf),
          before_seq = (seq(buf)),
          was_modified = vim.bo[buf].modified,
          was_loaded = loaded,
          hunks = {},
        }
        by_buf[buf] = e
        txn.entries[#txn.entries + 1] = e
      end
      local lines = lines_of(buf)
      for _, te in ipairs(c.edits) do
        local r, col, er, ec = byte_range(lines, te.range, enc)
        local old = table.concat(vim.api.nvim_buf_get_text(buf, r, col, er, ec, {}), "\n")
        e.hunks[#e.hunks + 1] = {
          old = old,
          new = (te.newText or ""):gsub("\r\n?", "\n"),
          mark = vim.api.nvim_buf_set_extmark(buf, ns, r, col, {
            end_row = er,
            end_col = ec,
            right_gravity = false,
            end_right_gravity = true,
          }),
        }
      end
    end
  end

  -- an open file that only moves (no text edit) is part of the step too: `u` in it takes the edit back
  for _, rec in ipairs(txn.ops) do
    if rec.old then
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        local name = vim.fs.normalize(vim.api.nvim_buf_get_name(buf))
        if
          not by_buf[buf]
          and vim.api.nvim_buf_is_loaded(buf)
          and vim.bo[buf].buftype == ""
          and (name == real(rec.old) or vim.startswith(name, real(rec.old) .. "/"))
        then
          separate_undo_block(buf)
          local e = {
            buf = buf,
            before_lines = lines_of(buf),
            before_seq = (seq(buf)),
            was_modified = true, -- not written here: Neovim's own move writes it
            was_loaded = true,
            moved_only = true,
            hunks = {},
          }
          by_buf[buf] = e
          txn.entries[#txn.entries + 1] = e
        end
      end
    end
  end

  -- the open buffers of everything a rename op moves
  local moving = {}
  for _, rec in ipairs(txn.ops) do
    if rec.old then
      vim.list_extend(moving, buffers_under(real(rec.old), rec.new))
    end
  end

  local apply = opts.apply or vim.lsp.util.apply_workspace_edit
  quietly(function()
    apply(edit, enc)
    for _, m in ipairs(moving) do
      M.follow(m.buf, m.from, m.to)
    end
  end)

  -- which file operations really happened (Neovim skips a rename whose target exists, and says so)
  for _, rec in ipairs(txn.ops) do
    local op = rec.op
    if op.kind == "rename" then
      rec.done = exists(rec.new) and not exists(rec.old)
    elseif op.kind == "create" then
      rec.done = not rec.existed and exists(path_of(op.uri))
    elseif op.kind == "delete" then
      rec.done = rec.content ~= nil and not exists(path_of(op.uri))
    end
  end

  local created = {}
  for _, rec in ipairs(txn.ops) do
    if rec.op.kind == "create" and rec.done then
      created[real(path_of(rec.op.uri))] = true
    end
  end

  for _, e in ipairs(txn.entries) do
    if vim.api.nvim_buf_is_loaded(e.buf) then
      local changed = not vim.deep_equal(lines_of(e.buf), e.before_lines)
      if changed and opts.save ~= false and not e.was_modified and vim.bo[e.buf].buftype == "" then
        e.saved = write(e.buf, created[real(vim.api.nvim_buf_get_name(e.buf))])
      end
      e.path = vim.api.nvim_buf_get_name(e.buf) -- where it is after the edit (and its file moves)
      e.after_lines = lines_of(e.buf)
      e.after_seq = seq(e.buf)
      -- a file the user had not opened, now written: keep it out of the buffer list, as it was
      if e.saved and not e.was_loaded then
        vim.bo[e.buf].buflisted = false
      end
      M.map(e.buf)
    end
  end

  if #txn.entries == 0 and #txn.ops == 0 then
    return nil
  end
  M.stack[#M.stack + 1] = txn
  while #M.stack > M.MAX do
    table.remove(M.stack, 1)
  end
  return txn
end

-- ------------------------------------------------------------- undo / redo

--- Put the places the edit changed back (or forward) in a buffer that has other changes since.
local function by_hunks(e, forward)
  local done, lost = 0, 0
  for _, h in ipairs(e.hunks) do
    local from, to = forward and h.old or h.new, forward and h.new or h.old
    local m = vim.api.nvim_buf_get_extmark_by_id(e.buf, ns, h.mark, { details = true })
    local ok = false
    if m[1] then
      local r, c, er, ec = m[1], m[2], m[3].end_row, m[3].end_col
      local got
      ok, got = pcall(vim.api.nvim_buf_get_text, e.buf, r, c, er, ec, {})
      ok = ok and table.concat(got, "\n") == from
      if ok then
        vim.api.nvim_buf_set_text(e.buf, r, c, er, ec, vim.split(to, "\n", { plain = true }))
      end
    end
    if ok then
      done = done + 1
    else
      lost = lost + 1
    end
  end
  return done, lost
end

--- Move one buffer of a transaction to the other side. Returns "history", "places" (only the changed
--- places), or nil, lost.
local function move_entry(e, forward)
  if not vim.api.nvim_buf_is_valid(e.buf) then
    if e.moved_only or not e.path then
      return nil
    end
    e.buf = vim.fn.bufadd(e.path) -- wiped since: its file still needs taking back
  end
  if not vim.api.nvim_buf_is_loaded(e.buf) then
    vim.fn.bufload(e.buf)
  end
  local want = forward and e.after_lines or e.before_lines
  local here = forward and e.before_lines or e.after_lines
  local target = forward and e.after_seq or e.before_seq
  local modified = vim.bo[e.buf].modified
  local how, lost = "history", 0
  if vim.deep_equal(lines_of(e.buf), here) then
    pcall(vim.api.nvim_buf_call, e.buf, function()
      vim.cmd("silent undo " .. target)
    end)
    if not vim.deep_equal(lines_of(e.buf), want) then
      -- the undo tree is gone (buffer reloaded) or was pruned: write the recorded text
      separate_undo_block(e.buf)
      vim.api.nvim_buf_set_lines(e.buf, 0, -1, false, want)
    end
  else
    how = "places"
    separate_undo_block(e.buf)
    local _
    _, lost = by_hunks(e, forward)
  end
  -- the buffer matched its file (written by the apply, or since by the user or an auto-save): keep it so
  if not modified and vim.bo[e.buf].modified and vim.bo[e.buf].buftype == "" then
    write(e.buf)
  end
  return how, lost
end

local function move_file(from, to)
  if not exists(from) or exists(to) then
    notify(("%s was not moved back to %s: it is not as the rename left it"):format(from, to), vim.log.levels.WARN)
    return false
  end
  local moving = buffers_under(real(from), vim.fs.normalize(to))
  quietly(function()
    vim.lsp.util.rename(from, to)
    for _, m in ipairs(moving) do
      M.follow(m.buf, m.from, m.to)
    end
  end)
  return exists(to) and not exists(from)
end

local function move_ops(txn, forward)
  local first, last, step = 1, #txn.ops, 1
  if not forward then
    first, last, step = #txn.ops, 1, -1
  end
  local failed = 0
  for i = first, last, step do
    local rec = txn.ops[i]
    if rec.done then
      local ok = true
      if rec.op.kind == "rename" then
        ok = move_file(forward and rec.old or rec.new, forward and rec.new or rec.old)
      elseif rec.op.kind == "create" then
        local p = path_of(rec.op.uri)
        if forward then
          if not exists(p) then
            vim.fn.mkdir(vim.fs.dirname(p), "p")
            io.open(p, "w"):close()
          end
        elseif exists(p) then
          -- only the file as the edit left it before the text went in: empty
          local buf = check.buffer_of(p)
          local text = (read_file(p) or "") .. (buf and table.concat(lines_of(buf)) or "")
          ok = text:match("^%s*$") ~= nil and os.remove(p) ~= nil
        end
      elseif rec.op.kind == "delete" then
        local p = path_of(rec.op.uri)
        if forward then
          ok = read_file(p) == rec.content and os.remove(p) ~= nil
        else
          local f = not exists(p) and io.open(p, "wb")
          if f then
            f:write(rec.content)
            f:close()
          else
            ok = false
          end
        end
      end
      if not ok then
        failed = failed + 1
      end
    end
  end
  return failed
end

local function move(txn, forward)
  local files, places, lost, failed = 0, 0, 0, 0
  -- text back first, then the files; the other way round going forward
  if forward then
    failed = move_ops(txn, true)
  end
  for _, e in ipairs(txn.entries) do
    local how, l = move_entry(e, forward)
    if how and not e.moved_only then
      files = files + 1
      places = places + (how == "places" and 1 or 0)
      lost = lost + (l or 0)
    end
  end
  if not forward then
    failed = move_ops(txn, false)
  end
  txn.undone = not forward
  for _, e in ipairs(txn.entries) do
    if vim.api.nvim_buf_is_loaded(e.buf) then
      local _, seq_last = seq(e.buf)
      e.seq_last = seq_last
      e.moved_seq = seq(e.buf)
    end
  end
  local moved = 0
  for _, rec in ipairs(txn.ops) do
    moved = moved + (rec.done and 1 or 0)
  end
  local msg = ("%s the edit in %d file(s)"):format(forward and "Redid" or "Undid", files)
  if moved > 0 then
    msg = msg .. (" and %d file operation(s)"):format(moved)
  end
  if places > 0 then
    msg = msg .. ("; %d file(s) had later changes: only the edited places were reverted"):format(places)
  end
  if lost + failed > 0 then
    msg = msg .. ("; %d place(s) / operation(s) were changed again since and stay"):format(lost + failed)
  end
  notify(msg, lost + failed > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
end

--- The newest transaction that `u` (forward = false) or `<C-r>` (forward = true) in `buf` stands for.
function M.applicable(buf, forward)
  if not vim.api.nvim_buf_is_loaded(buf) then
    return nil
  end
  local cur, last = seq(buf)
  for i = #M.stack, 1, -1 do
    local txn = M.stack[i]
    if txn.undone == forward then
      for _, e in ipairs(txn.entries) do
        if e.buf == buf then
          if not forward and cur == e.after_seq then
            return txn
          end
          -- redo only while nothing new was typed here since the undo
          if forward and cur == e.moved_seq and last == e.seq_last then
            return txn
          end
        end
      end
    end
  end
end

function M.undo(txn)
  txn = txn or M.stack[#M.stack]
  for i = #M.stack, 1, -1 do
    if not txn or not txn.undone then
      break
    end
    txn = M.stack[i]
  end
  if not txn or txn.undone then
    return notify("no multi-file edit to undo")
  end
  move(txn, false)
end

function M.redo(txn)
  if not txn then
    for _, t in ipairs(M.stack) do
      if t.undone then
        txn = t
        break
      end
    end
  end
  if not txn or not txn.undone then
    return notify("no multi-file edit to redo")
  end
  move(txn, true)
end

-- ------------------------------------------------------------------- keys

local prev = {} -- [buf] = { u = maparg dict, ["<C-r>"] = maparg dict }

local function fallback(buf, lhs, count)
  local m = prev[buf] and prev[buf][lhs]
  if not m then
    for _, g in ipairs(vim.api.nvim_get_keymap("n")) do
      if g.lhs == lhs or vim.keycode(g.lhs) == vim.keycode(lhs) then
        m = g
        break
      end
    end
  end
  if m and m.callback then
    return m.callback()
  end
  if m and m.rhs and m.rhs ~= "" then
    return vim.api.nvim_feedkeys(vim.keycode(m.rhs), m.noremap == 1 and "n" or "m", false)
  end
  vim.cmd("normal! " .. (count > 0 and count or "") .. vim.keycode(lhs))
end

local function key(lhs, forward)
  local buf = vim.api.nvim_get_current_buf()
  local count = vim.v.count
  local txn = M.applicable(buf, forward)
  if not txn then
    return fallback(buf, lhs, count)
  end
  move(txn, forward)
  if count > 1 then
    vim.cmd("normal! " .. (count - 1) .. vim.keycode(lhs))
  end
end

--- Buffer-local `u` / `<C-r>` that know about the transactions.
function M.map(buf)
  if vim.b[buf].xyno_rename_txn then
    return
  end
  vim.b[buf].xyno_rename_txn = true
  prev[buf] = {}
  for _, lhs in ipairs({ "u", "<C-r>" }) do
    local m = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg(lhs, "n", false, true)
    end)
    if m.buffer == 1 then
      prev[buf][lhs] = m
    end
  end
  vim.keymap.set("n", "u", function()
    key("u", false)
  end, { buffer = buf, desc = "Undo (a multi-file edit as a whole)" })
  vim.keymap.set("n", "<C-r>", function()
    key("<C-r>", true)
  end, { buffer = buf, desc = "Redo (a multi-file edit as a whole)" })
end

return M
