-- xyno-timeout: 600
-- xyno-os: linux (perf)
-- Recording for real: cargo build, `perf record`, `perf script`, the parsed profile. Needs a perf that an
-- ordinary user may use (kernel.perf_event_paranoid <= 2); XYNO_REQUIRE_PERF=1 (CI) turns the skip into
-- a failure.
local H = require("xyno_rust_test.helpers")
require("xyno_rust").setup()
local P = require("xyno_rust.profiler")

local function need_perf()
  H.need_rust()
  local ok = vim.fn.executable("perf") == 1
  if ok then
    local f = H.tmpdir() .. "/probe.data"
    ok = vim.system({ "perf", "record", "-N", "-e", "task-clock:u", "-o", f, "--", "true" }):wait(30000).code == 0
  end
  if not ok and vim.env.XYNO_REQUIRE_PERF ~= "1" then
    H.skip_file("perf cannot record here (not installed, or kernel.perf_event_paranoid > 2)")
  end
  H.ok(ok, "perf cannot record here although XYNO_REQUIRE_PERF=1")
end

local function line_of(file, pattern)
  for i, l in ipairs(vim.fn.readfile(file)) do
    if l:find(pattern, 1, true) then
      return i
    end
  end
end

--- What a profile of the hotpath fixture must show.
local function check(p, dir)
  H.ok(p.samples > 20, "samples: " .. p.samples)
  local spin = p.funcs["hotpath::work::spin"]
  H.ok(spin and spin.self > p.samples / 10, vim.inspect(P.hot(p, 8)))
  H.ok(p.funcs["hotpath::main"], "the caller of the hot functions is in the stacks: " .. vim.inspect(P.hot(p, 8)))
  H.ok(p.funcs["hotpath::work::fib"])
  H.is_nil(p.funcs["<u64>::wrapping_mul"], "inlined std frames count as the line that calls them")
  local work = vim.uv.fs_realpath(dir .. "/src/work.rs")
  H.eq(work, spin.path)
  H.eq(line_of(work, "wrapping_mul"), spin.line)
  H.ok(p.lines[work][spin.line].self > 0)
  local main = vim.uv.fs_realpath(dir .. "/src/main.rs")
  H.ok(p.lines[main][line_of(main, "work::spin(i)")].total > 0, vim.inspect(p.lines[main]))
  H.ok(p.unit_ns and p.unit_ns > 0, "a clock event gives time")
end

describe("run configuration with profiler = perf", function()
  it("its command line records and converts on a default kernel setting", function()
    need_perf()
    local R = require("xyno_rust.run_configs")
    local dir = H.fixture("hotpath")
    local meta = vim.json.decode(
      vim
        .system({ "cargo", "metadata", "--no-deps", "--format-version", "1" }, { cwd = dir, text = true })
        :wait().stdout
    )
    local built = assert(R.build({ name = "p", cmd = "run", bin = "hotpath", profiler = "perf" }, {}, meta))
    local r = vim.system(built.argv, { cwd = dir, text = true, env = built.env }):wait(300000)
    H.eq(0, r.code, r.stderr)
    local script = meta.target_directory .. "/xyno-profile/perf.script"
    local profile
    P.open_file(script, function(p, err)
      H.is_nil(err)
      profile = p
    end, { root = dir })
    H.wait_for(function()
      return profile
    end, 30000, "parsed")
    check(profile, dir)
  end)
end)

