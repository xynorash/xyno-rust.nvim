-- An in-editor profile view: record a target under Linux perf, then browse hot functions, hot source
-- lines, the call tree (self and total), who calls a function, a flame view, and per-line heat in the
-- source buffers, with a jump from any of them to the line.
--
--   :RustProfile [file]          open `file`, or pick one of the profiles found under the project
--   :RustProfile record [name]   build a target and record it (profile_record.lua)
--   :RustProfile test            record the test under the cursor
--   :RustProfile heat | clear    show / hide the per-line heat of the last profile
--   :RustProfile stop            stop a running recording (the profile then opens)
--
-- Formats read (detected from the content, no external tool needed for these two):
--   * `perf script` output, with source lines when it has them (-F ...,srcline); what :RustProfile record
--     writes
--   * collapsed ("folded") stacks, one `a;b;c 123` line per distinct stack: the input of flamegraph.pl,
--     what inferno-collapse-* and `cargo flamegraph`'s folded files contain
--   * `perf.data` itself: converted with `perf script -i` (needs perf; the workspace must be trusted, because
--     perf parses a file that came with the repository)
-- NOT read: samply's JSON (it is symbolicated by `samply load` in a browser UI), callgrind, pprof.
--
-- Parsing is incremental (a time budget per slice), so a profile of tens of megabytes does not freeze the
-- editor. Counts are samples; with a clock event (task-clock, cpu-clock) they are also CPU time.
local uri_of = require("xyno_rust.uri")
local M = {}

M.MAX_BYTES = 512 * 1024 * 1024
M.BUDGET_NS = 8 * 1e6 -- one parsing slice

-- ----------------------------------------------------------------- names

--- A frame name as a human wants it: no `+0x1f` offset, no `::h0123456789abcdef` legacy hash.
function M.clean(name)
  name = name:gsub("%+0x%x+$", "")
  name = name:gsub("::h%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x$", "")
  name = vim.trim(name)
  if name == "" then
    return "[unknown]"
  end
  return (name:gsub("[;\31]", ":"))
end

-- ----------------------------------------------------------------- formats

