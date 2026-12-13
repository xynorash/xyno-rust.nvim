-- The profile view on a profile really recorded with perf (tests/fixtures/profiles/hotpath.perf, of
-- tests/fixtures/hotpath; absolute paths rewritten): source lines, inlined std frames, the hot lines,
-- callers, the flame view and the per-line heat.
local H = require("xyno_rust_test.helpers")
require("xyno_rust").setup()
local P = require("xyno_rust.profiler")
local F = require("xyno_rust.profile_flame")
local Heat = require("xyno_rust.profile_heat")

after_each(function()
  Heat.clear()
  pcall(vim.cmd, "silent! only")
  pcall(vim.cmd, "silent! %bwipeout!")
  vim.o.columns = 160
  vim.o.lines = 50
end)

local function fixture()
  vim.o.columns = 160
  vim.o.lines = 50
  local dir = H.fixture("hotpath")
  local text = table.concat(vim.fn.readfile(H.fixtures .. "/profiles/hotpath.perf"), "\n")
  return dir, text
end

local function load(opts)
  local dir, text = fixture()
  local p = assert(P.parse(text, nil, vim.tbl_extend("force", { root = dir }, opts or {})))
  -- the profile keys its files in one spelling (forward slashes on Windows too)
  local real = vim.fs.normalize(vim.uv.fs_realpath(dir))
  return p, dir, real .. "/src/work.rs", real .. "/src/main.rs"
end

local function samples_of(text)
  local n = 0
  for _ in ("\n" .. text):gmatch("\n%S[^\n]*task%-clock:u:") do
    n = n + 1
  end
  return n
end

local function text_of(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false), "\n")
end