describe(":RustProfile record", function()
  local Rec = require("xyno_rust.profile_record")
  local trust = require("xyno_rust.trust")

  local function workspace()
    local dir = H.fixture("hotpath")
    vim.cmd("cd " .. vim.fn.fnameescape(dir))
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/main.rs"))
    trust.trust(vim.uv.fs_realpath(dir))
    return dir
  end

  local function record(cmd)
    local result
    Rec.on_done = function(profile, err)
      result = { profile = profile, err = err }
    end
    vim.cmd(cmd)
    H.wait_for(function()
      return result
    end, 400000, "recording of " .. cmd)
    Rec.on_done = nil
    H.is_nil(result.err)
    return result.profile
  end

  it("builds, runs under perf in a terminal and hands over the parsed profile", function()
    need_perf()
    local dir = workspace()
    local p = record("RustProfile record hotpath")
    check(p, dir)
    local found = P.find(dir)
    H.match(found[1].path, "xyno%-profile/bin%-hotpath%-%d+%-%d+%.perf$")
    H.is_nil(Rec.running)
  end)

  it("an untrusted workspace is asked first and nothing is built when refused", function()
    need_perf()
    local dir = workspace()
    trust.revoke(vim.uv.fs_realpath(dir))
    local asked
    local orig = trust.require
    trust.require = function(_, what, cb)
      asked = what
      cb(false)
    end
    local ran = false
    local term = Rec.terminal
    Rec.terminal = function()
      ran = true
    end
    vim.cmd("RustProfile record hotpath")
    H.wait_for(function()
      return asked
    end, 60000, "the question")
    Rec.terminal = term
    trust.require = orig
    H.match(asked, "run bin hotpath under perf", true)
    H.not_ok(ran)
    H.is_nil(vim.uv.fs_stat(dir .. "/target"))
  end)

  it("records the unit test under the cursor", function()
    need_perf()
    local dir = workspace()
    vim.fn.writefile({
      "#[cfg(test)]",
      "mod tests {",
      "    #[test]",
      "    fn spins_a_lot() {",
      "        let mut acc = 0u64;",
      "        for i in 0..3000u64 {",
      "            acc = acc.wrapping_add(super::spin(i));",
      "        }",
      "        assert!(acc != 1);",
      "    }",
      "}",
    }, dir .. "/src/work.rs", "a")
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/work.rs"))
    vim.fn.search("assert!")
    H.eq("spins_a_lot", Rec.test_at_cursor(vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.fn.line(".")))
    local p = record("RustProfile test")
    H.ok(p.funcs["hotpath::work::spin"], vim.inspect(P.hot(p, 5)))
    H.ok(p.funcs["hotpath::work::tests::spins_a_lot"], vim.inspect(vim.tbl_keys(p.funcs)))
  end)

  it("build flags keep the user's rustflags", function()
    local args, env = Rec.rustflags(H.tmpdir())
    H.eq({ "--config", 'build.rustflags=["-Cforce-frame-pointers=yes"]' }, args)
    H.eq({}, env)
    local d = H.tmpdir()
    vim.fn.mkdir(d .. "/.cargo", "p")
    vim.fn.writefile({ "[target.'cfg(unix)']", 'rustflags = ["-Cdebuginfo=1"]' }, d .. "/.cargo/config.toml")
    args = Rec.rustflags(d)
    H.eq('target."cfg(all())".rustflags=["-Cforce-frame-pointers=yes"]', args[2])
    vim.env.RUSTFLAGS = "-Copt-level=1"
    args, env = Rec.rustflags(d)
    vim.env.RUSTFLAGS = nil
    H.eq({}, args)
    H.eq("-Copt-level=1 -Cforce-frame-pointers=yes", env.RUSTFLAGS)
  end)

  it("says which sysctl to set when the kernel forbids perf", function()
    local file = H.tmpdir() .. "/paranoid"
    vim.fn.writefile({ "4" }, file)
    local orig = Rec.PARANOID_FILE
    Rec.PARANOID_FILE = file
    local ok, why = Rec.check()
    Rec.PARANOID_FILE = orig
    H.not_ok(ok)
    H.match(why, "sudo sysctl kernel.perf_event_paranoid=2", true)
  end)
end)

