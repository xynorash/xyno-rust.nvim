-- No edit is applied to a text it was not computed for: :RustFixAll, the action menu, Neovim's own
-- code action and rename, TextEdit answers, and a hammering of edit / save / check interleavings.
-- The server is the in-process fake of fake_ra.lua: it serves the last check's fix until the next
-- check, as rust-analyzer does (the real server is in action-menu_spec.lua).
local H = require("xyno_rust_test.helpers")
local fake = require("xyno_rust_test.fake_ra")
H.fake_snacks()
require("xyno_rust").setup()
local am = require("xyno_rust.action_menu")
local ca = require("xyno_rust.code_actions")

local status = require("xyno_rust.lsp_status")
local real_status = status.rust_analyzer
local ra, buf, root

local SOURCE = { "use std::fmt::Debug;", "pub fn keep() -> i32 {", "    1", "}" }

local function lines()
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function write()
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("silent write")
  end)
end

local function settle()
  vim.wait(60, function()
    return false
  end)
end

local function open(source, opts)
  root = H.tmpdir()
  vim.fn.mkdir(root .. "/src", "p")
  vim.fn.writefile(source or SOURCE, root .. "/src/lib.rs")
  vim.cmd.edit(vim.fn.fnameescape(root .. "/src/lib.rs"))
  buf = vim.api.nvim_get_current_buf()
  ra = fake.start(buf, root, opts)
  H.eq(1, #vim.lsp.get_clients({ bufnr = buf }), "the fake server is attached")
end

before_each(function()
  status.rust_analyzer = function()
    return "RA ready"
  end
end)

after_each(function()
  status.rust_analyzer = real_status
  if ra then
    ra:stop()
    ra = nil
  end
  pcall(vim.cmd, "silent! %bwipeout!")
end)

local function fix_all(opts)
  local done
  am.fix_all(buf, opts or {}, function(r)
    done = r
  end)
  H.wait_for(function()
    return done
  end, 20000, "fix all")
  return done
end

--- The menu's items for the whole buffer.
local function menu()
  local got
  local n = vim.api.nvim_buf_line_count(buf)
  local notify = vim.notify
  -- an empty menu only says so: that message is the end of it too
  vim.notify = function(msg)
    if msg:find("no code actions", 1, true) then
      got = got or {}
    end
  end
  am.open({
    range = { start = { 0, 0 }, ["end"] = { n - 1, 0 } },
    pick = function(items)
      got = items
    end,
  })
  local answered = vim.wait(5000, function()
    return got ~= nil
  end, 10)
  vim.notify = notify
  H.ok(answered, "the menu answered")
  return got
end

local function quickfix_titles(items)
  local out = {}
  for _, i in ipairs(items) do
    out[#out + 1] = i.title
  end
  return out
end

describe("fix-all against a check that has not seen the text", function()
  it("right after :w it waits for the new check instead of applying the old fix", function()
    open()
    ra:check()
    settle()
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// a note that must survive" })
    write()
    local done = fix_all()
    H.is_nil(done.err)
    H.eq({ "// a note that must survive", "pub fn keep() -> i32 {", "    1", "}" }, lines())
    H.eq(1, done.applied)
    H.eq(2, ra.checks, "a fresh check was asked for")
  end)

  it("applies nothing when the new check never reports", function()
    open()
    ra:check()
    settle()
    ra.run_on_request = false
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// a note that must survive" })
    write()
    local before = lines()
    local done = fix_all({ check_ms = 2500 })
    H.eq(before, lines(), "nothing was touched")
    H.eq(0, done.applied)
    H.match(done.err, "cargo check", true)
  end)

  it("old diagnostics published late, after the new text was saved, change nothing", function()
    open()
    ra:check()
    settle()
    ra.run_on_request = false
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// a note that must survive" })
    write()
    local before = lines()
    -- the save's run starts, publishes the OLD results first (a republish of what it had) and is slow
    ra:progress("begin")
    ra:republish()
    settle()
    local done = fix_all({ check_ms = 1500 })
    H.eq(before, lines(), "nothing was touched")
    H.eq(0, done.applied)
  end)

  it("a check that was cancelled by the save does not make the old fix current", function()
    open()
    ra:check()
    settle()
    ra.run_on_request = false
    ra:progress("begin") -- a run over the old text
    settle()
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// a note that must survive" })
    write()
    ra:progress("end") -- cancelled: the old results stay
    settle()
    local before = lines()
    local done = fix_all({ check_ms = 2500 })
    H.eq(before, lines(), "nothing was touched")
    H.eq(0, done.applied)
  end)

  it("still applies the fix of a check that did read the text", function()
    open()
    ra:check()
    settle()
    local done = fix_all()
    H.is_nil(done.err)
    H.eq(1, done.applied)
    H.eq({ "pub fn keep() -> i32 {", "    1", "}" }, lines())
    H.eq(1, ra.checks, "no second check was needed")
  end)
end)

describe("action menu", function()
  it("does not offer a check fix for text the check has not seen, and does once it has", function()
    open()
    ra:check()
    settle()
    H.eq({ "remove the whole `use` item" }, quickfix_titles(menu()))
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// a note" })
    H.eq({}, quickfix_titles(menu()), "unsaved")
    ra.run_on_request = false
    write()
    H.eq({}, quickfix_titles(menu()), "saved, not checked")
    ra:check()
    settle()
    H.eq({ "remove the whole `use` item" }, quickfix_titles(menu()))
  end)

  it("does not offer it when the file changed on disk under the buffer", function()
    open()
    ra:check()
    settle()
    H.eq(1, #menu())
    vim.fn.writefile(vim.list_extend({ "// from outside" }, SOURCE), ra.path)
    H.eq({}, quickfix_titles(menu()))
  end)

  it("refuses the chosen action when the buffer changed while the menu was open", function()
    open()
    ra:check()
    settle()
    local item = menu()[1]
    H.ok(item)
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// typed while the menu was open" })
    local before = lines()
    local res
    am.apply(item.action, function(ok, err)
      res = { ok, err }
    end)
    H.wait_for(function()
      return res
    end, 5000, "apply")
    H.eq(false, res[1])
    H.match(res[2], "changed", true)
    H.eq(before, lines())
  end)

  it("a plain write between the menu and the choice does not make the action stale", function()
    open()
    ra:check()
    settle()
    local item = menu()[1]
    vim.bo[buf].modified = true
    write() -- same text: b:changedtick moves, the text does not
    local res
    am.apply(item.action, function(ok, err)
      res = { ok, err }
    end)
    H.wait_for(function()
      return res
    end, 5000, "apply")
    H.eq(true, res[1], tostring(res[2]))
    H.eq({ "pub fn keep() -> i32 {", "    1", "}" }, lines())
  end)
end)

describe("the server's own fixes are not compiler fixes", function()
  -- rust-analyzer sends some of its own fixes ready made, as documentChanges; for a file that is not
  -- open they carry no version. They are computed from the current text: offered without any check.
  it("offers one that edits another file though no check has ever run", function()
    open()
    local other = root .. "/src/other.rs"
    vim.fn.writefile({ "fn private() {}" }, other)
    ra.answers["textDocument/codeAction"] = function(_, reply)
      reply({
        {
          title = "Change visibility to pub",
          kind = "quickfix",
          edit = {
            documentChanges = {
              {
                textDocument = { uri = vim.uri_from_fname(other), version = vim.NIL },
                edits = {
                  {
                    range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } },
                    newText = "pub ",
                  },
                },
              },
            },
          },
        },
      })
    end
    H.eq({ "Change visibility to pub" }, quickfix_titles(menu()))
  end)
end)

describe("Neovim's own code action and rename", function()
  local function code_action(select)
    local old = vim.ui.select
    vim.ui.select = select
    vim.lsp.buf.code_action({ range = { start = { 1, 0 }, ["end"] = { vim.api.nvim_buf_line_count(buf), 0 } } })
    vim.wait(500, function()
      return false
    end)
    vim.ui.select = old
  end

  it("is not offered the stale check fix", function()
    open()
    ra:check()
    settle()
    ra.run_on_request = false
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// a note that must survive" })
    write()
    local before, offered = lines(), 0
    code_action(function(items, _, on_choice)
      offered = #items
      on_choice(items[1])
    end)
    H.eq(0, offered)
    H.eq(before, lines())
  end)

  it("refuses a fix chosen after the buffer changed under the menu", function()
    open({ "// x", "use std::fmt::Debug;", "pub fn keep() {}" })
    ra:check()
    settle()
    local before
    code_action(function(items, _, on_choice)
      vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// arrived while choosing" })
      before = lines()
      on_choice(items[1])
    end)
    H.ok(before, "the menu was shown")
    H.eq(before, lines())
  end)

  it("drops a rename that was computed for the text before the last keystrokes", function()
    open()
    local answer
    ra.answers["textDocument/rename"] = function(_, reply)
      answer = function()
        reply({
          changes = {
            [ra.uri] = {
              {
                range = { start = { line = 1, character = 7 }, ["end"] = { line = 1, character = 11 } },
                newText = "kept",
              },
            },
          },
        })
      end
    end
    vim.api.nvim_win_set_cursor(0, { 2, 8 })
    vim.lsp.buf.rename("kept")
    H.wait_for(function()
      return answer
    end, 5000, "rename request")
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// typed meanwhile" })
    local before = lines()
    answer()
    settle()
    H.eq(before, lines())
  end)

  it("applies none of a two-file edit when one file has moved on", function()
    open()
    local other = root .. "/src/other.rs"
    vim.fn.writefile({ "fn old() {}" }, other)
    local ob = vim.fn.bufadd(other)
    vim.fn.bufload(ob)
    local function doc(uri, version, line)
      return {
        textDocument = { uri = uri, version = version },
        edits = {
          {
            range = { start = { line = line, character = 0 }, ["end"] = { line = line, character = 0 } },
            newText = "// ",
          },
        },
      }
    end
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// v" })
    vim.lsp.util.buf_versions[ob] = 9
    local before, obefore = lines(), vim.api.nvim_buf_get_lines(ob, 0, -1, false)
    local version = vim.lsp.util.buf_versions[buf]
    vim.lsp.util.apply_workspace_edit(
      { documentChanges = { doc(ra.uri, version, 0), doc(vim.uri_from_fname(other), 3, 0) } },
      "utf-16"
    )
    H.eq(before, lines(), "the first file was not changed alone")
    H.eq(obefore, vim.api.nvim_buf_get_lines(ob, 0, -1, false))
  end)

  it("finds the buffer of a file opened through a symlinked directory", function()
    H.need_posix("symlinks without privileges")
    local dir = H.tmpdir()
    vim.fn.mkdir(dir .. "/real", "p")
    vim.fn.writefile({ "fn a() {}" }, dir .. "/real/f.rs")
    assert(vim.uv.fs_symlink(dir .. "/real", dir .. "/link"))
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/link/f.rs"))
    local b = vim.api.nvim_get_current_buf()
    local guard = require("xyno_rust.edit_guard")
    local edit = guard.stamp({
      changes = {
        [vim.uri_from_fname(vim.uv.fs_realpath(dir .. "/real/f.rs"))] = {
          { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }, newText = "x" },
        },
      },
    })
    H.eq(true, (guard.verify(edit)))
    vim.api.nvim_buf_set_lines(b, 0, 0, false, { "// typed" })
    H.eq(false, (guard.verify(edit)), "the typed text is seen")
  end)

  it("drops the TextEdits of a move/join answer the text has outrun", function()
    open()
    local answer
    ra.answers["experimental/joinLines"] = function(_, reply)
      answer = function()
        reply({
          { range = { start = { line = 1, character = 0 }, ["end"] = { line = 2, character = 0 } }, newText = "" },
        })
      end
    end
    local got
    ra.client:request("experimental/joinLines", {}, function(_, r)
      got = r
    end, buf)
    H.wait_for(function()
      return answer
    end, 5000, "request")
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// typed meanwhile" })
    answer()
    H.wait_for(function()
      return got
    end, 5000, "answer")
    H.eq({}, got)
  end)
end)