describe("a real perf script with source lines", function()
  it("keeps names that hold parentheses, drops the frames above the stack's end, knows the time", function()
    local p = load()
    local _, raw = fixture()
    H.eq(samples_of(raw), p.samples)
    H.ok(p.funcs["std::sys::backtrace::__rust_begin_short_backtrace::<fn(), ()>"], vim.inspect(vim.tbl_keys(p.funcs)))
    H.eq(p.samples, p.tree.children["main"].total, "main is the one root: no [unknown] frames above it")
    H.eq(1, vim.tbl_count(p.tree.children))
    -- task-clock at 499 Hz: one sample stands for about 2 ms
    H.ok(p.unit_ns > 1.9e6 and p.unit_ns < 2.1e6, p.unit_ns)
  end)

  it("self and total per function, inlined std frames counted as the calling line", function()
    local p, _, work, main = load()
    local spin, m = p.funcs["hotpath::work::spin"], p.funcs["hotpath::main"]
    H.is_nil(p.funcs["<u64>::wrapping_mul"])
    H.eq(p.samples, m.total)
    H.ok(spin.self > p.samples / 4)
    H.eq({ work, 5 }, { spin.path, spin.line })
    H.eq(main, m.path)
    local all = load({ fold = false })
    H.ok(all.funcs["<u64>::wrapping_mul"].self > 0, "shown with fold = false")
    H.ok(all.funcs["hotpath::work::spin"].self < spin.self)
  end)

  it("per line: self is the line's own machine code, total includes what it calls", function()
    local p, _, work, main = load()
    local mul = p.lines[work][5]
    H.ok(mul.self > p.samples / 4, vim.inspect(p.lines[work]))
    local call = p.lines[main][6] -- acc.wrapping_add(work::spin(i))
    H.ok(call.total > call.self, vim.inspect(call))
    H.ok(call.total >= mul.total)
    for path in pairs(p.lines) do
      H.ok(path == work or path == main, "only the workspace's own lines: " .. path)
    end
    local hot = P.hot_lines(p, 3)
    H.eq({ work, 5 }, { hot[1].path, hot[1].line })
  end)

  it("callers of a function form an inverted tree", function()
    local p = load()
    local c = P.callers(p, "hotpath::work::spin")
    H.eq(p.funcs["hotpath::work::spin"].total, c.total)
    local first = P.sorted_children(c)
    H.eq(1, #first)
    H.eq("hotpath::main", first[1].name)
    H.ok(first[1].children["std::sys::backtrace::__rust_begin_short_backtrace::<fn(), ()>"])
  end)
end)

describe("a profile file under target/", function()
  it("finds its sources whatever the current directory is", function()
    local dir = H.fixture("hotpath")
    vim.fn.mkdir(dir .. "/target/xyno-profile", "p")
    local file = dir .. "/target/xyno-profile/x.perf"
    assert(vim.uv.fs_copyfile(H.fixtures .. "/profiles/hotpath.perf", file))
    vim.cmd("cd " .. vim.fn.fnameescape(H.tmpdir()))
    local profile
    P.open_file(file, function(p, err)
      H.is_nil(err)
      profile = p
    end)
    H.wait_for(function()
      return profile
    end, 10000, "loaded")
    H.eq(vim.uv.fs_realpath(dir) .. "/src/work.rs", profile.funcs["hotpath::work::spin"].path)
  end)
end)

describe("the list view", function()
  local function show()
    local p, dir = load()
    vim.cmd("cd " .. vim.fn.fnameescape(dir))
    vim.cmd("edit src/main.rs")
    local buf = P.show(p, "hotpath.perf")
    return p, buf, dir
  end

  local function goto_line(buf, pattern)
    for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if l:find(pattern, 1, true) then
        vim.api.nvim_win_set_cursor(0, { i, 0 })
        return l
      end
    end
    error("no line with " .. pattern .. ":\n" .. text_of(buf))
  end

  it("has hot functions, hot lines and the tree, with times", function()
    local _, buf = show()
    local t = text_of(buf)
    H.match(t, "Hot functions", true)
    H.match(t, "Hot lines", true)
    H.match(t, "src/work.rs:5", true)
    H.match(t, "Call tree", true)
    H.match(t, "%d+ms")
  end)

  it("o on a hot line or a function jumps to the line, no language server needed", function()
    local _, buf = show()
    local view = vim.api.nvim_get_current_win()
    goto_line(buf, "src/work.rs:5")
    H.feed("o")
    H.match(vim.fs.normalize(vim.api.nvim_buf_get_name(0)), "src/work%.rs")
    H.eq(5, vim.api.nvim_win_get_cursor(0)[1])
    H.ok(vim.api.nvim_get_current_win() ~= view, "the view stays")
    vim.api.nvim_set_current_win(view)
    goto_line(buf, "hotpath::main")
    H.feed("o")
    H.match(vim.fs.normalize(vim.api.nvim_buf_get_name(0)), "src/main%.rs")
  end)

  it("i shows who calls the function, i again hides it", function()
    local _, buf = show()
    goto_line(buf, "hotpath::work::spin")
    H.feed("i")
    H.match(text_of(buf), "Callers of hotpath::work::spin", true)
    goto_line(buf, "Callers of")
    H.feed("j")
    H.match(vim.api.nvim_get_current_line(), "hotpath::main", true)
    goto_line(buf, "hotpath::work::spin")
    H.feed("i")
    H.no_match(text_of(buf), "Callers of", true)
  end)

  it("I shows the inlined library frames and folds them again", function()
    local _, buf = show()
    H.no_match(text_of(buf), "<u64>::wrapping_mul", true)
    H.feed("I")
    H.match(text_of(buf), "<u64>::wrapping_mul", true)
    H.feed("I")
    H.no_match(text_of(buf), "<u64>::wrapping_mul", true)
  end)

  it("H puts the heat on the source lines; H again removes it", function()
    local p, buf, dir = show()
    H.feed("H")
    local src = vim.fn.bufnr(vim.uv.fs_realpath(dir) .. "/src/main.rs")
    local function marks(b)
      return vim.api.nvim_buf_get_extmarks(b, Heat.ns, 0, -1, { details = true })
    end
    local at6
    for _, m in ipairs(marks(src)) do
      if m[2] == 5 then
        at6 = m[4]
      end
    end
    H.ok(at6, "line 6 of main.rs has heat")
    H.eq("▍", vim.trim(at6.sign_text))
    local call = p.lines[vim.fs.normalize(vim.uv.fs_realpath(dir)) .. "/src/main.rs"][6]
    H.match(at6.virt_text[1][1], ("total %.1f%%%%"):format(100 * call.total / p.samples))
    -- a file opened afterwards gets it too
    vim.cmd("wincmd t")
    vim.cmd("edit src/work.rs")
    H.ok(#marks(0) > 0, "work.rs")
    H.match(marks(0)[#marks(0)][4].virt_text[1][1], "self")
    vim.cmd("wincmd b")
    vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
    H.feed("H")
    H.eq(0, #marks(src))
  end)
end)

describe("flame view", function()
  it("lays frames out by their share, one row per depth, within the width", function()
    local p = load()
    local rows = F.layout(p.tree, 100)
    H.eq(100, rows[1][1].width)
    H.eq("main", rows[1][1].node.name)
    for d, row in ipairs(rows) do
      local used = 0
      for _, seg in ipairs(row) do
        H.ok(seg.width >= 1 and seg.col >= 0 and seg.col + seg.width <= 100, "row " .. d)
        used = used + seg.width
        -- as wide as its share of all samples, to a column
        H.ok(math.abs(seg.width - 100 * seg.node.total / p.tree.total) <= 1.01, seg.node.name)
      end
      H.ok(used <= 100)
    end
    H.eq("▏abc…", F.label("abcdefgh", 5))
    H.eq("▏ab  ", F.label("ab", 5))
    H.eq(5, vim.fn.strdisplaywidth(F.label("äöüäöüäöü", 5)))
  end)

  it("f opens it; <CR> zooms, <BS> zooms out, o jumps, b goes back", function()
    local p, dir = load()
    vim.cmd("cd " .. vim.fn.fnameescape(dir))
    vim.cmd("edit src/lib_none.rs")
    local list = P.show(p, "hotpath.perf")
    local win = vim.api.nvim_get_current_win()
    H.feed("f")
    local c = F.current
    H.eq(c.buf, vim.api.nvim_win_get_buf(win))
    local lines = vim.api.nvim_buf_get_lines(c.buf, 0, -1, false)
    H.match(lines[1], "main", true)
    for _, l in ipairs(lines) do
      H.ok(vim.fn.strdisplaywidth(l) <= vim.api.nvim_win_get_width(win), l)
    end
    local function onto(name)
      for row, cells in pairs(c.cells()) do
        for _, cell in ipairs(cells) do
          if cell.node.name == name then
            vim.api.nvim_win_set_cursor(win, { row, cell.from + 3 })
            vim.api.nvim_exec_autocmds("CursorMoved", { buffer = c.buf })
            return cell
          end
        end
      end
      error("no cell " .. name .. ":\n" .. text_of(c.buf))
    end
    onto("hotpath::work::spin")
    H.match(vim.wo[win].winbar, "hotpath::work::spin   total", true)
    H.match(vim.wo[win].winbar, "src/work.rs:5", true)
    H.feed("<CR>")
    H.eq("hotpath::work::spin", c.top().name)
    local cell = onto("hotpath::work::spin")
    H.eq(vim.api.nvim_win_get_width(win), vim.fn.strdisplaywidth(text_of(c.buf):match("[^\n]*hotpath::work::sp[^\n]*")))
    H.ok(cell)
    H.feed("<BS>")
    H.eq("hotpath::main", c.top().name)
    onto("hotpath::work::spin")
    H.feed("o")
    H.match(vim.fs.normalize(vim.api.nvim_buf_get_name(0)), "src/work%.rs")
    H.eq(5, vim.api.nvim_win_get_cursor(0)[1])
    vim.api.nvim_set_current_win(win)
    H.feed("b")
    H.eq(list, vim.api.nvim_win_get_buf(win))
  end)
end)
