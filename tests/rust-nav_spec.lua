-- xyno_rust.rust_nav (goto_super, local_usages). One real rust-analyzer
-- session on tests/fixtures/keymaps-rust-crate is shared by the tests; the rest
-- of the behaviour is checked with stubs of the client's requests (restored in
-- after_each) so no test depends on rust-analyzer's timing. Needs rust-analyzer
-- and the tree-sitter rust parser; skips with a message without them.
local H = require("xyno_rust_test.helpers")
local nav = require("xyno_rust.rust_nav")

local S -- shared session { dir, buf, client }
local undo = {}

--- Replace t[k] by v until after_each.
local function stub(t, k, v)
  local old = rawget(t, k)
  undo[#undo + 1] = function()
    rawset(t, k, old)
  end
  rawset(t, k, v)
end

local function session()
  H.need_rust()
  H.need_parser("rust")
  if S then
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(S.buf)
    -- the tree must follow the buffer reset of after_each (get_node does not reparse)
    vim.treesitter.get_parser(S.buf, "rust"):parse(true)
    return S
  end
  local dir, buf = H.open_fixture("nav-crate")
  vim.treesitter.start(buf, "rust")
  local client = H.start_ra(buf, dir)
  S = { dir = dir, buf = buf, client = client }
  return S
end

local function find(pat)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  local l = vim.fn.search("\\V" .. pat, "cw")
  H.ok(l > 0, "pattern not found in the fixture: " .. pat)
  return l
end

local function lines()
  return vim.api.nvim_buf_get_lines(S.buf, 0, -1, false)
end

local ORIGINAL
local function remember()
  ORIGINAL = ORIGINAL or lines()
end
local function reset_buffer()
  if ORIGINAL then
    vim.api.nvim_buf_set_lines(S.buf, 0, -1, false, ORIGINAL)
    vim.bo[S.buf].modified = false
  end
end

local function notifications()
  local cap = H.capture_notify()
  undo[#undo + 1] = cap.restore
  return cap.list
end

after_each(function()
  for i = #undo, 1, -1 do
    pcall(undo[i])
  end
  undo = {}
  if S then
    pcall(vim.cmd, "silent! only")
    pcall(vim.api.nvim_set_current_buf, S.buf)
    pcall(reset_buffer)
  end
end)

describe("rust_nav", function()
  before_each(function()
    session()
    remember()
  end)

  local function stub_definition(reply)
    local seen = {}
    local orig = S.client.request
    stub(S.client, "request", function(self, method, params, cb, ...)
      if method ~= "textDocument/definition" and method ~= "textDocument/documentHighlight" then
        return orig(self, method, params, cb, ...) -- semantic tokens etc. stay real
      end
      seen[#seen + 1] = { method = method, params = params }
      cb(reply and reply.err, reply and reply.res)
      return true, 1
    end)
    return seen
  end

  it("outside a function: WARN 'not inside a function'", function()
    local n = notifications()
    find("use std::fmt")
    nav.goto_super()
    H.eq({ { msg = "not inside a function", level = vim.log.levels.WARN } }, n)
  end)

  it("inside a plain impl: WARN 'not a trait impl method'", function()
    local n = notifications()
    local l = find("pub fn plain")
    vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
    nav.goto_super()
    H.eq({ { msg = "not a trait impl method", level = vim.log.levels.WARN } }, n)
  end)

  it("no definition: WARN 'trait definition not found'", function()
    local n = notifications()
    local l = find("fn area(&self) -> f64 {")
    vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
    stub_definition({ res = nil })
    nav.goto_super()
    H.eq({ { msg = "trait definition not found", level = vim.log.levels.WARN } }, n)
  end)

  it("an empty definition list also gives 'trait definition not found'", function()
    local n = notifications()
    local l = find("fn area(&self) -> f64 {")
    vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
    stub_definition({ res = {} })
    nav.goto_super()
    H.eq({ { msg = "trait definition not found", level = vim.log.levels.WARN } }, n)
  end)

  it("fmt::Display (scoped path) and From<i32> (generic type) ask for the trait identifier", function()
    local function ask_at(fn_pat, trait_pat, word)
      local l = find(fn_pat)
      vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
      local seen = stub_definition({ res = nil })
      nav.goto_super()
      H.eq("textDocument/definition", seen[1].method)
      local tl = find(trait_pat)
      local want = lines()[tl]:find(word, 1, true) - 1
      H.eq({ line = tl - 1, character = want }, seen[1].params.position, word)
    end
    ask_at("fn fmt(&self", "impl fmt::Display", "Display")
    ask_at("fn from(v", "impl From<i32>", "From")
    ask_at("fn area(&self) -> f64 {", "impl Shape for Square", "Shape")
  end)

  it("a definition response puts the cursor on `fn area` and centres it (zz)", function()
    local dir = H.tmpdir()
    local file = dir .. "/long.rs"
    local body = {}
    for i = 1, 150 do
      body[i] = ("// filler %d"):format(i)
    end
    body[100] = "pub trait Shape {"
    body[101] = "    fn other(&self);"
    body[102] = "    fn area(&self) -> f64;"
    body[103] = "}"
    vim.fn.writefile(body, file)
    local l = find("fn area(&self) -> f64 {")
    vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
    stub_definition({
      res = {
        {
          uri = vim.uri_from_fname(file),
          range = { start = { line = 99, character = 0 }, ["end"] = { line = 99, character = 5 } },
        },
      },
    })
    nav.goto_super()
    H.eq(file, vim.api.nvim_buf_get_name(0))
    H.eq(102, vim.api.nvim_win_get_cursor(0)[1])
    H.match(vim.api.nvim_get_current_line(), "fn area", true)
    local h = vim.api.nvim_win_get_height(0)
    H.ok(math.abs(vim.fn.winline() - math.ceil(h / 2)) <= 1, ("centred: winline %d of %d"):format(vim.fn.winline(), h))
    vim.cmd("bwipeout!")
  end)

  it("a doc comment mentioning `fn area` before the method is skipped", function()
    local dir = H.tmpdir()
    local file = dir .. "/doc.rs"
    vim.fn.writefile({
      "pub trait Shape {",
      "    /// Call it as `fn area(&self)` to get the area.",
      "    /// See also fn area elsewhere.",
      "    fn area(&self) -> f64;",
      "}",
    }, file)
    local l = find("fn area(&self) -> f64 {")
    vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
    stub_definition({
      res = {
        {
          uri = vim.uri_from_fname(file),
          range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } },
        },
      },
    })
    nav.goto_super()
    H.eq(file, vim.api.nvim_buf_get_name(0))
    H.eq(4, vim.api.nvim_win_get_cursor(0)[1], "landed on the doc comment, not the method")
    vim.cmd("bwipeout!")
  end)

  it(
    "the doc-comment skip does not depend on a treesitter parser (field test: std's Display::fmt, `///` line)",
    function()
      local dir = H.tmpdir()
      local file = dir .. "/nots.rs"
      vim.fn.writefile({
        "pub trait Shape {",
        "    /// Formats like `fn area(&self)` does.",
        "    // fn area is also mentioned here",
        "    /* fn area */",
        "    fn area(&self) -> f64;",
        "}",
      }, file)
      local l = find("fn area(&self) -> f64 {")
      vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
      -- a freshly shown buffer has no parser yet: get_node() gave nil and the first match stuck
      local orig_get_node = vim.treesitter.get_node
      stub(vim.treesitter, "get_node", function(...)
        if vim.api.nvim_buf_get_name(0) == file then
          return nil
        end
        return orig_get_node(...)
      end)
      stub_definition({
        res = {
          {
            uri = vim.uri_from_fname(file),
            range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } },
          },
        },
      })
      nav.goto_super()
      H.eq(file, vim.api.nvim_buf_get_name(0))
      H.eq(5, vim.api.nvim_win_get_cursor(0)[1], "landed on a comment line, not the method")
      vim.cmd("bwipeout!")
    end
  )

  it("real rust-analyzer: from `impl Shape for Square` to the trait's `fn area`", function()
    local l = find("fn area(&self) -> f64 {")
    local want = find("fn area(&self) -> f64;")
    -- rust-analyzer answers "not found" while it still loads the crate: ask again
    H.wait_for(function()
      vim.api.nvim_set_current_buf(S.buf)
      vim.api.nvim_win_set_cursor(0, { l + 1, 8 })
      nav.goto_super()
      return vim.wait(1500, function()
        return vim.api.nvim_win_get_cursor(0)[1] == want
      end, 50)
    end, 90000, "cursor on the trait's fn area")
    H.match(vim.api.nvim_get_current_line(), "fn area(&self) -> f64;", true)
  end)

  describe("local_usages", function()
    local function range(l, c)
      return { start = { line = l, character = c }, ["end"] = { line = l, character = c + 1 } }
    end

    it("quickfix 'usages (this file)' with [R]/[W]/[T], sorted by line, copen", function()
      local l = find("let total")
      vim.api.nvim_win_set_cursor(0, { l, 8 })
      stub_definition({
        res = {
          { range = range(l + 1, 28), kind = 2 }, -- read: println line
          { range = range(l - 1, 8), kind = 3 }, -- write: the let
          { range = range(l, 5), kind = 1 }, -- text (name_wrdx line)
        },
      })
      vim.fn.setqflist({}, "r")
      nav.local_usages()
      local qf = vim.fn.getqflist({ title = true, items = true })
      H.eq("usages (this file)", qf.title)
      H.eq(3, #qf.items)
      local lnums = vim.tbl_map(function(i)
        return i.lnum
      end, qf.items)
      H.eq({ l, l + 1, l + 2 }, lnums)
      H.match(qf.items[1].text, "^%[W%] let total")
      H.match(qf.items[2].text, "^%[T%] let name_wrdx")
      H.match(qf.items[3].text, "^%[R%] println!")
      H.eq(S.buf, qf.items[1].bufnr)
      H.eq(9, qf.items[1].col)
      -- rust-analyzer sends no kind on a declaration: labelled [W], not [T]
      stub_definition({ res = { { range = range(l - 1, 8) } } })
      nav.local_usages()
      H.match(vim.fn.getqflist({ items = true }).items[1].text, "^%[W%] let total")
      local has_qf = false
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        has_qf = has_qf or vim.bo[vim.api.nvim_win_get_buf(w)].buftype == "quickfix"
      end
      H.ok(has_qf, "copen opened the quickfix window")
      vim.fn.setqflist({}, "r")
    end)

    it("no usages: INFO 'no usages in this file', no quickfix", function()
      local n = notifications()
      vim.fn.setqflist({}, "r")
      for _, res in ipairs({ {}, false }) do
        n[1] = nil
        stub_definition({ res = res })
        nav.local_usages()
        H.eq({ { msg = "no usages in this file", level = vim.log.levels.INFO } }, n)
      end
      H.eq(0, #vim.fn.getqflist())
    end)

    it("real rust-analyzer: usages of `total` are labelled", function()
      local l = find("let total")
      vim.api.nvim_win_set_cursor(0, { l, 8 })
      nav.local_usages()
      local qf = H.wait_for(function()
        local q = vim.fn.getqflist({ title = true, items = true })
        return q.title == "usages (this file)" and q
      end, 60000, "usages quickfix")
      H.eq(2, #qf.items)
      for _, it in ipairs(qf.items) do
        H.match(it.text, "^%[[TRW]%] ")
      end
      H.match(qf.items[2].text, "^%[R%] println!")
      vim.fn.setqflist({}, "r")
    end)
  end)
end)

describe("grouped usages (:RustUsages)", function()
  local N = require("xyno_rust.rust_nav")
  it("usage_group tells imports, docs, tests and code apart", function()
    H.eq("import", N.usage_group("/src/a.rs", "use crate::x::Y;"))
    H.eq("import", N.usage_group("/src/a.rs", "pub(crate) use self::y::Z;"))
    H.eq("docs", N.usage_group("/src/a.rs", "/// see [`Y`]"))
    H.eq("tests", N.usage_group("/tests/it.rs", "let y = Y::new();"))
    H.eq("tests", N.usage_group("/examples/e.rs", "Y::new()"))
    H.eq("code", N.usage_group("/src/a.rs", "let y = Y::new();"))
  end)

  it("the title fits the picker: at 93 columns its start (what was asked for) is never cut", function()
    local long = "12 usage(s) in 4 file(s): code 8, imports 2, docs 2; hidden: tests 5, imports 3"
    for _, cols in ipairs({ 200, 120, 93, 80, 60 }) do
      for _, loading in ipairs({ false, true }) do
        local title = N.title("Connection", long, loading, cols)
        local width = cols >= 120 and math.floor(cols * 0.8) or math.min(cols, math.max(80, math.floor(cols / 2)))
        H.ok(vim.fn.strdisplaywidth(title) <= math.max(width - 12, 24), cols .. ": " .. title)
        H.eq("Usages of Connection", title:sub(1, 20), cols .. ": " .. title)
      end
    end
    -- room enough: nothing is shortened
    H.eq("Usages of x: 1 usage(s) in 1 file(s): code 1", N.title("x", "1 usage(s) in 1 file(s): code 1", false, 93))
    H.match(N.title("x", "1 usage(s) in 1 file(s): code 1", true, 200), "(still loading: may be incomplete)", true)
    -- a long name: it goes before the counts do
    H.match(N.title(("w"):rep(40), long, false, 93), "^Usages of w+\u{2026}: ")
  end)

  it("group_usages orders by group, file, line and summarises", function()
    local function loc(path, line)
      return {
        uri = "file:///w/" .. path,
        range = { start = { line = line, character = 4 }, ["end"] = { line = line, character = 5 } },
      }
    end
    local text = {
      ["file:///w/tests/it.rs"] = { "", "Y::new();" },
      ["file:///w/src/b.rs"] = { "use crate::Y;", "", "fn f() { Y::new(); }" },
      ["file:///w/src/a.rs"] = { "/// docs for Y", "fn g() { Y::new(); }" },
    }
    local items, summary = N.group_usages(
      { loc("tests/it.rs", 1), loc("src/b.rs", 2), loc("src/b.rs", 0), loc("src/a.rs", 0), loc("src/a.rs", 1) },
      function(u)
        return text[u]
      end,
      function(p)
        return p:gsub("^/w/", "")
      end
    )
    H.eq(
      { "code:src/a.rs:2", "code:src/b.rs:3", "import:src/b.rs:1", "tests:tests/it.rs:2", "docs:src/a.rs:1" },
      vim.tbl_map(function(i)
        return i.group .. ":" .. i.path .. ":" .. i.lnum
      end, items)
    )
    H.eq("5 usage(s) in 3 file(s): code 2, import 1, tests 1, docs 1", summary)
  end)
end)

-- "Find usages" must not drop or mislabel references: `use` lines (also the multi-line form), inline
-- `#[cfg(test)]` modules and `#[test]` functions, test-only files declared from their parent; and whatever is
-- switched off is still counted and said.
describe("grouped usages: what is a test, what is an import", function()
  local N = require("xyno_rust.rust_nav")

  local function write(dir, rel, lines)
    local p = dir .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(p), "p")
    vim.fn.writefile(lines, p)
    return p
  end

  local LIB = {
    "pub mod a;", -- 0
    "#[cfg(test)]", -- 1
    "mod helpers;", -- 2
    "use crate::a::{", -- 3
    "    used,", -- 4
    "};", -- 5
    "pub fn run() {", -- 6
    "    used();", -- 7
    "}", -- 8
    "#[cfg(test)]", -- 9
    "mod tests {", -- 10
    "    use super::used;", -- 11
    "    #[test]", -- 12
    "    fn t() {", -- 13
    "        used();", -- 14
    "    }", -- 15
    "}", -- 16
    "#[tokio::test]", -- 17
    "async fn lone() {", -- 18
    "    crate::a::used();", -- 19
    "}", -- 20
    "#[cfg(not(test))]", -- 21
    "fn only_prod() {", -- 22
    "    crate::a::used();", -- 23
    "}", -- 24
    '#[cfg(any(test, feature = "x"))]', -- 25
    "fn also_prod() {", -- 26
    "    crate::a::used();", -- 27
    "}", -- 28
  }

  local function groups(dir, locs, opts)
    local items, summary = N.group_usages(locs, function(uri)
      return vim.fn.readfile(vim.uri_to_fname(uri))
    end, function(p)
      return (vim.fs.normalize(p):sub(#vim.fs.normalize(dir) + 2))
    end, opts)
    local out = {}
    for _, i in ipairs(items) do
      out[i.path .. ":" .. (i.lnum - 1)] = i.group
    end
    return out, summary, items
  end

  local function loc(path, line, col)
    return {
      uri = vim.uri_from_fname(path),
      range = { start = { line = line, character = col }, ["end"] = { line = line, character = col + 4 } },
    }
  end

  local function crate()
    local dir = vim.fs.normalize(vim.uv.fs_realpath(H.tmpdir()))
    local lib = write(dir, "src/lib.rs", LIB)
    local helpers = write(dir, "src/helpers.rs", { "pub fn h() {", "    crate::a::used();", "}" })
    local inner = write(dir, "src/a.rs", { "pub fn used() {}", "pub fn me() { used() }" })
    return dir, lib, helpers, inner
  end

  it("classifies by the syntax tree: multi-line use, cfg(test) modules, test attributes, test-only files", function()
    H.need_parser("rust")
    local dir, lib, helpers, inner = crate()
    local got, summary = groups(dir, {
      loc(lib, 4, 4),
      loc(lib, 7, 4),
      loc(lib, 11, 15),
      loc(lib, 14, 8),
      loc(lib, 19, 14),
      loc(lib, 23, 14),
      loc(lib, 27, 14),
      loc(helpers, 1, 14),
      loc(inner, 1, 14),
    })
    H.eq({
      ["src/lib.rs:4"] = "import",
      ["src/lib.rs:7"] = "code",
      ["src/lib.rs:11"] = "tests",
      ["src/lib.rs:14"] = "tests",
      ["src/lib.rs:19"] = "tests",
      ["src/lib.rs:23"] = "code",
      ["src/lib.rs:27"] = "code",
      ["src/helpers.rs:1"] = "tests",
      ["src/a.rs:1"] = "code",
    }, got)
    H.eq("9 usage(s) in 3 file(s): code 4, import 1, tests 4", summary)
  end)

  it("a hidden group is not listed, is still counted, and the summary says so", function()
    H.need_parser("rust")
    local dir, lib = crate()
    local locs = { loc(lib, 4, 4), loc(lib, 7, 4), loc(lib, 14, 8) }
    local got, summary = groups(dir, locs, { hide = { tests = true } })
    H.eq({ ["src/lib.rs:4"] = "import", ["src/lib.rs:7"] = "code" }, got)
    H.eq("3 usage(s) in 1 file(s): code 1, import 1; hidden: tests 1", summary)
    got, summary = groups(dir, locs, { hide = { tests = true, import = true } })
    H.eq({ ["src/lib.rs:7"] = "code" }, got)
    H.eq("3 usage(s) in 1 file(s): code 1; hidden: import 1, tests 1", summary)
  end)

  it("all_usages: toggle_group hides and shows, one visible usage jumps, everything hidden is shown anyway", function()
    H.need_parser("rust")
    local dir, lib = crate()
    local buf = H.open(lib)
    vim.api.nvim_win_set_cursor(0, { 8, 4 })
    stub(vim.lsp, "get_clients", function()
      return { { offset_encoding = "utf-16" } }
    end)
    local answer
    stub(N, "request_references", function(_, _, cb)
      cb(answer)
    end)
    local function ask(opts)
      local got
      opts.pick = function(items, popts, summary)
        got = { items = items, popts = popts, summary = summary }
      end
      N.all_usages(opts)
      H.wait_for(function()
        return got
      end, 3000, "picker")
      return got
    end
    answer = { loc(lib, 7, 4), loc(lib, 14, 8) }
    H.eq(2, #ask({}).items)
    H.eq(true, N.toggle_group("tests"), "now hidden")
    local got = ask({})
    H.eq(1, #got.items)
    H.match(got.popts.title, "hidden: tests 1", true)
    H.ok(got.popts.actions.xyno_toggle_tests, "the picker can switch the group back on")
    -- everything hidden: listed anyway, never an empty view
    answer = { loc(lib, 14, 8) }
    got = ask({})
    H.eq(1, #got.items)
    H.eq("tests", got.items[1].group)
    H.eq(false, N.toggle_group("tests"), "shown again")
    -- jump_single: a single usage and nothing hidden goes there directly
    answer = { loc(lib, 14, 8) }
    vim.api.nvim_win_set_cursor(0, { 8, 4 })
    N.all_usages({
      jump_single = true,
      pick = function()
        error("must jump, not pick")
      end,
    })
    H.wait_for(function()
      return vim.api.nvim_win_get_cursor(0)[1] == 15
    end, 3000, "jumped to the only usage")
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("grouped usages from gr: the declaration row and the single-usage jump", function()
  local N = require("xyno_rust.rust_nav")

  local function at(path, line, col)
    return {
      uri = vim.uri_from_fname(path),
      range = { start = { line = line, character = col }, ["end"] = { line = line, character = col + 4 } },
    }
  end

  local function open()
    local dir = vim.fs.normalize(vim.uv.fs_realpath(H.tmpdir()))
    local file = dir .. "/m.rs"
    vim.fn.writefile({ "pub fn used() {}", "pub fn a() {", "    used();", "}" }, file)
    local buf = H.open(file)
    stub(vim.lsp, "get_clients", function()
      return { { offset_encoding = "utf-16" } }
    end)
    return buf, file
  end

  local function ask(opts)
    local got
    opts.pick = function(items, popts, summary)
      got = { items = items, popts = popts, summary = summary }
    end
    N.all_usages(opts)
    H.wait_for(function()
      return got
    end, 3000, "picker")
    return got
  end

  it("opts.declaration lists it first and does not count it as a usage", function()
    local buf, file = open()
    stub(N, "request_references", function(_, _, cb)
      cb({ at(file, 2, 4) })
    end)
    stub(N, "request_declaration", function(_, _, cb)
      cb({ at(file, 0, 7) })
    end)
    local got = ask({ declaration = true })
    H.eq(
      { "decl:1", "code:3" },
      vim.tbl_map(function(i)
        return i.group .. ":" .. i.lnum
      end, got.items)
    )
    H.match(got.summary, "1 usage(s) in 1 file(s): code 1", true)
    -- without it (:RustUsages) only usages are listed
    H.eq(1, #ask({}).items)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("jump_single does not jump onto the usage the cursor is already on: the view says it is the only one", function()
    local buf, file = open()
    stub(N, "request_references", function(_, _, cb)
      cb({ at(file, 2, 4) })
    end)
    vim.api.nvim_win_set_cursor(0, { 3, 5 })
    H.eq(1, #ask({ jump_single = true }).items)
    H.eq(3, vim.api.nvim_win_get_cursor(0)[1])
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("grouped usages while rust-analyzer is still loading", function()
  local N = require("xyno_rust.rust_nav")

  it("the title says the list may be incomplete, and not once the server is ready", function()
    local dir = vim.fs.normalize(vim.uv.fs_realpath(H.tmpdir()))
    vim.fn.writefile({ "fn used() {}" }, dir .. "/m.rs")
    local buf = H.open(dir .. "/m.rs")
    stub(vim.lsp, "get_clients", function()
      return { { offset_encoding = "utf-16" } }
    end)
    stub(N, "request_references", function(_, _, cb)
      cb({
        {
          uri = vim.uri_from_fname(dir .. "/m.rs"),
          range = { start = { line = 0, character = 3 }, ["end"] = { line = 0, character = 7 } },
        },
      })
    end)
    local status = require("xyno_rust.lsp_status")
    local loading = true
    stub(status, "ra_loading", function()
      return loading
    end)
    local function title()
      local got
      N.all_usages({
        pick = function(_, popts)
          got = popts.title
        end,
      })
      H.wait_for(function()
        return got
      end, 3000, "picker")
      return got
    end
    local wide = vim.o.columns
    vim.o.columns = 200
    H.match(title(), "still loading: may be incomplete", true)
    vim.o.columns = wide
    H.match(title(), "loading", true) -- shortened in a narrow editor, never dropped
    -- the side-by-side layout is forced only in a wide editor
    local columns = vim.o.columns
    local function layout()
      local got
      N.all_usages({
        pick = function(_, popts)
          got = { layout = popts.layout }
        end,
      })
      H.wait_for(function()
        return got
      end, 3000, "picker")
      return got.layout
    end
    vim.o.columns = 93
    H.is_nil(layout())
    vim.o.columns = 160
    H.eq("default", layout().preset)
    vim.o.columns = columns
    loading = false
    H.not_ok(title():find("loading", 1, true))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
