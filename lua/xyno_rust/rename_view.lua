-- The review tab of :RustRename (rename_preview.lua): a tree of files, edits and file moves with tick
-- boxes at the bottom, and above it the file under the cursor now and as it would be.
--
--   <Space> <Tab> x   tick / untick the edit, file or move          a    all / none
--   h l za            fold / unfold a file                          ]f [f  next / previous file
--   <CR>              apply what is ticked                          q <Esc>  discard
local uri_of = require("xyno_rust.uri")
local M = {}

M.WIDE = 100 -- from this many columns the two versions stand side by side

local ns = vim.api.nvim_create_namespace("xyno_rename_view")

local function highlights()
  local del = vim.api.nvim_get_hl(0, { name = "DiffDelete", link = false })
  vim.api.nvim_set_hl(0, "XynoRenameOld", { default = true, bg = del.bg, fg = del.fg, strikethrough = true })
  vim.api.nvim_set_hl(0, "XynoRenameNew", { default = true, link = "DiffText" })
  vim.api.nvim_set_hl(0, "XynoRenameTick", { default = true, link = "DiagnosticOk" })
  vim.api.nvim_set_hl(0, "XynoRenameOff", { default = true, link = "Comment" })
end

local function scratch(name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_name(buf, ("xyno-rename://%s#%d"):format(name, buf))
  return buf
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

--- Syntax colours without a filetype: a filetype would start language servers on a scratch buffer.
local function colour(buf, path)
  local ft = path and vim.filetype.match({ filename = path }) or nil
  if vim.b[buf].xyno_ft == ft then
    return
  end
  vim.b[buf].xyno_ft = ft
  pcall(vim.treesitter.stop, buf)
  vim.bo[buf].syntax = ""
  if not ft then
    return
  end
  local lang = vim.treesitter.language.get_lang(ft) or ft
  if not pcall(vim.treesitter.start, buf, lang) then
    vim.bo[buf].syntax = ft
  end
end

local function applied(lines, edits, enc)
  if #edits == 0 then
    return lines
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local ok, res = pcall(function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.lsp.util.apply_text_edits(vim.deepcopy(edits), buf, enc)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  return ok and res or lines
end

--- Ticked edits of a file entry over all its edits.
local function counts(it)
  local all, on = #it.edits, 0
  for _, e in ipairs(it.edits) do
    if not (it.excluded or e.excluded) then
      on = on + 1
    end
  end
  return on, all
end

local function box(on, all)
  if on == all then
    return "[x]"
  end
  return on == 0 and "[ ]" or "[-]"
end

--- The tree as lines, the node of each line, and the highlights of each line.
function M.render(popts, folded)
  local items = popts.items
  local lines, nodes, marks = {}, {}, {}
  local function add(chunks, node)
    local text, col = {}, 0
    for _, c in ipairs(chunks) do
      text[#text + 1] = c[1]
      if c[2] and #c[1] > 0 then
        marks[#marks + 1] = { #lines, col, col + #c[1], c[2] }
      end
      col = col + #c[1]
    end
    lines[#lines + 1] = table.concat(text)
    nodes[#lines] = node or {}
  end
  local on, all, files_on, files, ops_on, ops = 0, 0, 0, 0, 0, 0
  for _, it in ipairs(items) do
    if it.ops then
      ops = ops + 1
      ops_on = ops_on + (it.excluded and 0 or 1)
    else
      local o, a = counts(it)
      on, all, files = on + o, all + a, files + 1
      files_on = files_on + (o > 0 and 1 or 0)
    end
  end
  local head = ("Rename to %s   %d of %d edits in %d of %d files"):format(popts.name, on, all, files_on, files)
  if ops > 0 then
    head = head .. (", %d of %d file operations"):format(ops_on, ops)
  end
  add({ { head, "Title" } })
  for _, it in ipairs(items) do
    if it.ops then
      local ticked = not it.excluded
      add({
        { ticked and "[x] " or "[ ] ", ticked and "XynoRenameTick" or "XynoRenameOff" },
        { it.text, ticked and "Special" or "XynoRenameOff" },
      }, { kind = "op", item = it })
    else
      local o, a = counts(it)
      add({
        { box(o, a) .. " ", o > 0 and "XynoRenameTick" or "XynoRenameOff" },
        { folded[it] and "▸ " or "▾ " },
        { it.text, o > 0 and "Directory" or "XynoRenameOff" },
        { ("  %d/%d"):format(o, a), "Comment" },
      }, { kind = "file", item = it })
      if not folded[it] then
        for _, e in ipairs(it.edits) do
          local ticked = not (it.excluded or e.excluded)
          local dim = not ticked and "XynoRenameOff" or nil
          local prefix = e.prefix:gsub("^%s+", "")
          local old = e.old:gsub("\n.*", "…")
          local new = e.new:gsub("\n.*", "…")
          add({
            { "    " },
            { ticked and "[x] " or "[ ] ", ticked and "XynoRenameTick" or "XynoRenameOff" },
            { ("%5d:%-3d "):format(e.lnum, e.col), "LineNr" },
            { prefix, dim },
            { old, ticked and "XynoRenameOld" or dim },
            { ticked and new or "", "XynoRenameNew" },
            { (e.suffix:gsub("\n.*", "")), dim },
            { e.label and ("   (" .. e.label .. ")") or "", "Comment" },
          }, { kind = "edit", item = it, edit = e })
        end
      end
    end
  end
  return lines, nodes, marks
end

--- Tick / untick what `node` stands for.
function M.toggle(node)
  local it = node.item
  if not it then
    return
  end
  if node.kind == "op" then
    it.excluded = not it.excluded or nil
    return
  end
  if it.excluded then
    for _, e in ipairs(it.edits) do
      e.excluded = true
    end
    it.excluded = nil
  end
  if node.kind == "edit" then
    node.edit.excluded = not node.edit.excluded or nil
    return
  end
  local on, all = counts(it)
  for _, e in ipairs(it.edits) do
    e.excluded = on == all or nil -- all ticked: untick all; otherwise tick all
  end
end

function M.toggle_all(popts)
  local any_off = false
  for _, it in ipairs(popts.items) do
    if it.excluded then
      any_off = true
    end
    for _, e in ipairs(it.edits or {}) do
      any_off = any_off or e.excluded == true
    end
  end
  for _, it in ipairs(popts.items) do
    if it.ops then
      it.excluded = not any_off or nil
    else
      it.excluded = nil
      for _, e in ipairs(it.edits) do
        e.excluded = not any_off or nil
      end
    end
  end
end

--- The file a node is about: its uri, the text edits ticked for it, and the new name when it moves.
local function target(popts, node)
  local it = node.item
  if not it then
    for _, i in ipairs(popts.items) do
      it = i
      break
    end
  end
  if not it then
    return nil
  end
  local uri, move = it.uri, nil
  if it.ops then
    local op = it.op
    uri = op.oldUri or op.uri
    if op.kind == "rename" then
      move = it
    end
  end
  local edits = {}
  for _, f in ipairs(popts.items) do
    if not f.ops and f.uri == uri and not f.excluded then
      for _, e in ipairs(f.edits) do
        if not e.excluded then
          edits[#edits + 1] = e.te
        end
      end
    elseif f.ops and f.op.kind == "rename" and f.op.oldUri == uri then
      move = f
    end
  end
  return uri, edits, move
end

local state ---@type table? the open view

local function close()
  local s = state
  if not s then
    return
  end
  state = nil
  pcall(vim.api.nvim_del_augroup_by_name, "xyno_rename_view")
  if vim.api.nvim_tabpage_is_valid(s.tab) then
    if #vim.api.nvim_list_tabpages() > 1 then
      pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(s.tab))
    end
  end
  if vim.api.nvim_tabpage_is_valid(s.origin_tab) then
    vim.api.nvim_set_current_tabpage(s.origin_tab)
    if vim.api.nvim_win_is_valid(s.origin_win) then
      vim.api.nvim_set_current_win(s.origin_win)
    end
  end
end
M.close = close

--- The open view (specs): { tree, old, new (buffers), tree_win, ... }
function M.current()
  return state
end

function M.open(popts, enc)
  close()
  highlights()
  local rp = require("xyno_rust.rename_preview")
  local origin_tab, origin_win = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
  local wide = vim.o.columns >= M.WIDE

  local tree = scratch("tree")
  local new = scratch("after")
  local old = wide and scratch("now") or nil

  vim.cmd("tab split")
  local tab = vim.api.nvim_get_current_tabpage()
  local first = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(first, old or new)
  local old_win, new_win
  if wide then
    old_win = first
    new_win = vim.api.nvim_open_win(new, false, { split = "right", win = first })
  else
    new_win = first
  end
  local tree_win = vim.api.nvim_open_win(tree, true, { split = "below", win = -1 })

  for _, w in ipairs({ old_win, new_win, tree_win }) do
    vim.wo[w][0].wrap = false
    vim.wo[w][0].signcolumn = "no"
    vim.wo[w][0].foldcolumn = "0"
    vim.wo[w][0].statuscolumn = ""
    vim.wo[w][0].spell = false
    vim.wo[w][0].list = false
  end
  vim.wo[tree_win][0].number = false
  vim.wo[tree_win][0].relativenumber = false
  vim.wo[tree_win][0].cursorline = true
  vim.wo[tree_win][0].winfixheight = true
  vim.wo[tree_win][0].winbar = "%#Comment# <Space> tick   a all   <CR> apply   q discard "
  if wide then
    for _, w in ipairs({ old_win, new_win }) do
      vim.wo[w][0].number = true
      vim.wo[w][0].relativenumber = false
    end
  else
    vim.wo[new_win][0].number = false
    vim.wo[new_win][0].relativenumber = false
  end

  local folded, nodes = {}, {}
  state = {
    tab = tab,
    origin_tab = origin_tab,
    origin_win = origin_win,
    tree = tree,
    tree_win = tree_win,
    old = old,
    old_win = old_win,
    new = new,
    new_win = new_win,
    popts = popts,
  }
  local shown

  local function preview(force)
    local node = nodes[vim.api.nvim_win_get_cursor(tree_win)[1]] or {}
    local uri, edits, move = target(popts, node)
    if not uri then
      return
    end
    local key = uri .. "\0" .. #edits .. "\0" .. tostring(move and move.excluded) .. "\0" .. vim.inspect(edits)
    local path = uri_of.to_fname(uri)
    local label = rp.rel(uri)
    local after = label
    if move then
      after = move.excluded and (label .. "  (move not ticked)") or rp.rel(move.op.newUri)
    end
    if force or key ~= shown then
      shown = key
      local before = rp.current_lines(uri)
      local result = applied(before, edits, enc)
      if wide then
        set_lines(old, before)
        set_lines(new, result)
        colour(old, path)
        colour(new, path)
        for _, w in ipairs({ old_win, new_win }) do
          if not vim.wo[w].diff then
            vim.api.nvim_win_call(w, function()
              vim.cmd("diffthis")
              -- the whole file, scrolled to the edit (a collapsed diff hides where one is)
              vim.wo[w][0].foldenable = false
              vim.wo[w][0].foldcolumn = "0"
              vim.wo[w][0].wrap = false
            end)
          end
        end
        vim.api.nvim_win_call(old_win, function()
          vim.cmd("diffupdate")
        end)
      else
        local d = vim.text.diff(
          table.concat(before, "\n") .. "\n",
          table.concat(result, "\n") .. "\n",
          { result_type = "unified", ctxlen = 3 }
        )
        set_lines(new, d == "" and { "(no text change)" } or vim.split((d:gsub("\n$", "")), "\n", { plain = true }))
        vim.bo[new].syntax = "diff"
      end
      local function winbar(text)
        return " " .. text:gsub("%%", "%%%%")
      end
      if wide then
        vim.wo[old_win][0].winbar = winbar(label .. "  (now)")
        vim.wo[new_win][0].winbar = winbar(after .. "  (after)")
      else
        vim.wo[new_win][0].winbar = winbar(label == after and label or (label .. " -> " .. after))
      end
    end
    local lnum = node.edit and node.edit.lnum or (edits[1] and edits[1].range.start.line + 1) or 1
    for _, w in ipairs({ old_win, new_win }) do
      if wide then
        local n = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(w))
        pcall(vim.api.nvim_win_set_cursor, w, { math.min(lnum, n), 0 })
        vim.api.nvim_win_call(w, function()
          vim.cmd("normal! zvzz")
        end)
      end
    end
  end

  local function redraw()
    local cur = vim.api.nvim_win_get_cursor(tree_win)
    local lines, marks
    lines, nodes, marks = M.render(popts, folded)
    set_lines(tree, lines)
    vim.api.nvim_buf_clear_namespace(tree, ns, 0, -1)
    for _, m in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(tree, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end
    pcall(vim.api.nvim_win_set_cursor, tree_win, { math.min(cur[1], #lines), cur[2] })
    state.nodes = nodes
  end

  redraw()
  local height = math.max(8, math.min(vim.api.nvim_buf_line_count(tree) + 1, math.floor(vim.o.lines * 0.4)))
  vim.api.nvim_win_set_height(tree_win, height)
  -- on the first edit, the place the user will want to see
  pcall(vim.api.nvim_win_set_cursor, tree_win, { math.min(3, vim.api.nvim_buf_line_count(tree)), 4 })
  preview(true)

  local group = vim.api.nvim_create_augroup("xyno_rename_view", { clear = true })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = tree,
    callback = function()
      preview()
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = vim.tbl_map(tostring, { tree_win, new_win, old_win }),
    callback = function()
      vim.schedule(close)
    end,
  })

  local function node_here()
    return nodes[vim.api.nvim_win_get_cursor(tree_win)[1]] or {}
  end
  local function toggle()
    M.toggle(node_here())
    redraw()
    preview()
  end
  local function fold(value)
    local node = node_here()
    if not node.item or node.item.ops then
      return
    end
    local v = value
    if v == nil then
      v = not folded[node.item]
    end
    folded[node.item] = v or nil
    redraw()
    for i, n in pairs(nodes) do
      if n.kind == "file" and n.item == node.item then
        pcall(vim.api.nvim_win_set_cursor, tree_win, { i, 0 })
      end
    end
    preview()
  end
  local function file_step(d)
    local row = vim.api.nvim_win_get_cursor(tree_win)[1]
    local i = row + d
    while i >= 1 and i <= vim.api.nvim_buf_line_count(tree) do
      if nodes[i] and (nodes[i].kind == "file" or nodes[i].kind == "op") then
        return vim.api.nvim_win_set_cursor(tree_win, { i, 0 })
      end
      i = i + d
    end
  end
  local function apply()
    close()
    popts.confirm(nil, nil)
  end
  local function discard()
    close()
    vim.notify("xyno-rust: rename discarded, nothing changed", vim.log.levels.INFO)
  end

  for _, buf in ipairs({ tree, new, old }) do
    local function map(lhs, fn, desc)
      vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "xyno-rust rename: " .. desc })
    end
    map("<CR>", apply, "apply what is ticked")
    map("q", discard, "discard")
    map("<Esc>", discard, "discard")
    if buf == tree then
      for _, lhs in ipairs({ "<Space>", "<Tab>", "x" }) do
        map(lhs, toggle, "tick / untick")
      end
      map("a", function()
        M.toggle_all(popts)
        redraw()
        preview()
      end, "all / none")
      map("za", function()
        fold()
      end, "fold")
      map("h", function()
        fold(true)
      end, "fold")
      map("l", function()
        fold(false)
      end, "unfold")
      map("]f", function()
        file_step(1)
      end, "next file")
      map("[f", function()
        file_step(-1)
      end, "previous file")
      map("<LeftRelease>", function()
        -- a click on a tick box ticks it
        local line = vim.api.nvim_get_current_line()
        local col = vim.api.nvim_win_get_cursor(tree_win)[2]
        local s, e = line:find("%[[ x%-]%]")
        if s and col >= s - 1 and col < e then
          toggle()
        else
          preview()
        end
      end, "tick by click")
    end
  end
end

return M
