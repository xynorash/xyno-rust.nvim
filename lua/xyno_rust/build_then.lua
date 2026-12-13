-- "Build, and only if that succeeded run this", with no shell in between: every word reaches its program as it
-- is. Windows needs it for the profiler items (there is no POSIX sh, and a cmd.exe line would read %VAR%, ^, &
-- and quotes inside the program's arguments).
--
--   nvim --clean -l build_then.lua <n> <n words of the build> <words of the second command>
--
-- Both children share this process's terminal. The status is the first failing command's, else the second's;
-- 127 when a program cannot be started. Ctrl-C is left to the children (samply stops the program and writes
-- its profile), so it does not end this runner first.
local M = {}

local script = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))

--- The argv that runs `build`, then `after`.
---@param build string[]
---@param after string[]
---@return string[]
function M.argv(build, after)
  local argv = { vim.v.progpath, "--clean", "-l", script, tostring(#build) }
  vim.list_extend(argv, build)
  return vim.list_extend(argv, after)
end

local function run(argv)
  local code
  local handle, err = vim.uv.spawn(argv[1], { args = vim.list_slice(argv, 2), stdio = { 0, 1, 2 } }, function(c, sig)
    code = c ~= 0 and c or (sig ~= 0 and 128 + sig or 0)
  end)
  if not handle then
    io.stderr:write(("xyno-rust: cannot start %s: %s\n"):format(argv[1], tostring(err)))
    return 127
  end
  while not code do
    vim.wait(1000, function()
      return code ~= nil
    end, 20) -- an interrupted wait (Ctrl-C) waits again
  end
  handle:close()
  return code
end

-- run as a script (`nvim -l build_then.lua ...`), not required as a module
if arg and arg[0] and vim.fs.basename((arg[0]:gsub("\\", "/"))) == "build_then.lua" then
  local interrupt = vim.uv.new_signal()
  interrupt:start("sigint", function() end)
  local n = tonumber(arg[1]) or 0
  local code = run(vim.list_slice(arg, 2, n + 1))
  if code == 0 then
    code = run(vim.list_slice(arg, n + 2, #arg))
  end
  os.exit(code)
end

return M