describe(":RustProfile stop, and the view afterwards", function()
  local Rec = require("xyno_rust.profile_record")
  local trust = require("xyno_rust.trust")

  local function views()
    local n = 0
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local ft = vim.bo[vim.api.nvim_win_get_buf(w)].filetype
      n = n + ((ft == "xyno-profile" or ft == "xyno-flame") and 1 or 0)
    end
    return n
  end

  it("stops a program that never ends and shows what was sampled; R records into the same window", function()
    need_perf()
    pcall(vim.cmd, "silent! only")
    local dir = H.fixture("hotpath")
    vim.fn.writefile({
      "mod work;",
      "",
      "fn main() {",
      "    let mut acc = 0u64;",
      "    let mut i = 0u64;",
      "    loop {",
      "        acc = acc.wrapping_add(work::spin(i) + work::fib(3));",
      "        i += 1;",
      "        if i % 1000 == 0 {",
      '            println!("round {i} {acc}");',
      "        }",
      "    }",
      "}",
    }, dir .. "/src/main.rs")
    vim.cmd("cd " .. vim.fn.fnameescape(dir))
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/src/main.rs"))
    trust.trust(vim.uv.fs_realpath(dir))
    local result
    Rec.on_done = function(profile, err)
      result = { profile = profile, err = err }
    end
    local function run_and_stop(start)
      result = nil
      start()
      H.wait_for(function()
        local r = Rec.running
        local st = r and vim.uv.fs_stat(r.data)
        return st and st.size > 4096
      end, 300000, "recording under way")
      vim.cmd("RustProfile stop")
      H.wait_for(function()
        return result
      end, 120000, "stopped and read")
      H.is_nil(result.err)
      H.ok(result.profile.funcs["hotpath::work::spin"], vim.inspect(vim.tbl_keys(result.profile.funcs)))
      return result.profile
    end
    local p = run_and_stop(function()
      vim.cmd("RustProfile record hotpath")
    end)
    H.ok(p.mtime and p.mtime > 0, "the profile knows its age")
    Rec.on_done = nil
    -- show twice, as two recordings do: one view window
    local P2 = require("xyno_rust.profiler")
    P2.show(p, "one")
    P2.show(p, "two")
    H.eq(1, views())
    -- a source file changed after the profile says so next to its heat
    local Heat = require("xyno_rust.profile_heat")
    p.mtime = p.mtime - 3600
    Heat.show(p)
    local src = vim.fn.bufnr(vim.uv.fs_realpath(dir) .. "/src/main.rs")
    local marks = vim.api.nvim_buf_get_extmarks(src, Heat.ns, 0, -1, { details = true })
    H.match(marks[1][4].virt_text[1][1], "changed since the profile", true)
    Heat.clear()
  end)

  it("stop during the build ends the recording without a build error", function()
    need_perf()
    local dir = H.fixture("hotpath")
    vim.cmd("cd " .. vim.fn.fnameescape(dir))
    trust.trust(vim.uv.fs_realpath(dir))
    local result
    Rec.on_done = function(profile, err)
      result = { profile = profile, err = err }
    end
    vim.cmd("RustProfile record hotpath")
    H.wait_for(function()
      return Rec.running and Rec.running.job
    end, 60000, "build started")
    vim.cmd("RustProfile stop")
    H.wait_for(function()
      return result
    end, 120000, "ended")
    Rec.on_done = nil
    H.eq("recording stopped during the build", result.err)
    H.is_nil(Rec.running)
  end)
end)

describe(":checkhealth on a kernel that forbids perf", function()
  it("names the sysctl as information, not as a warning about this plugin", function()
    local Rec = require("xyno_rust.profile_record")
    if vim.fn.executable("perf") ~= 1 then
      H.skip_file("perf is not installed: the line under test is only printed with perf")
    end
    local file = H.tmpdir() .. "/paranoid"
    vim.fn.writefile({ "4" }, file)
    local orig_file, orig = Rec.PARANOID_FILE, {}
    Rec.PARANOID_FILE = file
    local said = {}
    for _, level in ipairs({ "start", "ok", "info", "warn", "error" }) do
      orig[level] = vim.health[level]
      vim.health[level] = function(msg)
        said[#said + 1] = { level, msg }
      end
    end
    local ok, err = pcall(function()
      require("xyno_rust.healthcheck").check()
    end)
    for level, fn in pairs(orig) do
      vim.health[level] = fn
    end
    Rec.PARANOID_FILE = orig_file
    H.ok(ok, err)
    local line
    for _, s in ipairs(said) do
      if s[2]:find("perf_event_paranoid", 1, true) then
        line = s
      end
    end
    H.ok(line, vim.inspect(said))
    H.eq("info", line[1])
    H.match(line[2], "sudo sysctl kernel.perf_event_paranoid=2", true)
  end)
end)
