-- The flame view of a profile (icicle: callers on top): one row per stack depth, each function as wide as
-- its share of the samples; your own code warm, library code cool.
--   <CR> / double click  zoom into the frame     <BS> / u  zoom out     o  jump to source
--   h j k l, mouse       move (the title bar names the frame)            b  back     q  close
local profiler = require("xyno_rust.profiler")

local M = {}

local ns = vim.api.nvim_create_namespace("xyno_flame")

local PALETTE = {
  XynoFlameUser1 = { bg = "#e8913a", fg = "#1b1b1b", ctermbg = 208, ctermfg = 0 },
  XynoFlameUser2 = { bg = "#d96c2c", fg = "#1b1b1b", ctermbg = 166, ctermfg = 0 },
  XynoFlameUser3 = { bg = "#f0ae45", fg = "#1b1b1b", ctermbg = 214, ctermfg = 0 },
  XynoFlameLib1 = { bg = "#4b5a70", fg = "#e6e6e6", ctermbg = 60, ctermfg = 255 },
  XynoFlameLib2 = { bg = "#3d4b5f", fg = "#e6e6e6", ctermbg = 59, ctermfg = 255 },
  XynoFlameLib3 = { bg = "#5a6a82", fg = "#e6e6e6", ctermbg = 61, ctermfg = 255 },
}

local function highlights()
  for name, hl in pairs(PALETTE) do
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("force", hl, { default = true }))
  end
end

