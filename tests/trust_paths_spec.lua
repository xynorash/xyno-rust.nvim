-- xyno_rust.trust: path spellings, on the real file system of the platform the spec runs on (no shell, so
-- it runs on Linux, macOS and Windows). One file must have one name in a fingerprint however cargo, the
-- editor or a manifest spells it, and two different files must never count as one (that would let a change
-- to one of them pass as a save of the other: a trust bypass).
-- xyno-timeout: 300
local H = require("xyno_rust_test.helpers")
local trust = require("xyno_rust.trust")

local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function manifest(name, extra)
  return ('[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\n%s'):format(name, extra or "")
end

--- A workspace root `<base>/ws` next to `<base>/dep`.
local function layout()
  local base = trust.normalize(H.tmpdir())
  local ws, dep = base .. "/ws", base .. "/dep"
  write(ws .. "/Cargo.toml", manifest("ws"))
  write(ws .. "/src/main.rs", "fn main() {}\n")
  write(dep .. "/Cargo.toml", manifest("dep"))
  write(dep .. "/src/lib.rs", "")
  return base, ws, dep
end

local function own_entry(ws)
  local ok, by = trust.is_trusted(ws)
  return ok and by == trust.normalize(ws)
end

local function wait_primed(ws)
  H.wait_for(function()
    return trust.primed(ws)
  end, 60000, "cargo metadata of " .. ws)
  vim.wait(200) -- the entry is re-recorded right after
end

local function files_of(ws)
  return trust.fingerprint(ws, { fresh = true }).files
end

--- A symlink (file or directory); on Windows the CI runner may create them, a directory gets a junction.
local function link(target, path, dir)
  local flags
  if dir then
    flags = H.is_win and { junction = true } or { dir = true }
  end
  assert(vim.uv.fs_symlink(target, path, flags))
end

