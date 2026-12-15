-- xyno_rust.build_then: "build, then run" without any shell. Windows has no POSIX sh, and cmd.exe would read
-- %VAR%, ^, & and quotes inside the program's arguments: the profiler items use this runner there. The runner is
-- the same on every platform, so it is run for real everywhere.
local H = require("xyno_rust_test.helpers")
local T = require("xyno_rust.build_then")

local function script(dir, name, lines)
  local path = dir .. "/" .. name
  vim.fn.writefile(lines, path)
  return path
end

--- argv of a Lua script run by this same nvim.
local function lua(path, ...)
  return { vim.v.progpath, "--clean", "-l", path, ... }
end

-- what a shell would expand, split, glob or redirect
local LITERAL = {
  "a;",
  "$(id)",
  "`id`",
  "$HOME",
  "%PATH%",
  "!PATH!",
  "^&|<>",
  'say "hi"',
  "it's",
  "two words",
  "back\\slash\\",
  "*",
  "",
  "--flag=1",
}

describe("build_then.argv", function()
  it("is one argv: this nvim, the script, the length of the build, both commands", function()
    local argv = T.argv({ "cargo", "build", "a b" }, { "samply", "record", "x;y" })
    H.eq(vim.v.progpath, argv[1])
    H.eq({ "--clean", "-l" }, vim.list_slice(argv, 2, 3))
    H.ok(vim.uv.fs_stat(argv[4]), "the runner script exists: " .. argv[4])
    H.eq({ "3", "cargo", "build", "a b", "samply", "record", "x;y" }, vim.list_slice(argv, 5))
  end)

  it("runs the build, then the command with every argument literal", function()
    local dir = H.tmpdir()
    local out = dir .. "/out.json"
    local build = script(dir, "build.lua", { "io.stdout:write('built\\n')" })
    local after = script(dir, "after.lua", {
      "local f = assert(io.open(arg[1], 'wb'))",
      "f:write(vim.json.encode({ unpack(arg, 2) }))",
      "f:close()",
      "io.stdout:write('ran\\n')",
    })
    local r = vim.system(T.argv(lua(build), lua(after, out, unpack(LITERAL))), { text = true }):wait(60000)
    H.eq(0, r.code, (r.stderr or "") .. (r.stdout or ""))
    H.match(r.stdout, "built.*ran")
    H.eq(LITERAL, vim.json.decode(table.concat(vim.fn.readfile(out), "\n")))
  end)

  it("a failing build stops there and its status is the runner's", function()
    local dir = H.tmpdir()
    local out = dir .. "/ran"
    local build = script(dir, "build.lua", { "os.exit(3)" })
    local after = script(dir, "after.lua", { "io.open(arg[1], 'w'):close()" })
    local r = vim.system(T.argv(lua(build), lua(after, out)), { text = true }):wait(60000)
    H.eq(3, r.code)
    H.is_nil(vim.uv.fs_stat(out))
  end)

  it("the status of the second command is the runner's", function()
    local dir = H.tmpdir()
    local ok = script(dir, "ok.lua", {})
    local bad = script(dir, "bad.lua", { "os.exit(7)" })
    local r = vim.system(T.argv(lua(ok), lua(bad)), { text = true }):wait(60000)
    H.eq(7, r.code)
  end)

  it("a command that cannot be started is named", function()
    local dir = H.tmpdir()
    local ok = script(dir, "ok.lua", {})
    local r = vim.system(T.argv(lua(ok), { "xyno-no-such-tool" }), { text = true }):wait(60000)
    H.eq(127, r.code)
    H.match(r.stderr, "xyno-no-such-tool", true)
  end)
end)
