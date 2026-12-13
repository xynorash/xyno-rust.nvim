-- The clippy tier (bacon-ls): :RustFixAll applies its machine-applicable fixes, never to a text they
-- were not computed for, and xyno_rust.live_check keeps the quiet period while typing and ends it on
-- save. The servers are the in-process fakes of fake_bacon.lua and fake_ra.lua.
local H = require("xyno_rust_test.helpers")
local fake = require("xyno_rust_test.fake_ra")
local bacon_fake = require("xyno_rust_test.fake_bacon")
H.fake_snacks()
require("xyno_rust").setup()
local am = require("xyno_rust.action_menu")
local check = require("xyno_rust.check_state")
local live = require("xyno_rust.live_check")

local status = require("xyno_rust.lsp_status")
local real_status = status.rust_analyzer
local ra, bacon, buf, root

local SOURCE = { "use std::fmt::Debug;", "pub fn keep(v: &[u8]) -> bool {", "    v.len() == 0", "}" }
local FIXED = { "pub fn keep(v: &[u8]) -> bool {", "    v.is_empty()", "}" }

local function lines()
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function sleep(ms)
  vim.wait(ms, function()
    return false
  end)
end

local function write()
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("silent write")
  end)
end

local function type_at(row, text)
  vim.api.nvim_buf_set_lines(buf, row, row, false, { text })
end

--- A crate file with fake servers: bacon-ls always, rust-analyzer unless `opts.ra == false`.
local function open(source, opts)
  opts = opts or {}
  root = H.tmpdir()
  vim.fn.mkdir(root .. "/src", "p")
  vim.fn.writefile(source or SOURCE, root .. "/src/lib.rs")
  vim.fn.writefile({ "[package]", 'name = "x"', 'version = "0.1.0"' }, root .. "/Cargo.toml") -- else: a dead crate
  vim.cmd.edit(vim.fn.fnameescape(root .. "/src/lib.rs"))
  buf = vim.api.nvim_get_current_buf()
  if opts.ra ~= false then
    ra = fake.start(buf, root)
  end
  bacon = bacon_fake.start(buf, root)
  if opts.hold then
    live.protect(bacon.client, opts.hold)
  end
end

before_each(function()
  status.rust_analyzer = function()
    return "RA ready"
  end
end)

after_each(function()
  status.rust_analyzer = real_status
  for _, s in ipairs({ ra or false, bacon or false }) do
    if s then
      s:stop()
    end
  end
  ra, bacon = nil, nil
  pcall(vim.cmd, "silent! %bwipeout!")
end)

local function start_fix_all(opts)
  local done = {}
  am.fix_all(buf, opts or {}, function(r)
    done.r = r
  end)
  return done
end

local function await(done)
  H.wait_for(function()
    return done.r
  end, 20000, "fix all")
  return done.r
end

local function fix_all(opts)
  return await(start_fix_all(opts))
end