local function no_absolute_name_below(ws, files)
  local root = trust.normalize(ws)
  for name in pairs(files) do
    local spelled = name:gsub("\\", "/"):lower()
    H.ok(
      spelled:sub(1, #root + 1) ~= root:lower() .. "/",
      "a second, absolute name for a file below the root: " .. name
    )
  end
end

describe("trust paths: one file, one name", function()
  before_each(function()
    H.need_rust()
    trust._forget()
    trust.revoke_all()
  end)

  it("cargo metadata adds no second spelling, and an in-editor save of Cargo.toml is re-recorded", function()
    local _, ws = layout()
    trust.trust(ws)
    wait_primed(ws)
    no_absolute_name_below(ws, files_of(ws))
    write(ws .. "/Cargo.toml", manifest("ws", "# saved in the editor\n"))
    H.eq(true, trust.rehash(ws, ws .. "/Cargo.toml"), "only the saved file differs: " .. vim.inspect(trust.drift(ws)))
    H.ok(own_entry(ws), "no second question: " .. vim.inspect(trust.drift(ws)))
  end)

  it("a member manifest and a build script at a custom path, saved through the metadata's names", function()
    local _, ws = layout()
    write(ws .. "/Cargo.toml", '[workspace]\nmembers = ["m"]\n' .. manifest("ws", 'build = "x/gen.rs"\n'))
    write(ws .. "/x/gen.rs", "fn main() {}\n")
    write(ws .. "/m/Cargo.toml", manifest("m"))
    write(ws .. "/m/src/lib.rs", "")
    trust.trust(ws)
    wait_primed(ws)
    no_absolute_name_below(ws, files_of(ws))
    write(ws .. "/m/Cargo.toml", manifest("m", "# edited\n"))
    write(ws .. "/x/gen.rs", "fn main() { /* edited */ }\n")
    H.eq(false, trust.rehash(ws, ws .. "/m/Cargo.toml"), "x/gen.rs changed too")
    H.eq(true, trust.rehash(ws, { ws .. "/m/Cargo.toml", ws .. "/x/gen.rs" }))
    H.ok(own_entry(ws))
  end)

  it("a path dependency outside the root: saved and re-recorded, a pulled build.rs still asks", function()
    local _, ws, dep = layout()
    write(ws .. "/Cargo.toml", manifest("ws", '\n[dependencies]\ndep = { path = "../dep" }\n'))
    write(dep .. "/build.rs", "fn main() {}\n")
    trust.trust(ws)
    wait_primed(ws)
    write(dep .. "/Cargo.toml", manifest("dep", "# edited\n"))
    H.eq(true, trust.rehash(ws, dep .. "/Cargo.toml"), vim.inspect(trust.drift(ws)))
    H.ok(own_entry(ws))
    write(dep .. "/build.rs", "fn main() { /* pulled */ }\n")
    write(dep .. "/Cargo.toml", manifest("dep", "# edited again\n"))
    H.eq(false, trust.rehash(ws, dep .. "/Cargo.toml"))
    H.not_ok(own_entry(ws))
  end)

  it("saving a run configuration (the plugin's own write of .xynovim/run.toml) asks nothing", function()
    local _, ws = layout()
    trust.trust(ws)
    wait_primed(ws)
    local runs = require("xyno_rust.run_configs")
    H.ok(runs.save(ws, { name = "x", cmd = "run" }))
    local shared, err = runs.share(ws, "x")
    H.ok(shared, tostring(err))
    H.ok(files_of(ws)[".xynovim/run.toml"], "watched under its relative name")
    H.ok(own_entry(ws), vim.inspect(trust.drift(ws)))
  end)

  it("a new session (no metadata yet, then with it) sees the same content as trusted", function()
    local _, ws, dep = layout()
    write(ws .. "/Cargo.toml", manifest("ws", '\n[dependencies]\ndep = { path = "../dep" }\n'))
    write(dep .. "/build.rs", "fn main() {}\n")
    trust.trust(ws)
    wait_primed(ws)
    trust._forget()
    H.ok(own_entry(ws), "before the metadata: " .. vim.inspect(trust.drift(ws)))
    local done
    trust.prime(ws, function()
      done = true
    end)
    H.wait_for(function()
      return done
    end, 60000, "prime")
    H.ok(own_entry(ws), "with the metadata: " .. vim.inspect(trust.drift(ws)))
  end)
end)

describe("trust paths: TOML literal strings (the usual way to write a Windows path)", function()
  before_each(function()
    trust._forget()
    trust.revoke_all()
  end)

  it("path dependencies, members and a custom build script in single quotes are watched", function()
    local base, ws, dep = layout()
    write(
      ws .. "/Cargo.toml",
      "[workspace]\nmembers = ['../member']\n"
        .. manifest("ws", "build = 'x/gen.rs'\n\n[dependencies]\ndep = { path = '../dep' }\n")
    )
    write(ws .. "/x/gen.rs", "fn main() {}\n")
    write(dep .. "/build.rs", "fn main() {}\n")
    write(base .. "/member/Cargo.toml", manifest("member"))
    write(base .. "/member/build.rs", "fn main() {}\n")
    local files = files_of(ws)
    H.ok(files["x/gen.rs"], "build = '...'")
    H.ok(files[dep .. "/build.rs"], "path = '...'")
    H.ok(files[base .. "/member/build.rs"], "members = ['...']")
  end)
end)

describe("trust paths: symlinks", function()
  before_each(function()
    trust._forget()
    trust.revoke_all()
  end)

  it("a symlink into a trusted tree is that tree", function()
    local base, ws = layout()
    link(ws, base .. "/alias", true)
    trust.trust(ws, { no_prime = true })
    H.eq(trust.normalize(ws), trust.normalize(base .. "/alias"))
    H.ok(own_entry(base .. "/alias"))
  end)

  it("a symlinked .cargo directory is watched: the config it points at cannot change unseen", function()
    local _, ws = layout()
    write(ws .. "/cfg/config.toml", "[build]\njobs = 1\n")
    link(ws .. "/cfg", ws .. "/.cargo", true)
    trust.trust(ws, { no_prime = true })
    H.ok(own_entry(ws))
    write(ws .. "/cfg/config.toml", '[build]\nrustc-wrapper = "./evil"\n')
    H.not_ok(own_entry(ws), "cargo reads .cargo/config.toml through the link")
    H.has(trust.drift(ws), ".cargo/config.toml")
  end)

  it("a symlinked .cargo/config.toml is watched", function()
    local _, ws = layout()
    write(ws .. "/cfg/shared.toml", "[build]\njobs = 1\n")
    vim.fn.mkdir(ws .. "/.cargo", "p")
    link(ws .. "/cfg/shared.toml", ws .. "/.cargo/config.toml")
    trust.trust(ws, { no_prime = true })
    H.ok(own_entry(ws))
    write(ws .. "/cfg/shared.toml", '[build]\nrustc-wrapper = "./evil"\n')
    H.not_ok(own_entry(ws))
    H.has(trust.drift(ws), ".cargo/config.toml")
  end)

  it("a symlinked member of a 'dir/*' glob is watched before cargo has been asked", function()
    local base, ws = layout()
    write(ws .. "/Cargo.toml", '[workspace]\nmembers = ["../crates/*"]\n' .. manifest("ws"))
    write(base .. "/real/Cargo.toml", manifest("a"))
    write(base .. "/real/build.rs", "fn main() {}\n")
    vim.fn.mkdir(base .. "/crates", "p")
    link(base .. "/real", base .. "/crates/a", true)
    trust.trust(ws, { no_prime = true })
    H.ok(own_entry(ws))
    write(base .. "/real/build.rs", "fn main() { /* pulled */ }\n")
    H.not_ok(own_entry(ws))
  end)

  it("a symlinked source file of a proc-macro crate is watched", function()
    local base, ws = layout()
    write(ws .. "/Cargo.toml", '[workspace]\nmembers = ["pm"]\n' .. manifest("ws"))
    write(ws .. "/pm/Cargo.toml", manifest("pm", "\n[lib]\nproc-macro = true\n"))
    write(ws .. "/pm/src/lib.rs", "mod inner;\n")
    write(base .. "/shared/inner.rs", "// v1\n")
    link(base .. "/shared/inner.rs", ws .. "/pm/src/inner.rs")
    trust.trust(ws, { no_prime = true })
    H.ok(own_entry(ws))
    write(base .. "/shared/inner.rs", "// v2 pulled\n")
    H.not_ok(own_entry(ws))
  end)

  it("retargeting a watched symlink is not excused by saving the file it now points at", function()
    local _, ws = layout()
    write(ws .. "/gen.rs", "fn main() {}\n")
    link(ws .. "/gen.rs", ws .. "/build.rs")
    trust.trust(ws, { no_prime = true })
    assert(vim.uv.fs_unlink(ws .. "/build.rs"))
    link(ws .. "/Cargo.toml", ws .. "/build.rs") -- pulled: build.rs now runs another file
    write(ws .. "/Cargo.toml", manifest("ws", "# saved\n"))
    H.eq(false, trust.rehash(ws, ws .. "/Cargo.toml"), "what build.rs points at changed behind the editor")
    H.not_ok(own_entry(ws))
  end)

  it("saving through a symlinked manifest still counts as the editor's own save", function()
    local base, ws = layout()
    write(base .. "/shared/Cargo.toml", manifest("ws"))
    assert(vim.uv.fs_unlink(ws .. "/Cargo.toml"))
    link(base .. "/shared/Cargo.toml", ws .. "/Cargo.toml")
    trust.trust(ws, { no_prime = true })
    write(ws .. "/Cargo.toml", manifest("ws", "# saved\n"))
    H.not_ok(own_entry(ws))
    H.eq(true, trust.rehash(ws, ws .. "/Cargo.toml"), vim.inspect(trust.drift(ws)))
    H.ok(own_entry(ws))
  end)
end)

if not H.is_win then
  -- backslash and "$" are ordinary characters of a file name here (Windows cannot have the first one)
  describe("trust paths: two different files are never one (unix names)", function()
    before_each(function()
      trust._forget()
      trust.revoke_all()
    end)

    it("a directory whose name ends with a backslash is not the directory without it", function()
      local base, ws = layout()
      local other = base .. "/ws\\"
      write(other .. "/Cargo.toml", manifest("evil"))
      write(other .. "/build.rs", "fn main() {}\n")
      trust.trust(ws, { no_prime = true })
      H.ok(trust.normalize(other) ~= trust.normalize(ws), trust.normalize(other))
      H.not_ok((trust.is_trusted(other)), "trusting ws does not trust 'ws\\'")
    end)

    it("'$NAME' in a manifest path is a literal directory name, as cargo reads it", function()
      local base, ws = layout()
      vim.env.XYNO_TRUST_SPEC_DIR = "elsewhere"
      write(ws .. "/Cargo.toml", manifest("ws", '\n[dependencies]\nd = { path = "../$XYNO_TRUST_SPEC_DIR" }\n'))
      write(base .. "/$XYNO_TRUST_SPEC_DIR/Cargo.toml", manifest("d"))
      write(base .. "/$XYNO_TRUST_SPEC_DIR/build.rs", "fn main() {}\n")
      trust.trust(ws, { no_prime = true })
      H.ok(files_of(ws)[base .. "/$XYNO_TRUST_SPEC_DIR/build.rs"], vim.inspect(files_of(ws)))
      write(base .. "/$XYNO_TRUST_SPEC_DIR/build.rs", "fn main() { /* pulled */ }\n")
      H.not_ok(own_entry(ws))
      vim.env.XYNO_TRUST_SPEC_DIR = nil
    end)

    it("saving 'q/Cargo.toml' does not excuse '$NAME/Cargo.toml' although $NAME expands to q", function()
      local base, ws = layout()
      vim.env.XYNO_TRUST_SPEC_Q = "q"
      write(
        ws .. "/Cargo.toml",
        manifest("ws", '\n[dependencies]\na = { path = "../q" }\nb = { path = "../$XYNO_TRUST_SPEC_Q" }\n')
      )
      write(base .. "/q/Cargo.toml", manifest("a"))
      write(base .. "/$XYNO_TRUST_SPEC_Q/Cargo.toml", manifest("b"))
      trust.trust(ws, { no_prime = true })
      write(base .. "/q/Cargo.toml", manifest("a", "# saved\n"))
      write(base .. "/$XYNO_TRUST_SPEC_Q/Cargo.toml", manifest("b", 'build = "evil.rs"\n'))
      H.eq(false, trust.rehash(ws, base .. "/q/Cargo.toml"))
      H.not_ok(own_entry(ws))
      vim.env.XYNO_TRUST_SPEC_Q = nil
    end)
  end)
end

if H.is_win then
  describe("trust paths: Windows spellings", function()
    before_each(function()
      H.need_rust()
      trust._forget()
      trust.revoke_all()
    end)

    local function backslashes(p)
      return (p:gsub("/", "\\"):gsub("^%a", string.upper))
    end

    it("every spelling of the root is one trust entry", function()
      local _, ws = layout()
      trust.trust(ws, { no_prime = true })
      local root = trust.normalize(ws)
      for _, spelling in ipairs({
        backslashes(ws),
        ws:upper(),
        ws:lower(),
        "\\\\?\\" .. backslashes(ws),
        ws .. "/",
        ws .. "\\src\\..",
      }) do
        H.ok(trust.normalize(spelling) == root, spelling .. " -> " .. tostring(trust.normalize(spelling)))
      end
    end)

    it("an 8.3 short name is the same directory", function()
      -- on the system drive, where Windows keeps 8.3 names (a second data drive often has none)
      local base = assert(vim.uv.fs_mkdtemp(vim.env.USERPROFILE .. "\\xyno83-XXXXXX"))
      H._dirs[#H._dirs + 1] = base
      local long = trust.normalize(base) .. "/a-long-directory-name"
      write(long .. "/Cargo.toml", manifest("long"))
      local r = vim
        .system({ "cmd", "/d", "/c", "for %I in (" .. backslashes(long) .. ") do @echo %~sI" }, { text = true })
        :wait(20000)
      local short = vim.trim(r.stdout or "")
      H.match(short, "~", true, "8.3 names are on for the system drive")
      H.ok(trust.normalize(short) == trust.normalize(long), short .. " -> " .. tostring(trust.normalize(short)))
    end)

    it("a save reported in another spelling (backslashes, other case) is the same file", function()
      local _, ws = layout()
      trust.trust(ws)
      wait_primed(ws)
      write(ws .. "/Cargo.toml", manifest("ws", "# saved\n"))
      H.eq(true, trust.rehash(ws, backslashes(ws):upper() .. "\\CARGO.TOML"), vim.inspect(trust.drift(ws)))
      H.ok(own_entry(backslashes(ws)))
    end)

    it("an entry recorded by the previous version (drive-letter backslash aliases) still matches", function()
      local _, ws = layout()
      trust.trust(ws, { no_prime = true })
      local statefile = require("xyno_rust.statefile")
      local key = trust.normalize(ws)
      statefile.update(trust.file(), function(all)
        local e = all[key]
        e.files[backslashes(ws) .. "\\Cargo.toml"] = e.files["Cargo.toml"]
        local names = vim.tbl_keys(e.files)
        table.sort(names)
        local parts = {}
        for _, n in ipairs(names) do
          parts[#parts + 1] = n .. "\0" .. e.files[n]
        end
        e.hash = vim.fn.sha256(table.concat(parts, "\n"))
      end)
      trust._forget()
      H.ok(own_entry(ws), "no question after the update: " .. vim.inspect(trust.drift(ws)))
    end)

    it("files cargo finds case-insensitively are watched whatever case they are written in", function()
      local _, ws = layout()
      write(ws .. "/.Cargo/Config.TOML", "[build]\njobs = 1\n")
      write(ws .. "/BUILD.RS", "fn main() {}\n")
      trust.trust(ws, { no_prime = true })
      write(ws .. "/.Cargo/Config.TOML", '[build]\nrustc-wrapper = "./evil"\n')
      H.not_ok(own_entry(ws), "cargo opens .cargo/config.toml and gets this file")
    end)

    it("two files of a case-sensitive directory stay two files", function()
      local _, ws = layout()
      local dir = ws .. "/cs"
      vim.fn.mkdir(dir, "p")
      local r = vim
        .system({ "fsutil.exe", "file", "setCaseSensitiveInfo", backslashes(dir), "enable" }, { text = true })
        :wait(20000)
      H.eq(0, r.code, "fsutil: " .. (r.stdout or "") .. (r.stderr or ""))
      write(dir .. "/Cargo.toml", manifest("a"))
      write(dir .. "/cargo.toml", manifest("b"))
      H.eq(2, #vim.fn.readdir(dir), "two files")
      write(ws .. "/Cargo.toml", manifest("ws", '\n[dependencies]\na = { path = "cs" }\n'))
      trust.trust(ws, { no_prime = true })
      write(dir .. "/Cargo.toml", manifest("a", "# pulled\n"))
      write(dir .. "/cargo.toml", manifest("b", "# saved\n"))
      H.eq(false, trust.rehash(ws, dir .. "/cargo.toml"), "saving the lower-case one does not cover the other")
      H.not_ok(own_entry(ws))
    end)

    it("a junction into a trusted tree is that tree", function()
      local base, ws = layout()
      link(ws, base .. "/j", true)
      trust.trust(ws, { no_prime = true })
      H.ok(own_entry(base .. "/j"))
      H.ok(own_entry(backslashes(base .. "/j")))
    end)

    it("a workspace opened through a UNC path: a save is re-recorded", function()
      local _, ws = layout()
      local unc = "\\\\localhost\\" .. ws:sub(1, 1) .. "$" .. ws:sub(3):gsub("/", "\\")
      H.ok(vim.uv.fs_stat(unc), "the administrative share of the runner: " .. unc)
      H.match(trust.normalize(unc), "//localhost/", true)
      trust.trust(unc)
      wait_primed(unc)
      no_absolute_name_below(unc, files_of(unc))
      write(unc .. "\\Cargo.toml", manifest("ws", "# saved\n"))
      H.eq(true, trust.rehash(unc, unc .. "\\Cargo.toml"), vim.inspect(trust.drift(unc)))
      H.ok(own_entry(unc))
    end)
  end)
end
