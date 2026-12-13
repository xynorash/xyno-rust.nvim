-- The rename preview applied: per-edit selection, a module rename together with its text edits, and one
-- undo / redo across every file it touched, the moved file included. No language server: the
-- WorkspaceEdit is the one rust-analyzer sends for `mod util` -> `mod tools` in rename-lab.
local H = require("xyno_rust_test.helpers")
require("xyno_rust").setup()
local R = require("xyno_rust.rename_preview")

after_each(function()
  pcall(vim.cmd, "silent! tabonly")
  pcall(vim.cmd, "silent! only")
  pcall(vim.cmd, "silent! %bwipeout!")
end)

local function te(line, s, e, new)
  return { range = { start = { line = line, character = s }, ["end"] = { line = line, character = e } }, newText = new }
end

local function crate()
  local dir = H.fixture("rename-lab")
  local function uri(rel)
    return vim.uri_from_fname(dir .. "/" .. rel)
  end
  local function doc(rel, edits)
    return { textDocument = { uri = uri(rel), version = vim.NIL }, edits = edits }
  end
  local edit = {
    documentChanges = {
      doc("src/lib.rs", { te(0, 8, 12, "tools"), te(3, 4, 8, "tools"), te(3, 21, 25, "tools") }),
      doc("src/main.rs", { te(1, 31, 35, "tools") }),
      { kind = "rename", oldUri = uri("src/util.rs"), newUri = uri("src/tools.rs") },
    },
  }
  return dir, edit
end

local function disk(dir, rel)
  local p = dir .. "/" .. rel
  return vim.uv.fs_stat(p) and table.concat(vim.fn.readfile(p), "\n") or nil
end

local function preview(edit)
  local got
  R.preview(edit, "utf-16", "tools", {
    pick = function(items, popts)
      got = { items = items, popts = popts }
    end,
  })
  return got
end

describe("module rename: text edits and the file move", function()
  it("applies both, not only the file move", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    preview(edit).popts.confirm(nil, nil)
    H.match(disk(dir, "src/lib.rs"), "pub mod tools;", true)
    H.match(disk(dir, "src/lib.rs"), "tools::helper() + tools::helper()", true)
    H.match(disk(dir, "src/main.rs"), "rename_lab::tools::helper()", true)
    H.is_nil(disk(dir, "src/util.rs"))
    H.ok(disk(dir, "src/tools.rs"))
  end)

  it("u in one file undoes every file and the move; <C-r> redoes all of it", function()
    local dir, edit = crate()
    local orig_lib, orig_main = disk(dir, "src/lib.rs"), disk(dir, "src/main.rs")
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/util.rs"))
    local util = vim.api.nvim_get_current_buf()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    preview(edit).popts.confirm(nil, nil)
    H.eq(vim.uv.fs_realpath(dir) .. "/src/tools.rs", vim.api.nvim_buf_get_name(util))
    H.feed("u")
    H.eq(orig_lib, disk(dir, "src/lib.rs"), "lib.rs")
    H.eq(orig_main, disk(dir, "src/main.rs"), "main.rs, which was never opened")
    H.ok(disk(dir, "src/util.rs"), "util.rs is back")
    H.is_nil(disk(dir, "src/tools.rs"))
    H.eq(vim.uv.fs_realpath(dir) .. "/src/util.rs", vim.api.nvim_buf_get_name(util), "its buffer too")
    H.feed("<C-r>")
    H.match(disk(dir, "src/lib.rs"), "pub mod tools;", true)
    H.match(disk(dir, "src/main.rs"), "tools::helper", true)
    H.ok(disk(dir, "src/tools.rs"))
    H.is_nil(disk(dir, "src/util.rs"))
    -- and once more, from the moved file
    vim.api.nvim_set_current_buf(util)
    H.feed("u")
    H.ok(disk(dir, "src/util.rs"), "u in the moved file (which had no text edit) undoes the rename too")
  end)

  it("a buffer Neovim leaves under the old name follows its moved file (what 0.12 and 0.13 do on Windows)", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/util.rs"))
    local util = vim.api.nvim_get_current_buf()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    -- apply the texts with Neovim, but move the file behind its back
    local moved = edit.documentChanges[3]
    require("xyno_rust.rename_txn").apply(edit, "utf-16", {
      apply = function(e, enc)
        local texts = vim.tbl_filter(function(c)
          return not c.kind
        end, e.documentChanges)
        vim.lsp.util.apply_workspace_edit({ documentChanges = texts }, enc)
        assert(vim.uv.fs_rename(vim.uri_to_fname(moved.oldUri), vim.uri_to_fname(moved.newUri)))
      end,
    })
    H.eq(vim.uv.fs_realpath(dir) .. "/src/tools.rs", vim.api.nvim_buf_get_name(util))
    vim.api.nvim_set_current_buf(util)
    vim.cmd("write")
    H.is_nil(disk(dir, "src/util.rs"), "a :write in it must not bring the old file back")
    H.ok(disk(dir, "src/tools.rs"))
  end)

  it("a file edited after the rename keeps its later edit and only loses the renamed places", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/main.rs"))
    local main = vim.api.nvim_get_current_buf()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    preview(edit).popts.confirm(nil, nil)
    vim.api.nvim_buf_set_lines(main, 0, 0, false, { "// typed later" })
    H.feed("u")
    local text = table.concat(vim.api.nvim_buf_get_lines(main, 0, -1, false), "\n")
    H.match(text, "// typed later", true)
    H.match(text, "rename_lab::util::helper()", true)
    H.match(disk(dir, "src/lib.rs"), "pub mod util;", true)
  end)
end)

