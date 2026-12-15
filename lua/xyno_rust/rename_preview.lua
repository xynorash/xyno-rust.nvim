-- Rename with a preview of everything it touches (VS Code's Refactor Preview idea): the new name is typed,
-- the server's WorkspaceEdit is fetched but NOT applied, and a tab shows it for review.
--
--   :RustRename [new_name]
--
--   tree (bottom):  every file, every single edit and every file move, each with a tick box
--   above it:       the file under the cursor as it is now and as it would be, side by side (one unified
--                   diff in a narrow window); the right side follows the ticks
--   <Space>/<Tab>   tick / untick the edit, file or move under the cursor      a  all / none
--   <CR>            apply what is ticked                                      q  discard
--
-- Applying is one undo step across all files (rename_txn.lua): `u` in any of them takes every edit and
-- every file move back, `<C-r>` does it again. Unticked places keep their old text, which can leave the
-- code not compiling (the message says how much was left out).
-- inc-rename (a live preview in the buffer) is still the better tool for a rename inside one file;
-- this is for "what exactly will change in the other files".
local uri_of = require("xyno_rust.uri")
local am = require("xyno_rust.action_menu")
local guard = require("xyno_rust.edit_guard")
local txn = require("xyno_rust.rename_txn")

local M = {}

M.client_name = "rust-analyzer"

--- Specs replace this to fake a server.
function M.client(buf)
  return vim.lsp.get_clients({ bufnr = buf, name = M.client_name })[1]
end

--- Split a WorkspaceEdit into one piece per file plus the file operations.
---@return { uri: string, edit: table, count: integer }[], table? ops  (ops is a WorkspaceEdit of file operations only)
function M.split(edit)
  local per, order = {}, {}
  local ops = {}
  for _, c in ipairs(txn.changes(edit)) do
    if c.op then
      ops[#ops + 1] = c.op
    else
      if not per[c.uri] then
        per[c.uri] = {}
        order[#order + 1] = c.uri
      end
      vim.list_extend(per[c.uri], c.edits)
    end
  end
  table.sort(order)
  local files = {}
  for _, uri in ipairs(order) do
    files[#files + 1] = { uri = uri, count = #per[uri], edit = { changes = { [uri] = per[uri] } } }
  end
  return files, (#ops > 0) and { documentChanges = ops } or nil
end

local function rel(uri)
  local p = vim.fs.normalize(uri_of.to_fname(uri))
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local real = vim.uv.fs_realpath(cwd)
  for _, c in ipairs({ cwd, real and vim.fs.normalize(real) or cwd }) do
    if p:sub(1, #c + 1) == c .. "/" then
      return p:sub(#c + 2)
    end
  end
  return p
end
M.rel = rel

--- The lines of a file as it is now (buffer when loaded, else disk).
local function current_lines(uri)
  local buf = vim.fn.bufnr(uri_of.to_fname(uri))
  if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  local ok, lines = pcall(vim.fn.readfile, uri_of.to_fname(uri))
  return ok and lines or {}
end
M.current_lines = current_lines

--- One entry per text edit of a file, in file order: where it is, what it replaces, with what.
local function describe_edits(uri, edits, enc, annotations)
  local lines = current_lines(uri)
  local out = {}
  for _, te in ipairs(edits) do
    local r, c, er, ec = txn.byte_range(lines, te.range, enc)
    local first, last = lines[r + 1] or "", lines[er + 1] or ""
    local old
    if r == er then
      old = first:sub(c + 1, ec)
    else
      local parts = vim.list_slice(lines, r + 1, er + 1)
      parts[#parts] = last:sub(1, ec)
      parts[1] = (parts[1] or ""):sub(c + 1)
      old = table.concat(parts, "\n")
    end
    local note = te.annotationId and annotations and annotations[te.annotationId]
    out[#out + 1] = {
      te = te,
      lnum = r + 1,
      col = c + 1,
      prefix = first:sub(1, c),
      old = old,
      new = te.newText or "",
      suffix = last:sub(ec + 1),
      label = note and note.label or nil,
      -- the server asks for a look before this one: not ticked until you tick it
      excluded = note and note.needsConfirmation and true or nil,
    }
  end
  table.sort(out, function(a, b)
    if a.lnum ~= b.lnum then
      return a.lnum < b.lnum
    end
    return a.col < b.col
  end)
  return out
end

local function op_text(op)
  if op.kind == "rename" then
    return ("rename %s -> %s"):format(rel(op.oldUri), rel(op.newUri))
  end
  return op.kind .. " " .. rel(op.uri)
end

--- The entries of the preview: one per file (with `.edits`, one per text edit) and one per file operation.
--- `items.source` is the edit they were made from.
function M.items(edit, enc)
  edit = am.plain_edit(edit)
  local items = { source = edit }
  local files, ops = M.split(edit)
  for _, f in ipairs(files) do
    local edits = f.edit.changes[f.uri]
    items[#items + 1] = {
      text = rel(f.uri),
      uri = f.uri,
      edit = f.edit,
      count = f.count,
      edits = describe_edits(f.uri, edits, enc or "utf-16", edit.changeAnnotations),
      diff = am.edit_diff(f.edit, enc) or "(no change)",
    }
  end
  for _, op in ipairs(ops and ops.documentChanges or {}) do
    local one = { documentChanges = { op } }
    items[#items + 1] = {
      text = op_text(op),
      ops = true,
      op = op,
      edit = one,
      count = 1,
      diff = am.edit_diff(one, enc) or "(none)",
    }
  end
  return items
end

--- The text edits of a file entry that are ticked, and how many are not.
function M.selected(it)
  if it.excluded then
    return {}, it.count
  end
  if not it.edits then
    local out = {}
    for _, edits in pairs(it.edit.changes) do
      vim.list_extend(out, edits)
    end
    return out, 0
  end
  local out, skipped = {}, 0
  for _, e in ipairs(it.edits) do
    if e.excluded then
      skipped = skipped + 1
    else
      out[#out + 1] = e.te
    end
  end
  return out, skipped
end

--- The WorkspaceEdit made of what is ticked, in the order the server sent it.
---@return table edit, integer skipped_files, integer skipped_edits
function M.combine(items)
  local dropped, dropped_op = {}, {}
  local skipped_files, skipped_edits = 0, 0
  for _, it in ipairs(items) do
    if it.ops then
      if it.excluded then
        dropped_op[it.op or it.edit.documentChanges[1]] = true
      end
    else
      local keep, n = M.selected(it)
      if #keep == 0 then
        skipped_files = skipped_files + 1
      else
        skipped_edits = skipped_edits + n
      end
      if it.edits then
        for _, e in ipairs(it.edits) do
          if it.excluded or e.excluded then
            dropped[e.te] = true
          end
        end
      end
    end
  end

  local function ticked(edits)
    local out = {}
    for _, te in ipairs(edits) do
      if not dropped[te] then
        local copy = vim.deepcopy(te)
        copy.annotationId = nil -- the preview was the confirmation
        out[#out + 1] = copy
      end
    end
    return out
  end

  local source = items.source
  local out = {}
  if source and source.documentChanges then
    out.documentChanges = {}
    for _, dc in ipairs(source.documentChanges) do
      if dc.kind then
        if not dropped_op[dc] then
          table.insert(out.documentChanges, dc)
        end
      elseif dc.textDocument and dc.edits then
        local edits = ticked(dc.edits)
        if #edits > 0 then
          -- the preview compares the texts themselves before applying: the server's version number
          -- would only make Neovim skip one file of the rename after an edit and its undo
          local doc = { uri = dc.textDocument.uri, version = vim.NIL }
          table.insert(out.documentChanges, { textDocument = doc, edits = edits })
        end
      end
    end
  else
    out.changes = {}
    local dcs = {}
    for _, it in ipairs(items) do
      if it.ops and not it.excluded then
        vim.list_extend(dcs, it.edit.documentChanges)
      elseif not it.ops and not it.excluded then
        local edits = ticked(M.selected(it))
        if #edits > 0 then
          out.changes[it.uri] = edits
        end
      end
    end
    if #dcs > 0 then
      -- Neovim ignores `changes` when `documentChanges` is there: the text edits go in as well
      for uri, edits in vim.spairs(out.changes) do
        dcs[#dcs + 1] = { textDocument = { uri = uri, version = vim.NIL }, edits = edits }
      end
      out.documentChanges = dcs
    end
  end
  return out, skipped_files, skipped_edits
end

--- write the files after applying (rename_txn.apply)
M.save = true

function M.apply(edit, enc)
  return txn.apply(edit, enc or "utf-16", { save = M.save })
end

local function stamp(uri)
  local path = uri_of.to_fname(uri)
  local buf = vim.fn.bufnr(path)
  if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  return table.concat(current_lines(uri), "\n")
end

--- Show the preview. opts.pick (specs): function(items, preview_opts) instead of the tab.
function M.preview(edit, enc, name, opts)
  opts = opts or {}
  local fits, why = guard.verify(edit)
  if not fits then
    return guard.refused(why)
  end
  local items = M.items(edit, enc)
  if #items == 0 then
    return vim.notify("xyno-rust: the rename changes nothing", vim.log.levels.INFO)
  end
  local total, nfiles = 0, 0
  local seen = {}
  for _, it in ipairs(items) do
    if not it.ops then
      total = total + it.count
      nfiles = nfiles + 1
      seen[it.uri] = stamp(it.uri)
    end
  end
  local popts = {
    name = name,
    title = ("Rename to %s: %d edit(s) in %d file(s)"):format(name, total, nfiles),
    items = items,
  }
  --- Apply what is ticked. Returns false when nothing was applied.
  function popts.confirm(picker, _)
    if picker and picker.close then
      picker:close()
    end
    local moved = {}
    for uri, text in vim.spairs(seen) do
      if stamp(uri) ~= text then
        moved[#moved + 1] = rel(uri)
      end
    end
    if #moved > 0 then
      vim.notify(
        ("xyno-rust: nothing applied: %s changed since the preview; run the rename again"):format(
          table.concat(moved, ", ")
        ),
        vim.log.levels.WARN
      )
      return false
    end
    local combined, skipped_files, skipped_edits = M.combine(items)
    local nothing = not (combined.documentChanges and #combined.documentChanges > 0)
      and not (combined.changes and next(combined.changes))
    if nothing then
      vim.notify("xyno-rust: nothing is ticked, nothing applied", vim.log.levels.INFO)
      return false
    end
    M.apply(combined, enc)
    local left = {}
    if skipped_files > 0 then
      left[#left + 1] = ("%d file(s)"):format(skipped_files)
    end
    if skipped_edits > 0 then
      left[#left + 1] = ("%d edit(s)"):format(skipped_edits)
    end
    if #left > 0 then
      vim.notify(
        ("xyno-rust: rename applied; %s were left out (u undoes all of it)"):format(table.concat(left, " and ")),
        vim.log.levels.WARN
      )
    else
      vim.notify("xyno-rust: renamed to " .. name .. " (u undoes all of it)", vim.log.levels.INFO)
    end
    return true
  end
  if opts.pick then
    return opts.pick(items, popts)
  end
  require("xyno_rust.rename_view").open(popts, enc)
end

--- :RustRename
---@param new? string
---@param opts? { pick?: function }
function M.rename(new, opts)
  local buf = vim.api.nvim_get_current_buf()
  local client = M.client(buf)
  if not client then
    return vim.notify("xyno-rust: rust-analyzer is not attached to this buffer", vim.log.levels.WARN)
  end
  local enc = client.offset_encoding or "utf-16"
  local win = vim.api.nvim_get_current_win()
  local params = vim.lsp.util.make_position_params(win, enc)
  local function go(name)
    if not name or name == "" then
      return
    end
    params.newName = name
    local asked = guard.snapshot() -- the server computes the edit from this text
    client:request("textDocument/rename", params, function(err, edit)
      vim.schedule(function()
        if err then
          return vim.notify("xyno-rust: rename: " .. tostring(err.message or err), vim.log.levels.ERROR)
        end
        if not edit then
          return vim.notify("xyno-rust: nothing to rename here", vim.log.levels.INFO)
        end
        M.preview(guard.stamp(edit, asked), enc, name, opts)
      end)
    end, buf)
  end
  if new and new ~= "" then
    return go(new)
  end
  local function ask(default)
    vim.ui.input({ prompt = "Rename to: ", default = default }, go)
  end
  client:request("textDocument/prepareRename", params, function(err, res)
    vim.schedule(function()
      if err then
        return vim.notify("xyno-rust: cannot rename here: " .. tostring(err.message or err), vim.log.levels.INFO)
      end
      local default = vim.fn.expand("<cword>")
      if type(res) == "table" then
        if res.placeholder then
          default = res.placeholder
        else
          local r = res.range or res
          if r.start and r["end"] and r.start.line == r["end"].line then
            local line = vim.api.nvim_buf_get_lines(buf, r.start.line, r.start.line + 1, false)[1] or ""
            local s = vim.str_byteindex(line, enc, r.start.character, false)
            local e = vim.str_byteindex(line, enc, r["end"].character, false)
            default = line:sub(s + 1, e)
          end
        end
      end
      ask(default)
    end)
  end, buf)
end

function M.setup(opts)
  if opts and opts.commands == false then
    return
  end
  vim.api.nvim_create_user_command("RustRename", function(a)
    M.rename(a.args)
  end, { nargs = "?", desc = "Rename with a diff preview (tick edits and file moves, then apply)" })
end

return M