--- "collapsed" | "perf" | nil, from the first lines.
function M.detect(text)
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do -- a file that went through Windows has CRLF ends
    lines[#lines + 1] = line
    if #lines >= 60 then
      break
    end
  end
  for _, line in ipairs(lines) do
    if line:match("^%s+%x+%s+%S.*") and line:match("%(.-%)%s*$") then
      return "perf"
    end
  end
  for _, line in ipairs(lines) do
    if line:match("^%S.* %d+$") and not line:match("^#") then
      return "collapsed"
    end
  end
  return nil
end

--- Incremental parser: `parse_start(text, kind)` returns an object whose `:step(budget_ns)` returns true when
--- done; `.stacks` maps "root;...;leaf" to a count. A frame with a source line is
--- "name\31file\31line\31inlined" inside the key, one without is just its name.
local Parser = {}
Parser.__index = Parser

function M.parse_start(text, kind)
  return setmetatable(
    { text = text, kind = kind, pos = 1, stacks = {}, samples = 0, frames = nil, bad = 0, period = 0, timed = 0 },
    Parser
  )
end

local function token(f)
  if not f.file and not f.inl then
    return f.name
  end
  return table.concat({ f.name, (f.file or ""):gsub("[;\31]", ":"), f.line or 0, f.inl and 1 or 0 }, "\31")
end

function Parser:flush()
  local f = self.frames
  if f and #f > 0 then
    -- the outermost "[unknown]" frames are the unwinder running off the stack's end, not callers
    local last = #f
    while last > 1 and f[last].name == "[unknown]" do
      last = last - 1
    end
    -- callee first in perf script: reverse into root -> leaf
    local rev = {}
    for i = last, 1, -1 do
      rev[#rev + 1] = token(f[i])
    end
    local key = table.concat(rev, ";")
    self.stacks[key] = (self.stacks[key] or 0) + 1
    self.samples = self.samples + 1
  end
  self.frames = nil
end

--- "sym (dso)" of a frame line. The symbol may itself hold parentheses (`fn() -> ()`), a dso is a path,
--- a [bracketed] pseudo file, or the word "inlined".
local function frame(line)
  local rest = line:match("^%s+%x+%s+(.-)%s*$")
  if not rest then
    return nil
  end
  local sym, dso = rest:match("^(.-)%s%((/.*)%)$")
  if not sym then
    sym, dso = rest:match("^(.*)%s%((%[[^%]]*%])%)$")
  end
  if not sym then
    sym, dso = rest:match("^(.*)%s%((inlined)%)$")
  end
  if not sym then
    sym, dso = rest:match("^(.*)%s%(([^()]*)%)$")
  end
  if not sym then
    -- `perf script --inline -F ...` prints inlined frames without a dso
    return { name = M.clean(rest), inl = true }
  end
  return { name = M.clean(sym), inl = dso == "inlined" or nil }
end

function Parser:line(line)
  if self.kind == "collapsed" then
    local stack, c = line:match("^(.-)%s+(%d+)%s*$")
    if stack and stack ~= "" then
      local parts = {}
      for fr in stack:gmatch("[^;]+") do
        parts[#parts + 1] = M.clean(fr)
      end
      local key = table.concat(parts, ";")
      local w = tonumber(c)
      self.stacks[key] = (self.stacks[key] or 0) + w
      self.samples = self.samples + w
    elseif line:match("%S") and not line:match("^#") then
      self.bad = self.bad + 1
    end
    return
  end
  if line:match("^%s*$") then
    return self:flush()
  end
  if not line:match("^%s") then
    self:flush()
    self.frames = {} -- header of a sample: "comm tid time: period event:"
    local period, event = line:match("%s(%d+)%s+(%S+):%s*$")
    if period and event:find("clock", 1, true) then
      self.period = self.period + tonumber(period)
      self.timed = self.timed + 1
    end
    return
  end
  -- "  path:line" or "  path:line (inlined)": where the frame above is
  local file, lnum, inl = line:match("^  (%S.-):(%d+)(.*)$")
  local last = self.frames and self.frames[#self.frames]
  if file and last and (inl == "" or inl == " (inlined)") then
    if tonumber(lnum) > 0 and file ~= "??" then
      last.file, last.line = file, tonumber(lnum)
    end
    last.inl = last.inl or inl ~= "" or nil
    return
  end
  local fr = frame(line)
  if fr then
    self.frames = self.frames or {}
    self.frames[#self.frames + 1] = fr
  end
end

function Parser:step(budget_ns)
  local t0 = vim.uv.hrtime()
  local text = self.text
  local n = #text
  local count = 0
  while self.pos <= n do
    local e = text:find("\n", self.pos, true) or n + 1
    local line = text:sub(self.pos, e - 1)
    if line:byte(-1) == 13 then
      line = line:sub(1, -2) -- CRLF
    end
    self.pos = e + 1
    self:line(line)
    count = count + 1
    if count % 256 == 0 and budget_ns and vim.uv.hrtime() - t0 > budget_ns then
      return false
    end
  end
  if self.kind ~= "collapsed" then
    self:flush()
  end
  return true
end

--- The profile of a finished parser.
function M.finish(parser, opts)
  opts = vim.tbl_extend("keep", opts or {}, { unit_ns = parser.timed > 0 and parser.period / parser.timed or nil })
  return M.build(parser.stacks, parser.samples, parser.kind, opts)
end

--- Parse everything at once (specs, small inputs).
function M.parse(text, kind, opts)
  kind = kind or M.detect(text)
  if not kind then
    return nil, "not a perf script or collapsed-stacks profile"
  end
  local p = M.parse_start(text, kind)
  p:step(nil)
  return M.finish(p, opts)
end

-- ------------------------------------------------------------- aggregation

---@class XynoProfile
---@field samples integer
---@field kind string
---@field funcs table<string, { self: integer, total: integer, path?: string, line?: integer }>
---@field tree table
---@field lines table<string, table<integer, { self: integer, total: integer }>>  by resolved path
---@field unit_ns? number  nanoseconds one sample stands for (clock events)

--- Resolves a source path of the profile: absolute, or relative to the workspace `root`; nil when there is
--- no such file. The second result says whether it is the workspace's own code.
local function resolver(root)
  local cache = {}
  root = root and vim.fs.normalize(vim.uv.fs_realpath(root) or root)
  return function(file)
    local c = cache[file]
    if not c then
      local p = file
      if not (p:sub(1, 1) == "/" or p:match("^%a:[/\\]")) then
        p = root and (root .. "/" .. p) or nil
      end
      local real = p and vim.uv.fs_realpath(p)
      real = real and vim.fs.normalize(real)
      local user = false
      if real and root and real:sub(1, #root + 1) == root .. "/" then
        local rest = real:sub(#root + 1)
        user = not rest:find("/target/", 1, true) and not rest:find("/.cargo/", 1, true)
      end
      c = { real, user }
      cache[file] = c
    end
    return c[1], c[2]
  end
end

--- Build a profile from the parser's stacks.
---@param opts? { root?: string, fold?: boolean, unit_ns?: number }  fold (default true): inlined frames that
---  are not workspace code (`<u64>::wrapping_add`, iterator adapters) count as the line that called them
function M.build(stacks, samples, kind, opts)
  opts = opts or {}
  local fold = opts.fold ~= false
  local resolve = resolver(opts.root)
  local root = { name = "(all)", total = 0, self = 0, children = {}, depth = 0 }
  local funcs, lines = {}, {}
  local tokens = {}
  local function decode(tok)
    local t = tokens[tok]
    if not t then
      local name, file, line, inl = tok:match("^(.-)\31(.-)\31(%d+)\31(%d)$")
      if name then
        t = { name = name, inl = inl == "1" }
        if file ~= "" and tonumber(line) > 0 then
          local path, user = resolve(file)
          t.path, t.line, t.user = path, tonumber(line), user
          t.external = not user
        end
      else
        t = { name = tok }
      end
      tokens[tok] = t
    end
    return t
  end
  local function at_line(path, line)
    local f = lines[path]
    if not f then
      f = {}
      lines[path] = f
    end
    local l = f[line]
    if not l then
      l = { self = 0, total = 0 }
      f[line] = l
    end
    return l
  end
  local paths = {} -- { names root -> leaf, count } after folding, for callers()
  for key, c in pairs(stacks) do
    local frames, names = {}, {}
    for tok in key:gmatch("[^;]+") do
      local t = decode(tok)
      if not (fold and t.inl and t.external) then
        frames[#frames + 1] = t
        names[#names + 1] = t.name
      end
    end
    paths[#paths + 1] = { names, c }
    local seen, seen_line = {}, {}
    local node = root
    node.total = node.total + c
    for i, t in ipairs(frames) do
      local fr = t.name
      local ch = node.children[fr]
      if not ch then
        ch = { name = fr, total = 0, self = 0, children = {}, depth = node.depth + 1, parent = node }
        node.children[fr] = ch
      end
      ch.total = ch.total + c
      ch.user = ch.user or t.user or nil
      node = ch
      local f = funcs[fr]
      if not f then
        f = { self = 0, total = 0, at = {} }
        funcs[fr] = f
      end
      if not seen[fr] then
        seen[fr] = true
        f.total = f.total + c
      end
      if t.path then
        f.user = f.user or t.user or nil
        local k = t.line .. "\31" .. t.path
        local a = f.at[k]
        if not a then
          a = { path = t.path, line = t.line, self = 0, total = 0 }
          f.at[k] = a
        end
        a.total = a.total + c
        if i == #frames then
          a.self = a.self + c
        end
        if t.user and not seen_line[k] then
          seen_line[k] = true
          local l = at_line(t.path, t.line)
          l.total = l.total + c
        end
      end
    end
    local leaf = frames[#frames]
    if leaf then
      node.self = node.self + c
      funcs[leaf.name].self = funcs[leaf.name].self + c
      if leaf.user then
        local l = at_line(leaf.path, leaf.line)
        l.self = l.self + c
      end
    end
  end
  -- where to jump for a function: the line it spends most in
  for _, f in pairs(funcs) do
    local best
    for _, a in pairs(f.at) do
      if
        not best
        or a.self > best.self
        or (a.self == best.self and (a.total > best.total or (a.total == best.total and a.line < best.line)))
      then
        best = a
      end
    end
    if best then
      f.path, f.line = best.path, best.line
    end
    f.at = nil
  end
  return {
    samples = samples or root.total,
    kind = kind,
    funcs = funcs,
    tree = root,
    lines = lines,
    stacks = stacks,
    paths = paths,
    unit_ns = opts.unit_ns,
    root = opts.root,
    fold = fold,
  }
end

--- The source lines with most samples (own code only).
function M.hot_lines(profile, n)
  local list = {}
  for path, f in pairs(profile.lines or {}) do
    for line, l in pairs(f) do
      list[#list + 1] = { path = path, line = line, self = l.self, total = l.total }
    end
  end
  table.sort(list, function(a, b)
    if a.self ~= b.self then
      return a.self > b.self
    end
    if a.total ~= b.total then
      return a.total > b.total
    end
    if a.path ~= b.path then
      return a.path < b.path
    end
    return a.line < b.line
  end)
  if n and #list > n then
    return vim.list_slice(list, 1, n)
  end
  return list
end

--- The inverted tree of one function: its callers, their callers, ... (`total` is the samples that went
--- through that chain).
function M.callers(profile, name)
  local root = { name = name, total = 0, self = 0, children = {}, depth = 0, open = true }
  for _, path in ipairs(profile.paths) do
    local frames, c = path[1], path[2]
    local at
    for i = #frames, 1, -1 do
      if frames[i] == name then
        at = i
        break
      end
    end
    if at then
      local node = root
      node.total = node.total + c
      for i = at - 1, 1, -1 do
        local fr = frames[i]
        local ch = node.children[fr]
        if not ch then
          ch = { name = fr, total = 0, self = 0, children = {}, depth = node.depth + 1, parent = node }
          node.children[fr] = ch
        end
        ch.total = ch.total + c
        ch.open = ch.depth < 3
        node = ch
      end
    end
  end
  return root
end

--- The n hottest functions by self samples (ties: total, then name).
function M.hot(profile, n)
  local list = {}
  for name, f in pairs(profile.funcs) do
    list[#list + 1] = { name = name, self = f.self, total = f.total }
  end
  table.sort(list, function(a, b)
    if a.self ~= b.self then
      return a.self > b.self
    end
    if a.total ~= b.total then
      return a.total > b.total
    end
    return a.name < b.name
  end)
  if n and #list > n then
    return vim.list_slice(list, 1, n)
  end
  return list
end

local function sorted_children(node)
  local out = {}
  for _, c in pairs(node.children) do
    out[#out + 1] = c
  end
  table.sort(out, function(a, b)
    if a.total ~= b.total then
      return a.total > b.total
    end
    return a.name < b.name
  end)
  return out
end
M.sorted_children = sorted_children

--- Open the nodes that carry at least `min` of the samples, down to `depth`.
function M.auto_open(profile, min, depth)
  local total = math.max(profile.tree.total, 1)
  local function go(node)
    node.open = node.depth < depth and (node.total / total >= min) and next(node.children) ~= nil
    for _, c in pairs(node.children) do
      go(c)
    end
  end
  go(profile.tree)
end

-- --------------------------------------------------------------- rendering

local function pct(x, total)
  return total > 0 and 100 * x / total or 0
end

--- "1.23s" / "45ms" for `count` samples of a clock profile, "" otherwise.
function M.time(profile, count)
  if not profile.unit_ns then
    return ""
  end
  local ms = count * profile.unit_ns / 1e6
  if ms >= 1000 then
    return ("%.2fs"):format(ms / 1000)
  end
  return ms >= 10 and ("%.0fms"):format(ms) or ("%.1fms"):format(ms)
end

local function rel(path)
  return require("xyno_rust.fsutil").slash(vim.fn.fnamemodify(path, ":~:."))
end

--- Lines of the view and, per line, what it stands for: { kind = "hot"|"line"|"node", name, node, path, line }.
function M.render(profile, opts)
  opts = opts or {}
  local total = math.max(profile.tree.total, 1)
  local lines, meta = {}, {}
  local function add(text, m)
    lines[#lines + 1] = text
    meta[#lines] = m or {}
  end
  local function time(count)
    local t = count > 0 and M.time(profile, count) or ""
    return t == "" and "" or ("  " .. t)
  end
  local head = ("Profile: %s   %d samples   (%s)"):format(
    opts.title or "?",
    profile.samples,
    profile.kind == "perf" and "perf script" or "collapsed stacks"
  )
  add(head .. time(profile.tree.total))
  add("<CR> fold/jump o jump i callers f flame H heat I inline R again q close")
  add("")
  local function func(name)
    local f = profile.funcs[name]
    return f and f.path and { path = f.path, line = f.line } or {}
  end
  if opts.show_hot ~= false then
    add("Hot functions (self time)", { kind = "head" })
    add(("%7s %7s  %s"):format("self", "total", "function"), { kind = "head" })
    for _, f in ipairs(M.hot(profile, opts.top or 25)) do
      add(
        ("%6.1f%% %6.1f%%  %s"):format(pct(f.self, total), pct(f.total, total), f.name) .. time(f.self),
        vim.tbl_extend("force", func(f.name), { kind = "hot", name = f.name, self = f.self })
      )
    end
    add("")
    local hot = M.hot_lines(profile, opts.top_lines or 10)
    if #hot > 0 then
      add("Hot lines (self time)", { kind = "head" })
      for _, l in ipairs(hot) do
        add(
          ("%6.1f%% %6.1f%%  %s:%d"):format(pct(l.self, total), pct(l.total, total), rel(l.path), l.line)
            .. time(l.self),
          { kind = "line", path = l.path, line = l.line }
        )
      end
      add("")
    end
  end
  local function walk(node, indent, of)
    for _, c in ipairs(sorted_children(node)) do
      local mark = next(c.children) and (c.open and "▾ " or "▸ ") or "  "
      add(
        ("%6.1f%% %s%s%s"):format(pct(c.total, of), indent, mark, c.name)
          .. (c.self > 0 and (" (self %.1f%%)"):format(pct(c.self, total)) or "")
          .. time(c.total),
        vim.tbl_extend("force", func(c.name), { kind = "node", name = c.name, node = c, self = c.self })
      )
      if c.open then
        walk(c, indent .. "  ", of)
      end
    end
  end
  if opts.callers then
    local c = opts.callers
    add(("Callers of %s (share of its %d samples; i hides)"):format(c.name, c.total), { kind = "head" })
    walk(c, "", math.max(c.total, 1))
    add("")
  end
  add("Call tree (total time, callers above callees)", { kind = "head" })
  walk(profile.tree, "", total)
  return lines, meta
end

-- ------------------------------------------------------------------ jumping

--- The identifier to look up for a frame name: last path segment that is a name (not a closure / impl).
function M.symbol_of(name)
  local segs = {}
  -- split on :: outside <...> and {{...}}
  local depth, cur = 0, {}
  local i = 1
  while i <= #name do
    local c = name:sub(i, i)
    if c == "<" or c == "{" or c == "(" or c == "[" then
      depth = depth + 1
    elseif c == ">" or c == "}" or c == ")" or c == "]" then
      depth = math.max(depth - 1, 0)
    end
    if depth == 0 and name:sub(i, i + 1) == "::" then
      segs[#segs + 1] = table.concat(cur)
      cur = {}
      i = i + 1
    else
      cur[#cur + 1] = c
    end
    i = i + 1
  end
  segs[#segs + 1] = table.concat(cur)
  for j = #segs, 1, -1 do
    local s = segs[j]
    if s:match("^[%a_][%w_]*$") then
      return s, segs[j - 1] and segs[j - 1]:match("^[%a_][%w_]*$") and segs[j - 1] or nil
    end
  end
end

--- workspace/symbol through the first Rust client; `cb(items)` with LSP SymbolInformation. Specs replace it.
function M.workspace_symbols(query, cb)
  local clients = vim.lsp.get_clients({ name = "rust-analyzer" })
  local client = clients[1]
  if not client then
    return cb(nil, "rust-analyzer is not running")
  end
  client:request("workspace/symbol", { query = query }, function(err, res)
    cb(res, err and err.message)
  end)
end

--- A window to show source in: an ordinary file window of this tab, else a new split left of the view.
local function source_window()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(w)
    if vim.bo[buf].buftype == "" and vim.api.nvim_win_get_config(w).relative == "" then
      return vim.api.nvim_set_current_win(w)
    end
  end
  vim.cmd("topleft vnew")
end

function M.open_at(path, line, col)
  source_window()
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local n = vim.api.nvim_buf_line_count(0)
  if not col then
    col = #(vim.api.nvim_get_current_line():match("^%s*") or "")
    pcall(vim.api.nvim_win_set_cursor, 0, { math.min(line, n), 0 })
    col = #(vim.api.nvim_get_current_line():match("^%s*") or "")
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { math.min(line, n), col })
  vim.cmd("normal! zvzz")
end

--- To the source of a frame: its recorded line when the profile has one, else by symbol name.
function M.jump(name, at)
  if at and at.path and vim.uv.fs_stat(at.path) then
    return M.open_at(at.path, at.line or 1)
  end
  if not name then
    return
  end
  local sym, container = M.symbol_of(name)
  if not sym then
    return vim.notify(("xyno-rust: no source location for %q"):format(name), vim.log.levels.INFO)
  end
  M.workspace_symbols(sym, function(res, err)
    vim.schedule(function()
      local hits = {}
      for _, s in ipairs(res or {}) do
        if s.name == sym then
          hits[#hits + 1] = s
        end
      end
      if #hits == 0 then
        return vim.notify(
          ("xyno-rust: %q not found in the workspace%s"):format(sym, err and (" (" .. err .. ")") or ""),
          vim.log.levels.INFO
        )
      end
      if container then
        local pref = vim.tbl_filter(function(s)
          return s.containerName == container
        end, hits)
        if #pref > 0 then
          hits = pref
        end
      end
      local function go(s)
        local loc = s.location
        M.open_at(uri_of.to_fname(loc.uri), loc.range.start.line + 1, loc.range.start.character)
      end
      if #hits == 1 then
        return go(hits[1])
      end
      vim.ui.select(hits, {
        prompt = ("%s: %d matches"):format(sym, #hits),
        format_item = function(s)
          return ("%s  %s:%d"):format(
            s.containerName or "",
            vim.fn.fnamemodify(uri_of.to_fname(s.location.uri), ":~:."),
            s.location.range.start.line + 1
          )
        end,
      }, function(s)
        if s then
          go(s)
        end
      end)
    end)
  end)
end

-- --------------------------------------------------------------------- view

local ns = vim.api.nvim_create_namespace("xyno_profile")

local function paint(buf, lines, meta)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for i, m in ipairs(meta) do
    if m.kind == "head" then
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { line_hl_group = "Title" })
    elseif m.kind == "hot" or m.kind == "node" or m.kind == "line" then
      local p = tonumber(lines[i]:match("^%s*([%d%.]+)%%")) or 0
      vim.api.nvim_buf_set_extmark(
        buf,
        ns,
        i - 1,
        0,
        { end_col = 7, hl_group = p >= 25 and "DiagnosticError" or p >= 10 and "DiagnosticWarn" or "Comment" }
      )
    end
  end
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { line_hl_group = "Comment" })
  vim.api.nvim_buf_set_extmark(buf, ns, 1, 0, { line_hl_group = "Comment" })
end

--- Show a profile in a new window. Returns the buffer.
---@param profile XynoProfile
function M.show(profile, title)
  M.auto_open(profile, 0.05, 12)
  local state = { show_hot = true }
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide" -- the flame view takes its place for a while
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "xyno-profile"
  vim.api.nvim_buf_set_name(buf, "xyno-profile://" .. (title or "profile") .. "#" .. buf)
  -- one view per tab: a new recording takes the old view's place
  local win
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local ft = vim.bo[vim.api.nvim_win_get_buf(w)].filetype
    if ft == "xyno-profile" or ft == "xyno-flame" then
      win = w
      break
    end
  end
  if win then
    local old = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_buf(win, buf)
    pcall(vim.api.nvim_buf_delete, old, { force = true })
    vim.wo[win][0].winbar = ""
  else
    vim.cmd("botright vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  end
  vim.api.nvim_win_set_width(win, math.min(math.max(80, math.floor(vim.o.columns * 0.45)), vim.o.columns - 20))
  vim.wo[win][0].wrap = false
  vim.wo[win][0].number = false
  vim.wo[win][0].relativenumber = false
  vim.wo[win][0].signcolumn = "no"
  vim.wo[win][0].statuscolumn = ""
  vim.wo[win][0].cursorline = true
  vim.api.nvim_create_autocmd("WinClosed", {
    group = vim.api.nvim_create_augroup("xyno_profile_view_" .. win, { clear = true }),
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.schedule(function()
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end)
    end,
  })
  local meta
  local view = { profile = profile, state = state }
  local function redraw(keep)
    local cur = keep and vim.api.nvim_win_get_cursor(win)
    local lines
    lines, meta = M.render(view.profile, { title = title, show_hot = state.show_hot, callers = state.callers })
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    paint(buf, lines, meta)
    if cur then
      pcall(vim.api.nvim_win_set_cursor, win, { math.min(cur[1], #lines), 0 })
    end
  end
  redraw()
  view.redraw = redraw
  view.meta = function()
    return meta
  end
  M._views = M._views or {}
  M._views[buf] = view
  local function at()
    return meta[vim.api.nvim_win_get_cursor(0)[1]] or {}
  end
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "xyno-rust profile: " .. desc })
  end
  local function toggle()
    local m = at()
    if m.kind == "node" and next(m.node.children) then
      m.node.open = not m.node.open
      redraw(true)
    elseif m.name or m.path then
      M.jump(m.name, m)
    end
  end
  map("<CR>", toggle, "fold / jump")
  map("<Tab>", toggle, "fold / jump")
  map("<2-LeftMouse>", toggle, "fold / jump")
  map("o", function()
    local m = at()
    if m.name or m.path then
      M.jump(m.name, m)
    end
  end, "jump to source")
  map("E", function()
    local function all(n)
      n.open = next(n.children) ~= nil
      for _, c in pairs(n.children) do
        all(c)
      end
    end
    all(view.profile.tree)
    redraw(true)
  end, "expand all")
  map("C", function()
    local function none(n)
      n.open = false
      for _, c in pairs(n.children) do
        none(c)
      end
    end
    none(view.profile.tree)
    redraw(true)
  end, "collapse all")
  map("t", function()
    state.show_hot = not state.show_hot
    redraw()
  end, "toggle the hot list")
  map("i", function()
    local m = at()
    if m.name and not (state.callers and state.callers.name == m.name) then
      state.callers = M.callers(view.profile, m.name)
    else
      state.callers = nil
    end
    redraw(true)
    if state.callers then
      for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if l:find("^Callers of ") then
          pcall(vim.api.nvim_win_set_cursor, win, { i, 0 })
          vim.cmd("normal! zt")
          break
        end
      end
    end
  end, "callers of the function")
  map("I", function()
    local p = view.profile
    view.profile = M.build(p.stacks, p.samples, p.kind, { root = p.root, unit_ns = p.unit_ns, fold = not p.fold })
    M.auto_open(view.profile, 0.05, 12)
    state.callers = nil
    redraw()
    vim.notify(
      "xyno-rust: inlined std / library frames " .. (view.profile.fold and "folded into their callers" or "shown")
    )
  end, "fold / show inlined library frames")
  map("H", function()
    require("xyno_rust.profile_heat").toggle(view.profile)
  end, "per-line heat in the source")
  map("f", function()
    require("xyno_rust.profile_flame").open(view.profile, win, buf, title)
  end, "flame view")
  map("R", function()
    require("xyno_rust.profile_record").again()
  end, "record again")
  map("q", function()
    vim.cmd("close")
  end, "close")
  return buf
end

-- ------------------------------------------------------------------ loading

--- The workspace relative source paths of a profile are resolved against.
function M.root_of(path)
  local ok, root = pcall(function()
    local rc = require("xyno_rust.rust_context")
    return rc.root(path, { nowait = true }) or rc.root(vim.uv.cwd(), { nowait = true })
  end)
  return ok and root or vim.uv.cwd()
end

--- The arguments that turn a perf.data into the text this module reads, source lines included.
function M.script_args(path)
  return {
    "perf",
    "script",
    "-i",
    path,
    "--inline",
    "--full-source-path",
    "-F",
    "comm,tid,time,period,event,ip,sym,dso,srcline",
  }
end

--- Read a profile file and show it. `perf.data` goes through `perf script` (trust-gated).
---@param path string
---@param cb? fun(profile: XynoProfile?, err: string?)  called instead of showing (specs)
---@param opts? { root?: string }
function M.open_file(path, cb, opts)
  opts = opts or {}
  path = vim.fs.normalize(path)
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= "file" then
    return vim.notify(("xyno-rust: %s is not a file"):format(path), vim.log.levels.ERROR)
  end
  if st.size > M.MAX_BYTES then
    return vim.notify(("xyno-rust: %s is larger than %d MB"):format(path, M.MAX_BYTES / 1048576), vim.log.levels.ERROR)
  end
  local title = vim.fn.fnamemodify(path, ":t")
  local function from_text(text)
    local kind = M.detect(text)
    if not kind then
      local msg = ("%s is neither perf script output nor collapsed stacks (samply JSON is not read: use `samply load`)"):format(
        title
      )
      if cb then
        return cb(nil, msg)
      end
      return vim.notify("xyno-rust: " .. msg, vim.log.levels.ERROR)
    end
    local parser = M.parse_start(text, kind)
    local function slice()
      if parser:step(M.BUDGET_NS) then
        local profile = M.finish(parser, { root = opts.root or M.root_of(path) })
        profile.mtime = st.mtime.sec -- to tell when a source file is newer than what was measured
        if profile.tree.total == 0 then
          local msg = title .. " holds no samples"
          if cb then
            return cb(nil, msg)
          end
          return vim.notify("xyno-rust: " .. msg, vim.log.levels.WARN)
        end
        if cb then
          return cb(profile)
        end
        M.show(profile, title)
        require("xyno_rust.profile_heat").show(profile)
      else
        vim.defer_fn(slice, 1)
      end
    end
    slice()
  end
  local fd = io.open(path, "rb")
  if not fd then
    return vim.notify("xyno-rust: cannot read " .. path, vim.log.levels.ERROR)
  end
  local head = fd:read(8)
  if head == "PERFILE2" then
    fd:close()
    if vim.fn.executable("perf") ~= 1 then
      return vim.notify("xyno-rust: perf.data needs the `perf` tool to be read (perf script)", vim.log.levels.ERROR)
    end
    local root = require("xyno_rust.rust_context").root(path, { nowait = true }) or vim.fs.dirname(path)
    return require("xyno_rust.trust").require(root, "perf script on " .. title, function(go)
      if not go then
        return
      end
      vim.system(M.script_args(path), { text = true, timeout = 120000 }, function(r)
        vim.schedule(function()
          if r.code ~= 0 then
            local msg = "perf script failed: " .. vim.trim((r.stderr or ""):sub(1, 300))
            if cb then
              return cb(nil, msg)
            end
            return vim.notify("xyno-rust: " .. msg, vim.log.levels.ERROR)
          end
          from_text(r.stdout or "")
        end)
      end)
    end)
  end
  fd:seek("set", 0)
  local text = fd:read("*a")
  fd:close()
  from_text(text)
end

local NAMES = { "%.folded$", "%.collapsed$", "%.perf$", "^perf%.script$", "^perf%.data$", "%.stacks$" }

--- Profile files worth offering, newest first: the output of the "perf" run profiler, then loose files
--- named like profiles in the project root and target/.
function M.find(root)
  local out = {}
  local function scan(dir, depth)
    local h = vim.uv.fs_scandir(dir)
    while h do
      local name, typ = vim.uv.fs_scandir_next(h)
      if not name then
        break
      end
      local p = dir .. "/" .. name
      if typ == "file" then
        for _, pat in ipairs(NAMES) do
          if name:find(pat) then
            local st = vim.uv.fs_stat(p)
            out[#out + 1] = { path = p, mtime = st and st.mtime.sec or 0, size = st and st.size or 0 }
            break
          end
        end
      elseif
        typ == "directory"
        and depth < 2
        and (name == "target" or name == "xyno-profile" or name == "profile" or name == "profiles")
      then
        scan(p, depth + 1)
      end
    end
  end
  scan(root, 0)
  table.sort(out, function(a, b)
    return a.mtime > b.mtime
  end)
  return out
end

M.SUBCOMMANDS = { "record", "test", "heat", "clear", "stop" }

function M.command(args)
  local a = vim.trim(args or "")
  local word, rest = a:match("^(%S+)%s*(.*)$")
  if word == "record" then
    return require("xyno_rust.profile_record").command(rest)
  elseif word == "test" and rest == "" then
    return require("xyno_rust.profile_record").test()
  elseif word == "stop" and rest == "" then
    return require("xyno_rust.profile_record").stop()
  elseif word == "heat" and rest == "" then
    return require("xyno_rust.profile_heat").toggle()
  elseif word == "clear" and rest == "" then
    return require("xyno_rust.profile_heat").clear()
  end
  if a ~= "" then
    return M.open_file(vim.fn.expand(a))
  end
  local rc = require("xyno_rust.rust_context")
  rc.root_async(nil, function(root)
    root = root or vim.uv.cwd()
    local found = M.find(root)
    if #found == 0 then
      return vim.notify(
        "xyno-rust: no profile found under "
          .. root
          .. " (perf.data, perf.script, *.perf, *.folded, *.collapsed; make one with :RustProfile record, or open a file with :RustProfile <file>)",
        vim.log.levels.INFO
      )
    end
    if #found == 1 then
      return M.open_file(found[1].path)
    end
    vim.ui.select(found, {
      prompt = "Profile",
      format_item = function(f)
        return ("%s  (%s, %d KB)"):format(rel(f.path), os.date("%Y-%m-%d %H:%M", f.mtime), f.size / 1024)
      end,
    }, function(f)
      if f then
        M.open_file(f.path)
      end
    end)
  end)
end

--- Completion of :RustProfile: the subcommands, then files.
function M.complete(lead)
  local out = vim.tbl_filter(function(c)
    return c:sub(1, #lead) == lead
  end, M.SUBCOMMANDS)
  vim.list_extend(out, vim.fn.getcompletion(lead, "file"))
  return out
end

function M.setup(opts)
  if opts and opts.commands == false then
    return
  end
  vim.api.nvim_create_user_command("RustProfile", function(a)
    M.command(a.args)
  end, {
    nargs = "?",
    complete = function(lead)
      return M.complete(lead)
    end,
    desc = "Profile: record, hot functions, call tree, flame view, per-line heat",
  })
end

return M