describe(":RustFixAll with clippy", function()
  it("applies clippy's fixes with rust-analyzer's, as one undo step", function()
    open()
    ra:check()
    bacon:check()
    local done = fix_all()
    H.is_nil(done.err)
    H.is_nil(done.clippy)
    H.eq(2, done.applied)
    H.eq(FIXED, lines())
    vim.cmd("silent! undo")
    H.eq(SOURCE, lines())
  end)

  it("applies them to unsaved text that clippy has read", function()
    open()
    bacon:check()
    type_at(0, "// unsaved")
    sleep(300) -- Neovim's debounce, the run
    H.ok(vim.bo[buf].modified)
    local done = fix_all()
    H.is_nil(done.err)
    H.eq({ "// unsaved", SOURCE[1], SOURCE[2], "    v.is_empty()", "}" }, lines())
    H.eq(1, done.applied)
  end)

  it("typed just before the command: waits for the run that reads it", function()
    open()
    bacon:check()
    bacon.run_ms = 400
    type_at(0, "// typed an instant ago")
    local runs = bacon.runs
    local done = fix_all()
    H.is_nil(done.err)
    H.ok(bacon.runs > runs, "a new run read the text")
    H.eq({ "// typed an instant ago", SOURCE[1], SOURCE[2], "    v.is_empty()", "}" }, lines())
  end)

  it("a run that was cancelled by typing does not count", function()
    open()
    bacon:check()
    bacon.run_ms = 500
    type_at(0, "// one")
    sleep(200)
    H.ok(check.running(bacon.client.id))
    local done = start_fix_all()
    H.eq(SOURCE[3], lines()[4], "nothing is applied while the run is going")
    local r = await(done)
    H.is_nil(r.err)
    H.eq("    v.is_empty()", lines()[4])
  end)

  it("typing while it waits for clippy: nothing is applied", function()
    open()
    ra:check()
    bacon:check()
    bacon.run_ms = 600
    type_at(0, "// before")
    local done = start_fix_all()
    sleep(100)
    type_at(0, "// while waiting")
    local before = lines()
    local r = await(done)
    H.match(r.err, "changed", true)
    H.eq(0, r.applied)
    sleep(800)
    H.eq(before, lines())
  end)

  it("typing while the fixes are collected: nothing is applied", function()
    open()
    ra:check()
    bacon:check()
    local answer
    bacon.answers["textDocument/codeAction"] = function(params, reply)
      answer = function()
        reply(bacon:actions(params))
      end
    end
    local done = start_fix_all()
    H.wait_for(function()
      return answer
    end, 5000, "the request")
    type_at(0, "// arrived meanwhile")
    local before = lines()
    answer()
    local r = await(done)
    H.match(r.err, "changed", true)
    H.eq(before, lines())
  end)

  it("clippy that never reports: rust-analyzer's fixes only, and says why", function()
    open()
    ra:check()
    bacon:check()
    bacon.run_ms = false
    type_at(1, "// clippy is stuck")
    write()
    ra:check()
    sleep(100)
    local done = fix_all({ clippy_ms = 500 })
    H.is_nil(done.err)
    H.match(done.clippy, "clippy", true)
    H.eq(1, done.applied)
    H.eq({ "// clippy is stuck", SOURCE[2], SOURCE[3], "}" }, lines(), "clippy's line is untouched")
  end)

  it("columns count characters: a fix after an emoji lands exactly on the expression", function()
    local source = { "pub fn keep(v: &[u8]) -> bool {", '    let _ = "\240\159\152\128\240\159\152\128"; v.len() == 0', "}" }
    open(source, { ra = false })
    H.eq(1, #vim.lsp.get_clients({ bufnr = buf }))
    ra = fake.start(buf, root)
    bacon:check()
    local done = fix_all()
    H.is_nil(done.err)
    H.eq(1, done.applied)
    H.eq('    let _ = "\240\159\152\128\240\159\152\128"; v.is_empty()', lines()[2])
  end)

  it("the same through Neovim's own code action (<leader>ca)", function()
    local source = { "pub fn keep(v: &[u8]) -> bool {", '    let _ = "\240\159\152\128"; v.len() == 0', "}" }
    open(source, { ra = false })
    bacon:check()
    vim.api.nvim_win_set_cursor(0, { 2, #source[2] - 3 })
    local applied
    local select = vim.ui.select
    vim.ui.select = function(items, _, on_choice)
      applied = items[1]
      on_choice(items[1], 1)
    end
    vim.lsp.buf.code_action({ apply = false })
    H.wait_for(function()
      return applied
    end, 5000, "the menu")
    vim.ui.select = select
    sleep(50)
    H.eq('    let _ = "\240\159\152\128"; v.is_empty()', lines()[2])
  end)

  it("touching fixes of the two servers are not both applied", function()
    open({ "pub fn keep(v: &[u8]) -> bool {", "    v.len() == 0", "}" })
    ra:check()
    bacon:check()
    ra.answers["textDocument/codeAction"] = function(_, reply)
      local at = { line = 1, character = 4 }
      reply({
        {
          title = "prefix",
          kind = "quickfix",
          isPreferred = true,
          edit = { changes = { [ra.uri] = { { range = { start = at, ["end"] = at }, newText = "_" } } } },
        },
      })
    end
    vim.diagnostic.set(vim.api.nvim_create_namespace("spec_native"), buf, {
      { lnum = 1, col = 4, end_lnum = 1, end_col = 5, message = "native", source = "rust-analyzer" },
    })
    local done = fix_all()
    H.eq(1, done.applied)
    H.ok(lines()[2] == "    _v.len() == 0" or lines()[2] == "    v.is_empty()", "one of them: " .. lines()[2])
  end)

  it("never changes anything but the linted expression, whatever the order of typing and fixing", function()
    open({ "// top", "pub fn a(v: &[u8]) -> bool {", "    v.len() == 0", "}" }, { ra = false, hold = 30 })
    ra = fake.start(buf, root)
    bacon:check()
    local seed, applied = 99, 0
    local function random(n)
      seed = (seed * 1103515245 + 12345) % 2147483648
      return math.floor(seed / 65536) % n
    end
    local expected = lines()
    for round = 1, 60 do
      bacon.run_ms = random(80)
      local op = random(5)
      if op == 0 then
        local at = random(#expected + 1)
        type_at(at, "// typed " .. round)
        table.insert(expected, at + 1, "// typed " .. round)
      elseif op == 1 then
        type_at(0, "fn f(v: &[u8]) -> bool { /* \240\159\152\128 */ v.len() == 0 }")
        table.insert(expected, 1, "fn f(v: &[u8]) -> bool { /* \240\159\152\128 */ v.len() == 0 }")
      elseif op == 2 then
        write()
      end
      sleep(random(60))
      if op >= 2 then
        local done = start_fix_all({ clippy_ms = 1500 })
        if random(3) == 0 then
          sleep(random(20))
          type_at(0, "// late " .. round)
          table.insert(expected, 1, "// late " .. round)
        end
        local r = await(done)
        applied = applied + r.applied
      end
      local now = lines()
      H.eq(#expected, #now, "round " .. round)
      for i, l in ipairs(now) do
        -- a fixed line is its old self with the one expression replaced
        H.ok(l == expected[i] or l == (expected[i]:gsub("v%.len%(%) == 0", "v.is_empty()")), "round " .. round .. ": " .. l)
        expected[i] = l
      end
    end
    H.ok(applied >= 5, "fixes were applied: " .. applied)
  end)
end)

describe("live_check: the quiet period ends on save", function()
  it("holds the changes while typing and sends the newest text once", function()
    open(nil, { ra = false, hold = 250 })
    for i = 1, 4 do
      type_at(0, "// " .. i)
      sleep(60)
    end
    H.eq(0, #bacon.sent, "nothing while typing")
    -- (Neovim's own 150 ms rate limit comes first)
    H.wait_for(function()
      return live.held(bacon.client, buf)
    end, 2000, "the change is held")
    H.eq(0, #bacon.sent)
    H.wait_for(function()
      return #bacon.sent > 0
    end, 2000, "the change")
    sleep(300)
    H.eq(1, #bacon.sent)
    H.match(bacon.sent[1], "// 4\n// 3\n// 2\n// 1\n", true)
  end)

  it(":write sends it at once", function()
    open(nil, { ra = false, hold = 60000 })
    type_at(0, "// saved")
    write()
    H.eq(1, #bacon.sent, "sent by the save, not by the timer")
    H.match(bacon.sent[1], "// saved", true)
    H.eq({ "didOpen", "didSave", "didChange" }, bacon.log)
  end)

  it("so does the didSave auto-save sends by hand", function()
    open(nil, { ra = false, hold = 60000 })
    type_at(0, "// auto-saved")
    sleep(250)
    H.eq(0, #bacon.sent)
    bacon.client:notify("textDocument/didSave", { textDocument = { uri = bacon.uri } })
    H.eq(1, #bacon.sent)
  end)

  it("a save with nothing held sends no change (no extra cargo run)", function()
    open(nil, { ra = false, hold = 50 })
    type_at(0, "// a")
    sleep(400)
    H.eq(1, #bacon.sent)
    write()
    sleep(200)
    H.eq(1, #bacon.sent)
  end)

  it("hands the file back to the disk version after the save's run, unless typed on", function()
    open(nil, { ra = false, hold = 100 })
    bacon:check()
    type_at(0, "// a")
    write()
    H.eq(1, bacon.saves)
    H.wait_for(function()
      return bacon.saves == 2
    end, 3000, "the second didSave")

    bacon.run_ms = 300
    type_at(0, "// b")
    write()
    local saves = bacon.saves
    sleep(50)
    type_at(0, "// typed on")
    sleep(900)
    H.eq(saves, bacon.saves)
  end)

  it("a held change is not what a run that starts now reads", function()
    open(nil, { ra = false, hold = 60000 })
    bacon:check()
    local id = bacon.client.id
    H.ok(check.caught_up(id, buf))
    type_at(0, "// held")
    sleep(250)
    H.not_ok(check.caught_up(id, buf))
    bacon:run(SOURCE) -- another file's change, say
    sleep(100)
    H.not_ok(check.caught_up(id, buf), "that run read the old text")
    H.not_ok(check.fresh_bacon(id, vim.api.nvim_buf_get_name(buf)))
  end)

  it("a run begun while a change was held stays old after the change is sent", function()
    open(nil, { ra = false, hold = 60000 })
    bacon:check()
    local id = bacon.client.id
    bacon.ignore_changes = true
    type_at(0, "// held")
    sleep(250)
    H.ok(live.held(bacon.client, buf))
    bacon.run_ms = 100
    bacon:run(SOURCE) -- reads the old text
    sleep(20)
    live.flush(bacon.client)
    sleep(200) -- it ends and reports; the run for the sent text has not begun
    H.not_ok(check.caught_up(id, buf))
    H.not_ok(check.fresh_bacon(id, vim.api.nvim_buf_get_name(buf)))
  end)

  it("diagnostics that arrive while a change is held are not current, even before any run ended", function()
    open(nil, { ra = false, hold = 60000 })
    type_at(0, "// held")
    sleep(250)
    bacon:notify("textDocument/publishDiagnostics", { uri = bacon.uri, diagnostics = bacon_fake.lint(SOURCE) })
    sleep(50)
    H.not_ok(check.fresh_bacon(bacon.client.id, vim.api.nvim_buf_get_name(buf)))
  end)

  it("a cancelled run that no run follows has read nothing", function()
    open(nil, { ra = false })
    bacon.run_ms = false
    bacon:run(SOURCE)
    sleep(50)
    bacon:progress("end", bacon.runs, "cancelled by user")
    sleep(50)
    H.not_ok(check.running(bacon.client.id))
    H.not_ok(check.caught_up(bacon.client.id, buf))
  end)

  it("drops the held change of a closed buffer, and survives the client going away", function()
    open(nil, { ra = false, hold = 100 })
    type_at(0, "// never sent")
    sleep(20)
    vim.cmd("silent! bwipeout!")
    sleep(300)
    H.eq(0, #bacon.sent)
    open(nil, { ra = false, hold = 100 })
    type_at(0, "// the server dies first")
    sleep(20)
    bacon:stop()
    sleep(300)
    H.eq(0, #bacon.sent)
    bacon = nil
  end)
end)
