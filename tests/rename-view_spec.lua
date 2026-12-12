-- The review tab of :RustRename driven by keys: every edit with its own tick box, the diff that follows
-- the ticks, apply and discard. No language server: a WorkspaceEdit for rename-lab.
local H = require("xyno_rust_test.helpers")
require("xyno_rust").setup()
local R = require("xyno_rust.rename_preview")
local V = require("xyno_rust.rename_view")

after_each(function()
  V.close()
  pcall(vim.cmd, "silent! tabonly")
  pcall(vim.cmd, "silent! only")
  pcall(vim.cmd, "silent! %bwipeout!")
  vim.o.columns = 140
  vim.o.lines = 40
end)

local function te(line, s, e, new)
  return { range = { start = { line = line, character = s }, ["end"] = { line = line, character = e } }, newText = new }
end

local function open(columns)
  vim.o.columns = columns or 140
  vim.o.lines = 40
  local dir = H.fixture("rename-lab")
  local function uri(rel)
    return vim.uri_from_fname(dir .. "/" .. rel)
  end
  vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  R.preview({
    documentChanges = {
      {
        textDocument = { uri = uri("src/lib.rs"), version = vim.NIL },
        edits = { te(0, 8, 12, "tools"), te(3, 4, 8, "tools"), te(3, 21, 25, "tools") },
      },
      { textDocument = { uri = uri("src/main.rs"), version = vim.NIL }, edits = { te(1, 31, 35, "tools") } },
      { kind = "rename", oldUri = uri("src/util.rs"), newUri = uri("src/tools.rs") },
    },
  }, "utf-16", "tools")
  return dir, assert(V.current(), "the review tab is open")
end

local function text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function row(s, pattern)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(s.tree, 0, -1, false)) do
    if l:find(pattern, 1, true) then
      return i, l
    end
  end
  error("no tree line with " .. pattern .. ":\n" .. text(s.tree))
end

local function goto_row(s, pattern)
  vim.api.nvim_set_current_win(s.tree_win)
  vim.api.nvim_win_set_cursor(s.tree_win, { (row(s, pattern)), 4 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = s.tree })
end

local function disk(dir, rel)
  local p = dir .. "/" .. rel
  return vim.uv.fs_stat(p) and table.concat(vim.fn.readfile(p), "\n") or nil
end

describe("the review tab", function()
  it("shows a tree of files, edits and the file move, each with a tick box, in its own tab", function()
    local tabs = #vim.api.nvim_list_tabpages()
    local _, s = open()
    H.eq(tabs + 1, #vim.api.nvim_list_tabpages())
    local t = text(s.tree)
    H.match(t, "4 of 4 edits in 2 of 2 files, 1 of 1 file operations", true)
    H.match(t, "[x] ▾ src/lib.rs  3/3", true)
    H.match(t, "1:9", true)
    H.match(t, "4:22", true)
    H.match(t, "[x] ▾ src/main.rs  1/1", true)
    H.match(t, "[x] rename src/util.rs -> src/tools.rs", true)
    -- both versions of the file under the cursor, in diff mode
    H.match(text(s.old), "pub mod util;", true)
    H.match(text(s.new), "pub mod tools;", true)
    H.ok(vim.wo[s.old_win].diff and vim.wo[s.new_win].diff)
    H.match(vim.wo[s.new_win].winbar, "src/lib.rs  (after)", true)
  end)

  it("<Space> unticks one edit: the diff follows, the file box shows partial, apply leaves that place", function()
    local dir, s = open()
    goto_row(s, "4:22")
    H.feed("<Space>")
    local t = text(s.tree)
    H.match(t, "3 of 4 edits", true)
    H.match(t, "[-] ▾ src/lib.rs  2/3", true)
    H.match(text(s.new), "tools::helper() + util::helper()", true)
    H.feed("<CR>")
    H.is_nil(V.current())
    H.eq(1, #vim.api.nvim_list_tabpages())
    H.match(disk(dir, "src/lib.rs"), "tools::helper() + util::helper()", true)
    H.match(disk(dir, "src/main.rs"), "tools::helper", true)
    H.ok(disk(dir, "src/tools.rs"))
    -- one step back
    H.feed("u")
    H.match(disk(dir, "src/lib.rs"), "util::helper() + util::helper()", true)
    H.match(disk(dir, "src/main.rs"), "util::helper", true)
    H.ok(disk(dir, "src/util.rs"))
  end)

  it("a file box ticks and unticks all its edits; `a` all of it", function()
    local _, s = open()
    goto_row(s, "src/lib.rs")
    H.feed("x")
    H.match(text(s.tree), "[ ] ▾ src/lib.rs  0/3", true)
    H.eq(text(s.old), text(s.new))
    H.feed("x")
    H.match(text(s.tree), "[x] ▾ src/lib.rs  3/3", true)
    H.feed("a")
    H.match(text(s.tree), "0 of 4 edits in 0 of 2 files, 0 of 1 file operations", true)
    H.feed("a")
    H.match(text(s.tree), "4 of 4 edits in 2 of 2 files, 1 of 1 file operations", true)
  end)

  it("folding hides a file's edits, ]f jumps file to file, the move previews the new name", function()
    local _, s = open()
    goto_row(s, "src/lib.rs")
    H.feed("h")
    H.no_match(text(s.tree), "4:22", true)
    H.match(text(s.tree), "▸ src/lib.rs", true)
    H.feed("]f")
    H.match(vim.api.nvim_get_current_line(), "src/main.rs", true)
    goto_row(s, "rename src/util.rs")
    H.match(vim.wo[s.new_win].winbar, "src/tools.rs  (after)", true)
    H.match(text(s.new), "pub fn helper", true)
  end)

  it("q discards: nothing on disk or in the buffers changes and the layout is as before", function()
    local win = vim.api.nvim_get_current_win()
    local dir, s = open()
    local before = disk(dir, "src/lib.rs")
    goto_row(s, "src/lib.rs")
    H.feed("q")
    H.is_nil(V.current())
    H.eq(1, #vim.api.nvim_list_tabpages())
    H.eq(before, disk(dir, "src/lib.rs"))
    H.ok(disk(dir, "src/util.rs"))
    H.eq(before, text(vim.api.nvim_get_current_buf()))
    H.ok(vim.api.nvim_win_is_valid(vim.api.nvim_get_current_win()))
    H.ok(win)
  end)

  it("closing a window of the tab closes the whole review", function()
    local _, s = open()
    vim.api.nvim_win_close(s.new_win, true)
    H.wait_for(function()
      return not V.current()
    end, 2000, "closed")
    H.eq(1, #vim.api.nvim_list_tabpages())
  end)

  it("in a narrow window the right side is one unified diff", function()
    local _, s = open(80)
    H.is_nil(s.old)
    H.match(text(s.new), "-pub mod util;", true)
    H.match(text(s.new), "+pub mod tools;", true)
    goto_row(s, "4:22")
    H.feed("<Space>")
    H.match(text(s.new), "+    tools::helper() + util::helper()", true)
  end)
end)
