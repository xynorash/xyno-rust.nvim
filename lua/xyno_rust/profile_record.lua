-- Recording a profile without leaving the editor: build a cargo target with debug info and frame
-- pointers, run it under `perf record` in a terminal split, turn the data into text with source lines,
-- open it (profiler.lua). Linux perf only.
--
-- What makes it work for an ordinary user (kernel.perf_event_paranoid = 2, the kernel's default):
--   * only user space is sampled: event `task-clock:u`, `--user-callchains`
--   * call chains by frame pointer (the build adds -Cforce-frame-pointers=yes). DWARF unwinding is not used:
--     perf's unwinder loses the callers in binaries linked by rust-lld (perf 7.3, seen here)
-- A paranoid level of 3 or more (some distributions) forbids this too; then the message names the sysctl.
local M = {}

M.PROFILE = "xyno-profiling"
M.FREQUENCY = 997
M.FRAME_POINTERS = "-Cforce-frame-pointers=yes"
M.PARANOID_FILE = "/proc/sys/kernel/perf_event_paranoid"

local function notify(msg, level)
  vim.notify("xyno-rust: " .. msg, level or vim.log.levels.INFO)
end

-- ------------------------------------------------------------------ checks

function M.paranoid()
  local f = io.open(M.PARANOID_FILE, "r")
  if not f then
    return nil
  end
  local n = tonumber((f:read("*l")))
  f:close()
  return n
end

--- Whether recording can work here; false plus what to do otherwise.
function M.check()
  if vim.fn.has("linux") ~= 1 then
    return false, "recording needs Linux perf; open a profile file with :RustProfile <file> instead"
  end
  if vim.fn.executable("perf") ~= 1 then
    return false, "perf is not installed (your distribution's perf / linux-tools package)"
  end
  local level = M.paranoid()
  if level and level > 2 then
    return false,
      ("kernel.perf_event_paranoid is %d, which forbids perf for ordinary users; `sudo sysctl "):format(level)
        .. "kernel.perf_event_paranoid=2` allows it (add it to /etc/sysctl.d/ to keep it)"
  end
  return true
end

--- `perf record` of `argv` into `data`.
function M.record_argv(data, argv)
  local out = {
    "perf",
    "record",
    "-N", -- leave ~/.debug alone
    "-F",
    tostring(M.FREQUENCY),
    "-e",
    "task-clock:u",
    "--user-callchains",
    "--call-graph",
    "fp",
    "-o",
    data,
    "--",
  }
  return vim.list_extend(out, argv)
end

--- cargo's `--config` for the profile: release with debug info, defined on the command line.
function M.profile_flags(profile)
  profile = profile or M.PROFILE
  return {
    "--config",
    ('profile.%s.inherits="release"'):format(profile),
    "--config",
    ("profile.%s.debug=true"):format(profile),
    "--config",
    ('profile.%s.strip="none"'):format(profile),
  }
end

--- Does a cargo config of this workspace set target-specific rustflags? (They win over build.rustflags.)
local function target_rustflags(root)
  -- the host triple without running rustc (this is called on the main thread): architecture and OS
  local arch = ({ x64 = "x86_64", arm64 = "aarch64", x86 = "i686" })[jit.arch] or jit.arch
  local function is_host(triple)
    return triple:sub(1, #arch + 1) == arch .. "-" and triple:find("linux", 1, true) ~= nil
  end
  for k in pairs(vim.fn.environ()) do
    if k:match("^CARGO_TARGET_.*_RUSTFLAGS$") then
      return true
    end
  end
  local dirs = {}
  local d = root
  while d and d ~= "" do
    dirs[#dirs + 1] = d .. "/.cargo"
    local up = vim.fs.dirname(d)
    if up == d then
      break
    end
    d = up
  end
  dirs[#dirs + 1] = vim.env.CARGO_HOME or ((vim.env.HOME or "") .. "/.cargo")
  for _, dir in ipairs(dirs) do
    for _, name in ipairs({ "config.toml", "config" }) do
      local f = io.open(dir .. "/" .. name, "r")
      if f then
        local table_name = ""
        for line in f:lines() do
          local header = line:match("^%s*%[(.-)%]%s*$")
          if header then
            table_name = header
          else
            local key = line:match("^%s*([%w%._%-\"'%(%)=,%s]-)%s*=")
            local full = key and (table_name ~= "" and (table_name .. "." .. key) or key) or ""
            local target = full:match("^target%.(.+)%.rustflags$")
            if target then
              target = target:gsub("^[\"']", ""):gsub("[\"']$", "")
              if target:find("^cfg%(") or is_host(target) then
                f:close()
                return true
              end
            end
          end
        end
        f:close()
      end
    end
  end
  return false
end

--- How to add frame pointers to the build without dropping the user's own rustflags:
--- extra cargo arguments and environment.
function M.rustflags(root)
  local enc, plain = vim.env.CARGO_ENCODED_RUSTFLAGS, vim.env.RUSTFLAGS
  if enc then
    return {}, { CARGO_ENCODED_RUSTFLAGS = (enc ~= "" and (enc .. "\31") or "") .. M.FRAME_POINTERS }
  end
  if plain then
    return {}, { RUSTFLAGS = vim.trim(plain .. " " .. M.FRAME_POINTERS) }
  end
  local key = target_rustflags(root) and 'target."cfg(all())".rustflags' or "build.rustflags"
  return { "--config", ('%s=["%s"]'):format(key, M.FRAME_POINTERS) }, {}
end

-- ----------------------------------------------------------------- targets

local KINDS = { bin = 1, example = 2, test = 3, bench = 4, lib = 5 }

--- The recordable targets of a workspace (`cargo metadata --no-deps`).
function M.targets(meta)
  local out = {}
  for _, p in ipairs(meta.packages or {}) do
    for _, t in ipairs(p.targets) do
      local kind = t.kind[1]
      if kind == "rlib" or kind == "dylib" or kind == "cdylib" or kind == "staticlib" then
        kind = "lib"
      end
      if KINDS[kind] then
        out[#out + 1] = {
          kind = kind,
          name = t.name,
          package = p.name,
          dir = vim.fs.dirname(p.manifest_path),
          src = t.src_path,
          text = ("%s %s (%s)%s"):format(kind, t.name, p.name, kind == "lib" and "  unit tests" or ""),
        }
      end
    end
  end
  table.sort(out, function(a, b)
    if KINDS[a.kind] ~= KINDS[b.kind] then
      return KINDS[a.kind] < KINDS[b.kind]
    end
    return a.text < b.text
  end)
  return out
end

--- The cargo command that builds `target`; its stdout names the executable.
---@param ctx_flags string[] :RustContext features / target
function M.build_argv(target, ctx_flags, rust_args)
  local verb = (target.kind == "bench" and { "bench", "--no-run" })
    or (not target.harness and (target.kind == "bin" or target.kind == "example") and { "build" })
    or { "test", "--no-run" } -- test targets, and the unit tests of a lib or bin (`harness`)
  local argv = { "cargo" }
  vim.list_extend(argv, verb)
  vim.list_extend(argv, { "--profile", M.PROFILE })
  vim.list_extend(argv, M.profile_flags())
  vim.list_extend(argv, rust_args or {})
  vim.list_extend(argv, { "-p", target.package })
  if target.kind == "lib" then
    argv[#argv + 1] = "--lib"
  else
    vim.list_extend(argv, { "--" .. target.kind, target.name })
  end
  vim.list_extend(argv, ctx_flags or {})
  argv[#argv + 1] = "--message-format=json-render-diagnostics"
  return argv
end

--- The executable of `target` among cargo's JSON messages.
function M.executable(messages, target)
  for _, line in ipairs(messages) do
    local ok, m = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if ok and type(m) == "table" and m.reason == "compiler-artifact" and m.executable then
      local kind = m.target.kind[1]
      if kind == "rlib" or kind == "dylib" or kind == "cdylib" or kind == "staticlib" then
        kind = "lib"
      end
      local test = type(m.profile) == "table" and m.profile.test or false
      if m.target.name == target.name and kind == target.kind and (not target.harness or test) then
        return m.executable
      end
    end
  end
end

-- --------------------------------------------------------------- recording

M.running = nil ---@type table?

--- Specs replace this. Runs `argv` in a terminal split at the bottom; `done(code)` when it exits.
function M.terminal(argv, opts, done)
  local cur = vim.api.nvim_get_current_win()
  if M._term and vim.api.nvim_buf_is_valid(M._term) then
    pcall(vim.api.nvim_buf_delete, M._term, { force = true })
  end
  vim.cmd("botright " .. math.max(8, math.floor(vim.o.lines * 0.25)) .. "new")
  local buf = vim.api.nvim_get_current_buf()
  M._term = buf
  local job = vim.fn.jobstart(argv, {
    term = true,
    cwd = opts.cwd,
    env = opts.env and next(opts.env) and opts.env or nil,
    on_exit = function(_, code)
      vim.schedule(function()
        done(code)
      end)
    end,
  })
  vim.bo[buf].buflisted = false -- not a file: keep it off the buffer line
  vim.cmd("normal! G")
  vim.api.nvim_set_current_win(cur)
  return job
end

local function fail(msg)
  M.running = nil
  notify(msg, vim.log.levels.ERROR)
  if M.on_done then
    M.on_done(nil, msg)
  end
end

local function convert(run)
  local out = run.base .. ".perf"
  local argv = require("xyno_rust.profiler").script_args(run.data)
  notify("reading " .. vim.fs.basename(run.data) .. " (perf script)...")
  vim.system(
    vim.list_extend({ "sh", "-c", 'out=$1; shift; exec "$@" >"$out"', "sh", out }, argv),
    { text = true, cwd = run.root },
    function(r)
      vim.schedule(function()
        M.running = nil
        if r.code ~= 0 then
          return fail("perf script failed: " .. vim.trim((r.stderr or ""):sub(1, 300)))
        end
        local profiler = require("xyno_rust.profiler")
        profiler.open_file(out, M.on_done, { root = run.root })
      end)
    end
  )
end

local function record(run, exe)
  local argv = { exe }
  vim.list_extend(argv, run.args)
  local env = { CARGO_MANIFEST_DIR = run.target.dir }
  run.job = M.terminal(M.record_argv(run.data, argv), { cwd = run.target.dir, env = env }, function(code)
    local st = vim.uv.fs_stat(run.data)
    if not st or st.size < 1024 then
      return fail(("perf recorded nothing (exit %d): see the terminal"):format(code))
    end
    if code ~= 0 and not run.stopped then
      notify(("the program exited with %d; showing what was recorded"):format(code), vim.log.levels.WARN)
    end
    convert(run)
  end)
end

--- Build `target` of the workspace at `root` and record it with `args`. Asks for workspace trust.
---@param meta table cargo metadata --no-deps
function M.start(root, meta, target, args)
  local ok, why = M.check()
  if not ok then
    return fail(why)
  end
  if M.running then
    return notify("a recording is already running (:RustProfile stop ends it)", vim.log.levels.WARN)
  end
  require("xyno_rust.trust").require(
    root,
    ("cargo build, then run %s %s under perf"):format(target.harness and "the tests of" or target.kind, target.name),
    function(go)
      if not go then
        return
      end
      M.last = { root = root, meta = meta, target = target, args = args }
      local dir = meta.target_directory .. "/xyno-profile"
      vim.fn.mkdir(dir, "p")
      local base = ("%s/%s-%s-%s"):format(
        dir,
        target.harness and "test" or target.kind,
        target.name,
        os.date("%Y%m%d-%H%M%S")
      )
      local run = { root = root, target = target, args = args or {}, base = base, data = base .. ".perf.data" }
      M.running = run
      local rc = require("xyno_rust.rust_context")
      local rust_args, env = M.rustflags(root)
      local argv = M.build_argv(target, rc.cargo_flags(rc.get(root)), rust_args)
      local messages = base .. ".cargo.json"
      local wrapped = vim.list_extend({ "sh", "-c", 'out=$1; shift; exec "$@" >"$out"', "sh", messages }, argv)
      run.building = true
      run.job = M.terminal(wrapped, { cwd = root, env = env }, function(code)
        local lines = vim.uv.fs_stat(messages) and vim.fn.readfile(messages) or {}
        os.remove(messages)
        run.building = false
        if run.stopped then
          return fail("recording stopped during the build")
        end
        if code ~= 0 then
          return fail("the build failed: see the terminal")
        end
        local exe = M.executable(lines, target)
        if not exe then
          return fail(("cargo named no executable for %s %s"):format(target.kind, target.name))
        end
        record(run, exe)
      end)
    end
  )
end

--- Stop a running recording: the program gets an interrupt, perf writes what it has and the view opens.
function M.stop()
  if not (M.running and M.running.job) then
    return notify("nothing is being recorded")
  end
  M.running.stopped = true
  if M.running.building then
    return vim.fn.jobstop(M.running.job) -- cargo and its compilers
  end
  local ok, pid = pcall(vim.fn.jobpid, M.running.job)
  if ok then
    vim.uv.kill(pid, "sigint") -- perf: finish the data file
  end
end

local function workspace(cb)
  local rc = require("xyno_rust.rust_context")
  rc.root_async(nil, function(root)
    if not root then
      return notify("no Cargo.toml found", vim.log.levels.WARN)
    end
    require("xyno_rust.cargo").metadata_async(root, function(meta, err)
      if not meta then
        return notify("cargo metadata failed: " .. tostring(err), vim.log.levels.ERROR)
      end
      cb(root, meta)
    end)
  end)
end

--- :RustProfile record [name] [-- program args]
function M.command(rest)
  local ok, why = M.check()
  if not ok then
    return fail(why)
  end
  local name, prog = vim.trim(rest or ""), {}
  local before, after = (" " .. name .. " "):match("^(.-)%s%-%-%s(.*)$")
  if before then
    name = vim.trim(before)
    local split, err = require("xyno_rust.run_configs").split_args(vim.trim(after))
    if not split then
      return fail("program arguments: " .. err)
    end
    prog = split
  end
  workspace(function(root, meta)
    local targets = M.targets(meta)
    if name ~= "" then
      for _, t in ipairs(targets) do
        if t.name == name then
          return M.start(root, meta, t, prog)
        end
      end
      return fail(("no target %q in this workspace"):format(name))
    end
    if #targets == 1 then
      return M.start(root, meta, targets[1], prog)
    end
    vim.ui.select(targets, {
      prompt = "Record which target",
      format_item = function(t)
        return t.text
      end,
    }, function(t)
      if t then
        M.start(root, meta, t, prog)
      end
    end)
  end)
end

--- The name of the `#[test]` function around the cursor.
function M.test_at_cursor(lines, row)
  for i = row, 1, -1 do
    local name = lines[i]:match("^%s*[%w%s%(%)]-fn%s+([%w_]+)")
    if name then
      for j = i - 1, math.max(1, i - 8), -1 do
        if lines[j]:match("^%s*#%[.-test.-%]") then
          return name
        end
        if not lines[j]:match("^%s*#%[") and not lines[j]:match("^%s*//") then
          break
        end
      end
      return nil
    end
  end
end

--- The test target a source file belongs to: its integration test, else the unit tests of its package.
function M.test_target(targets, file)
  file = vim.fs.normalize(file)
  for _, t in ipairs(targets) do
    if t.kind == "test" and vim.fs.normalize(t.src) == file then
      return t
    end
  end
  local best
  for _, t in ipairs(targets) do
    local dir = vim.fs.normalize(t.dir) .. "/"
    if file:sub(1, #dir) == dir and (t.kind == "lib" or t.kind == "bin") then
      if not best or (t.kind == "lib" and best.kind ~= "lib") or vim.fs.normalize(t.src) == file then
        best = t
      end
    end
  end
  return best
end

--- :RustProfile test
function M.test()
  local ok, why = M.check()
  if not ok then
    return fail(why)
  end
  local name = M.test_at_cursor(vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.api.nvim_win_get_cursor(0)[1])
  if not name then
    return notify("no #[test] function at the cursor")
  end
  local file = vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0))
  workspace(function(root, meta)
    local target = M.test_target(M.targets(meta), file)
    if not target then
      return fail("this file belongs to no test target of the workspace")
    end
    M.start(root, meta, vim.tbl_extend("force", target, { harness = true }), { name })
  end)
end

--- Record the last recording's target again.
function M.again()
  if not M.last then
    return notify("nothing recorded yet in this session (:RustProfile record)")
  end
  M.start(M.last.root, M.last.meta, M.last.target, M.last.args)
end

return M
