-- Windows spells one directory several ways: nvim names buffers D:\ws\..., the roots rust_context (and so
-- bacon-ls and rust-analyzer's clients) use are d:/ws. The supervision and the status compared them as
-- written and took only "/..." for absolute, so on Windows nothing matched: a saved Cargo.toml did not
-- restart bacon-ls, "deps resolving" never showed. has("win32") is stubbed so these run everywhere; the drive letter is what differs there (backslashes are
-- turned by vim.fs.normalize only on Windows itself).
local H = require("xyno_rust_test.helpers")

local status = require("xyno_rust.lsp_status")

local saved = {}
local function stub(t, k, v)
  saved[#saved + 1] = { t, k, t[k] }
  t[k] = v
end

local cmds

local function windows(buffer_name, root)
  local has = vim.fn.has
  stub(vim.fn, "has", function(f)
    if f == "win32" then
      return 1
    end
    return has(f)
  end)
  stub(vim.api, "nvim_buf_get_name", function()
    return buffer_name
  end)
  local bacon = { id = 9901, name = "bacon_ls", config = { root_dir = root }, attached_buffers = {} }
  stub(vim.lsp, "get_clients", function(f)
    return (not f or not f.name or f.name == "bacon_ls") and { bacon } or {}
  end)
  cmds = {}
  local cmd = vim.cmd
  stub(
    vim,
    "cmd",
    setmetatable({}, {
      __call = function(_, str)
        cmds[#cmds + 1] = str
      end,
      __index = cmd,
    })
  )
end

describe("Windows paths", function()
  after_each(function()
    status.deps_clear()
    for i = #saved, 1, -1 do
      local s = saved[i]
      s[1][s[2]] = s[3]
    end
    saved = {}
    require("xyno_rust.rust_restart").teardown()
  end)

  it("a saved Cargo.toml below the server's root restarts bacon-ls and shows 'deps resolving'", function()
    local buf = vim.api.nvim_create_buf(false, true)
    windows("D:/ws/src/main.rs", "d:/ws")
    local rr = require("xyno_rust.rust_restart")
    H.eq(true, rr.manifest_saved("D:/ws/Cargo.toml", buf)) -- (vim.fs.basename splits at "\\" only on Windows itself)
    H.eq("deps resolving", status.deps(buf))
    H.wait_for(function()
      return vim.tbl_contains(cmds, "lsp restart bacon_ls")
    end, 3000, "the debounced restart")
  end)

  it("a manifest outside every server root does nothing", function()
    local buf = vim.api.nvim_create_buf(false, true)
    windows("D:/other/src/main.rs", "d:/ws")
    H.eq(false, require("xyno_rust.rust_restart").manifest_saved("D:/wsx/Cargo.toml", buf))
    H.is_nil(status.deps(buf))
  end)
end)