--- Where each frame stands: rows[depth] = { { node, col, width }, ... } in display columns. `top` spans the
--- whole width; the frames above it (when zoomed) span it too.
function M.layout(top, width)
  local rows = {}
  local chain = {}
  local n = top.parent
  while n and n.parent do
    table.insert(chain, 1, n)
    n = n.parent
  end
  for _, a in ipairs(chain) do
    rows[#rows + 1] = { { node = a, col = 0, width = width, above = true } }
  end
  local base = #rows
  -- every edge is rounded from its offset in samples, not from the parent's rounded width: the error does
  -- not add up down a deep stack, and a child never leaves its parent
  local whole = math.max(top.total, 1)
  local function column(samples)
    return math.floor(samples / whole * width + 0.5)
  end
  local function place(node, depth, start)
    local from, to = column(start), column(start + node.total)
    if to <= from then
      return
    end
    rows[depth] = rows[depth] or {}
    table.insert(rows[depth], { node = node, col = from, width = to - from })
    for _, c in ipairs(profiler.sorted_children(node)) do
      place(c, depth + 1, start)
      start = start + c.total
    end
  end
  if top.parent then
    place(top, base + 1, 0)
  else
    local start = 0
    for _, c in ipairs(profiler.sorted_children(top)) do
      place(c, 1, start)
      start = start + c.total
    end
  end
  return rows
end

--- The text of a cell of `width` columns: a thin left edge, the name, cut with … when it does not fit.
function M.label(name, width)
  if width < 3 then
    return "▏" .. string.rep(" ", width - 1)
  end
  local room = width - 1
  if vim.fn.strdisplaywidth(name) > room then
    name = vim.fn.strcharpart(name, 0, room - 1) .. "…"
    while vim.fn.strdisplaywidth(name) > room do
      name = vim.fn.strcharpart(name, 0, vim.fn.strchars(name) - 2) .. "…"
    end
  end
  return "▏" .. name .. string.rep(" ", room - vim.fn.strdisplaywidth(name))
end

local function hash(s)
  local h = 0
  for i = 1, #s do
    h = (h * 31 + s:byte(i)) % 1009
  end
  return h
end

--- Lines, highlights and cells ({ node, from, to } byte ranges per line) of the flame of `top`.
function M.render(profile, top, width)
  local rows = M.layout(top, width)
  local lines, marks, cells = {}, {}, {}
  for depth, segs in ipairs(rows) do
    table.sort(segs, function(a, b)
      return a.col < b.col
    end)
    local parts, col, byte = {}, 0, 0
    cells[depth] = {}
    for _, seg in ipairs(segs) do
      if seg.col > col then
        local gap = string.rep(" ", seg.col - col)
        parts[#parts + 1] = gap
        byte = byte + #gap
      end
      local text = M.label(seg.node.name, seg.width)
      local f = profile.funcs[seg.node.name]
      local own = seg.node.user or (f and f.user)
      local hl = (own and "XynoFlameUser" or "XynoFlameLib") .. (hash(seg.node.name) % 3 + 1)
      parts[#parts + 1] = text
      marks[#marks + 1] = { depth - 1, byte, byte + #text, hl }
      cells[depth][#cells[depth] + 1] = { node = seg.node, from = byte, to = byte + #text, col = seg.col }
      byte = byte + #text
      col = seg.col + seg.width
    end
    lines[depth] = table.concat(parts)
  end
  return lines, marks, cells
end

--- "name   total 40.0% (120ms)   self 5.0%   src/work.rs:5"
function M.describe(profile, node)
  local total = math.max(profile.tree.total, 1)
  local t = profiler.time(profile, node.total)
  local text = ("%s   total %.1f%%%s   self %.1f%%"):format(
    node.name,
    100 * node.total / total,
    t ~= "" and (" (" .. t .. ")") or "",
    100 * node.self / total
  )
  local f = profile.funcs[node.name]
  if f and f.path then
    local path = require("xyno_rust.fsutil").slash(vim.fn.fnamemodify(f.path, ":~:."))
    text = text .. ("   %s:%d"):format(path, f.line)
  end
  return text
end

--- Show the flame of `profile` in `win`; `back` is the list view's buffer.
function M.open(profile, win, back, title)
  highlights()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "xyno-flame"
  vim.api.nvim_buf_set_name(buf, "xyno-flame://" .. (title or "profile") .. "#" .. buf)
  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win][0].wrap = false
  vim.wo[win][0].number = false
  vim.wo[win][0].relativenumber = false
  vim.wo[win][0].signcolumn = "no"
  vim.wo[win][0].statuscolumn = ""
  vim.wo[win][0].foldcolumn = "0"
  vim.wo[win][0].list = false
  vim.wo[win][0].cursorline = false
  vim.wo[win][0].sidescrolloff = 0

  local top, cells = profile.tree, {}

  local function here()
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
      return nil
    end
    local row, col = unpack(vim.api.nvim_win_get_cursor(win))
    for _, c in ipairs(cells[row] or {}) do
      if col >= c.from and col < c.to then
        return c.node
      end
    end
  end
  local function info()
    local node = here()
    local text = node and M.describe(profile, node) or "<CR> zoom  <BS> out  o jump  b back  q close"
    vim.wo[win][0].winbar = " " .. text:gsub("%%", "%%%%")
  end
  local function draw()
    local width = vim.api.nvim_win_get_width(win)
    local lines, marks
    lines, marks, cells = M.render(profile, top, width)
    if #lines == 0 then
      lines = { "(no samples)" }
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, m in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end
  end
  local function focus(node)
    for row, list in pairs(cells) do
      for _, c in ipairs(list) do
        if c.node == node then
          -- past the edge glyph, onto the name
          pcall(vim.api.nvim_win_set_cursor, win, { row, math.min(c.from + 3, c.to - 1) })
          return info()
        end
      end
    end
    info()
  end
  draw()
  focus(profiler.sorted_children(profile.tree)[1])

  M.current = {
    buf = buf,
    win = win,
    here = here,
    cells = function()
      return cells
    end,
    top = function()
      return top
    end,
  }

  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "xyno-rust flame: " .. desc })
  end
  local function zoom()
    local node = here()
    if node then
      top = node
      draw()
      focus(node)
    end
  end
  local function out()
    local was = top
    if top.parent then
      top = top.parent
      draw()
      focus(was)
    end
  end
  map("<CR>", zoom, "zoom in")
  map("<2-LeftMouse>", zoom, "zoom in")
  map("<BS>", out, "zoom out")
  map("u", out, "zoom out")
  map("<RightMouse>", out, "zoom out")
  map("o", function()
    local node = here()
    if node then
      profiler.jump(node.name, profile.funcs[node.name])
    end
  end, "jump to source")
  local function leave()
    if vim.api.nvim_buf_is_valid(back) and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_buf(win, back)
    end
  end
  map("b", leave, "back to the lists")
  map("f", leave, "back to the lists")
  map("q", function()
    vim.cmd("close")
  end, "close")
  vim.api.nvim_create_autocmd("CursorMoved", { buffer = buf, callback = info })
  vim.api.nvim_create_autocmd("WinResized", {
    group = vim.api.nvim_create_augroup("xyno_flame_" .. buf, { clear = true }),
    callback = function()
      if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        draw()
        info()
      end
    end,
  })
  return buf
end

return M