describe("code_actions module", function()
  it("apply refuses an action collected before the buffer changed", function()
    open()
    ra:check()
    settle()
    local list = ca.request_wait(buf, { start = { 0, 0 }, ["end"] = { 3, 0 } }, {})
    H.eq(1, #list)
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// typed" })
    local before = lines()
    local ok, err = ca.apply(list[1])
    H.eq(false, ok)
    H.match(err, "changed", true)
    H.eq(before, lines())
  end)

  it("apply_all applies fixes of one request as one edit, not one after the other", function()
    open({ "use std::fmt::Debug;", "// stays", "use std::fmt::Write;", "pub fn keep() {}" })
    ra:check()
    settle()
    local list = ca.request_wait(buf, { start = { 0, 0 }, ["end"] = { 3, 0 } }, {})
    H.eq(2, #list)
    local n, err = ca.apply_all(list)
    H.is_nil(err)
    H.eq(2, n)
    H.eq({ "// stays", "pub fn keep() {}" }, lines())
  end)
end)

describe("bacon-ls fixes (made from the ranges of the diagnostics sent back to it)", function()
  it("are offered for the text clippy saw and not after typing", function()
    open(nil, { name = "bacon_ls" })
    ra.answers["textDocument/codeAction"] = function(params, reply)
      local out = {}
      for _, d in ipairs(params.context.diagnostics) do
        out[#out + 1] = {
          title = "Remove",
          kind = "quickfix",
          diagnostics = { d },
          edit = { changes = { [ra.uri] = { { range = d.range, newText = "" } } } },
        }
      end
      reply(out)
    end
    local diag = fake.compile(lines())[1].diagnostic
    diag.message = diag.data.rendered -- bacon-ls sends the rendered text as the message
    diag.data = nil
    ra:publish({ diag })
    settle()
    local function offered()
      local res = ra.client:request_sync("textDocument/codeAction", {
        textDocument = { uri = ra.uri },
        range = diag.range,
        context = { diagnostics = { diag }, triggerKind = 2 },
      }, 5000, buf)
      return #res.result
    end
    H.eq(1, offered())
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// typed" })
    H.eq(0, offered(), "the ranges are the old text's")
    ra:publish({ diag }) -- a run that had started before the keystroke reports late
    settle()
    H.eq(0, offered(), "it quotes a line that is not there")
  end)
end)

describe("restart supervision of a server Neovim stops", function()
  -- `:lsp restart` (a saved Cargo.toml does one) terminates a server that has not finished initialising:
  -- it exits with signal 15, which counted as a crash; after three the supervisor gave up
  it("a stop by Neovim is no crash: no restart, no warning, no 'giving up'", function()
    local notes, notify = {}, vim.notify
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    local supervisor = require("xyno_rust.rust_restart").on_exit("bacon_ls")
    for _ = 1, 4 do
      open(nil, { name = "bacon_ls", on_exit = supervisor })
      ra.client:stop(true) -- terminate(): exit code 0, signal 15
      vim.wait(300, function()
        return false
      end)
      ra = nil
      vim.cmd("silent! %bwipeout!")
    end
    vim.notify = notify
    H.eq(
      {},
      vim.tbl_filter(function(m)
        return m:find("exit", 1, true) ~= nil
      end, notes)
    )
  end)
end)

describe("hammering edit, save, check and fix-all", function()
  it("never removes anything but the `use` lines, whatever the order", function()
    local source = {
      "use std::fmt::Debug;",
      "// one",
      "use std::fmt::Write;",
      "// two",
      "pub fn keep() {}",
      "// three",
    }
    open(source)
    ra:check()
    settle()
    local seed = 12345
    local function random(n)
      seed = (seed * 1103515245 + 12345) % 2147483648
      return math.floor(seed / 65536) % n
    end
    local function kept()
      return vim.tbl_filter(function(l)
        return not l:match("^use ")
      end, lines())
    end
    local expected, applied = kept(), 0
    for round = 1, 120 do
      local op = random(6)
      if op == 0 then
        local at = random(vim.api.nvim_buf_line_count(buf) + 1)
        local text = "// typed " .. round
        vim.api.nvim_buf_set_lines(buf, at, at, false, { text })
        expected = kept()
      elseif op == 1 then
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "use std::fmt::D" .. round .. ";" })
      elseif op == 2 then
        write()
      elseif op == 3 then
        ra:check()
      elseif op == 4 then
        ra:republish()
      end
      if op == 5 or random(4) == 0 then
        ra.run_on_request = random(2) == 0
        applied = applied + fix_all({ check_ms = 100 }).applied
      elseif random(4) == 0 then
        local item = menu()[1]
        if item then
          if random(2) == 0 then
            vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// late " .. round })
            expected = kept()
          end
          local res
          am.apply(item.action, function(ok)
            res = { ok }
          end)
          H.wait_for(function()
            return res
          end, 5000, "apply")
          applied = applied + (res[1] and 1 or 0)
        end
      end
      H.eq(expected, kept(), "round " .. round .. " op " .. op)
    end
    H.ok(applied >= 5, "the hammering did apply fixes: " .. applied)
  end)
end)