describe("files written by someone else (auto-save)", function()
  it("undo writes a file back when it matched its disk copy", function()
    local dir, edit = crate()
    local orig = disk(dir, "src/lib.rs")
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    require("xyno_rust.rename_txn").apply(edit, "utf-16", { save = false })
    H.eq(orig, disk(dir, "src/lib.rs"), "save = false writes nothing")
    vim.cmd("silent wall")
    H.match(disk(dir, "src/lib.rs"), "pub mod tools;", true)
    H.feed("u")
    H.eq(orig, disk(dir, "src/lib.rs"))
  end)
end)

describe("a touched file that was wiped since", function()
  it("is still taken back, on disk too", function()
    local dir, edit = crate()
    local orig = disk(dir, "src/main.rs")
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    preview(edit).popts.confirm(nil, nil)
    local main = vim.fn.bufnr(vim.uv.fs_realpath(dir) .. "/src/main.rs")
    H.ok(main > 0)
    vim.api.nvim_buf_delete(main, { force = true })
    H.feed("u")
    H.eq(orig, disk(dir, "src/main.rs"))
    H.ok(disk(dir, "src/util.rs"))
  end)
end)

describe("per-edit ticks", function()
  it("lists every edit with its place; an unticked edit stays as it was", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    local got = preview(edit)
    local lib = got.items[1]
    H.eq("src/lib.rs", lib.text:sub(-10))
    H.eq(3, #lib.edits)
    H.eq({ 1, 9 }, { lib.edits[1].lnum, lib.edits[1].col })
    H.eq({ 4, 22 }, { lib.edits[3].lnum, lib.edits[3].col })
    lib.edits[3].excluded = true
    got.popts.confirm(nil, nil)
    H.match(disk(dir, "src/lib.rs"), "tools::helper() + util::helper()", true)
  end)

  it("an unticked file move leaves the file where it is", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    local got = preview(edit)
    for _, i in ipairs(got.items) do
      if i.ops then
        i.excluded = true
      end
    end
    got.popts.confirm(nil, nil)
    H.ok(disk(dir, "src/util.rs"))
    H.is_nil(disk(dir, "src/tools.rs"))
    H.match(disk(dir, "src/lib.rs"), "pub mod tools;", true)
  end)

  it("a file changed since the preview is not edited at stale positions", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    local got = preview(edit)
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { "// moved everything down" })
    local n = H.capture_notify()
    got.popts.confirm(nil, nil)
    H.eq("// moved everything down", vim.api.nvim_buf_get_lines(0, 0, 1, false)[1])
    H.eq("pub mod util;", vim.api.nvim_buf_get_lines(0, 1, 2, false)[1])
    H.ok(disk(dir, "src/util.rs"), "nothing moved either")
    H.match(n.list[#n.list].msg, "changed since the preview", true)
  end)
end)

-- multi-file undo must not destroy what was written after the edit
describe("undo / redo of file operations after the files moved on", function()
  local txn = require("xyno_rust.rename_txn")

  local function open_lib(dir)
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
  end
  local function write_disk(dir, rel, lines)
    vim.fn.writefile(lines, dir .. "/" .. rel)
  end

  it("a created file the user has written into since is kept", function()
    local dir = H.fixture("rename-lab")
    open_lib(dir)
    local t = txn.apply({ documentChanges = { { kind = "create", uri = vim.uri_from_fname(dir .. "/src/new.rs") } } })
    H.ok(disk(dir, "src/new.rs"))
    write_disk(dir, "src/new.rs", { "pub fn work() {}" })
    local n = H.capture_notify()
    txn.undo(t)
    H.eq("pub fn work() {}", disk(dir, "src/new.rs"))
    H.match(n.list[#n.list].msg, "stay", true)
  end)

  it("a created file nobody touched is removed", function()
    local dir = H.fixture("rename-lab")
    open_lib(dir)
    local uri = vim.uri_from_fname(dir .. "/src/new.rs")
    local t = txn.apply({
      documentChanges = {
        { kind = "create", uri = uri },
        { textDocument = { uri = uri, version = vim.NIL }, edits = { te(0, 0, 0, "pub fn fresh() {}\n") } },
      },
    })
    H.match(disk(dir, "src/new.rs"), "fresh", true)
    txn.undo(t)
    H.is_nil(disk(dir, "src/new.rs"))
  end)

  it("a deleted file that was written anew is not overwritten by undo", function()
    local dir = H.fixture("rename-lab")
    open_lib(dir)
    local t = txn.apply({ documentChanges = { { kind = "delete", uri = vim.uri_from_fname(dir .. "/src/util.rs") } } })
    H.is_nil(disk(dir, "src/util.rs"))
    write_disk(dir, "src/util.rs", { "// written after the delete" })
    local n = H.capture_notify()
    txn.undo(t)
    H.eq("// written after the delete", disk(dir, "src/util.rs"))
    H.match(n.list[#n.list].msg, "stay", true)
  end)

  it("redo does not delete a restored file that was changed", function()
    local dir = H.fixture("rename-lab")
    open_lib(dir)
    local before = disk(dir, "src/util.rs")
    local t = txn.apply({ documentChanges = { { kind = "delete", uri = vim.uri_from_fname(dir .. "/src/util.rs") } } })
    txn.undo(t)
    H.eq(before, disk(dir, "src/util.rs"))
    write_disk(dir, "src/util.rs", { "// new work" })
    txn.redo(t)
    H.eq("// new work", disk(dir, "src/util.rs"))
  end)
end)

describe("a preview answered for older text", function()
  it("an edit and its undo between preview and confirm do not leave half a rename", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    local buf = vim.api.nvim_get_current_buf()
    local version = vim.api.nvim_buf_get_changedtick(buf)
    vim.lsp.util.buf_versions[buf] = version
    edit.documentChanges[1].textDocument.version = version
    local got = preview(edit)
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "x" })
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
    vim.lsp.util.buf_versions[buf] = vim.api.nvim_buf_get_changedtick(buf)
    got.popts.confirm(nil, nil)
    -- lib.rs had unsaved changes (the edit and its undo), so it is changed and left unsaved
    H.eq("pub mod tools;", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
    H.match(disk(dir, "src/main.rs"), "rename_lab::tools::helper()", true)
  end)

  it(":RustRename drops an answer the buffer has outrun", function()
    local dir, edit = crate()
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/lib.rs"))
    local buf = vim.api.nvim_get_current_buf()
    local answer, shown
    local real = R.client
    R.client = function()
      return {
        offset_encoding = "utf-16",
        request = function(_, method, _, cb)
          if method == "textDocument/rename" then
            answer = function()
              cb(nil, edit)
            end
          end
        end,
      }
    end
    local n = H.capture_notify()
    R.rename("tools", {
      pick = function()
        shown = true
      end,
    })
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "// typed while the server worked" })
    answer()
    H.wait_for(function()
      return #n.list > 0 or shown
    end, 5000, "answer")
    R.client = real
    H.is_nil(shown, "no preview of a stale edit")
    H.match(n.list[#n.list].msg, "changed", true)
  end)
end)
