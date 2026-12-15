-- xyno_rust.pathid with simulated Windows paths (runs everywhere: the file system's answers are a table),
-- and the trust fingerprint comparison built on it. tests/trust_paths_spec.lua runs on real file systems.
local H = require("xyno_rust_test.helpers")
local P = require("xyno_rust.pathid")

local real_win, real_realpath = P.win, P.realpath

--- A fake Windows file system: `files` in their on-disk spelling; a directory listed in `sensitive` compares
--- names exactly, everywhere else case does not matter (as NTFS does, per directory).
local function fs(files, sensitive)
  P.win = true
  P.realpath = function(p)
    local want = P.spell(p)
    for _, f in ipairs(files) do
      local dir = vim.fs.dirname(f)
      local exact = vim.tbl_contains(sensitive or {}, dir)
      if exact and f == want or not exact and f:lower() == want:lower() then
        return (f:gsub("/", "\\"):gsub("^%a", string.upper)) -- libuv answers in backslashes
      end
    end
  end
end

local function restore()
  P.win, P.realpath = real_win, real_realpath
end

describe("pathid on Windows paths", function()
  before_each(function()
    P.win = true
  end)
  after_each(restore)

  it("one spelling for separators, drive letter, verbatim prefixes, dots and trailing slashes", function()
    for _, p in ipairs({
      "C:\\ws\\Cargo.toml",
      "c:/ws/Cargo.toml",
      "c:\\ws\\\\Cargo.toml",
      "\\\\?\\C:\\ws\\Cargo.toml",
      "C:\\ws\\.\\src\\..\\Cargo.toml",
    }) do
      H.ok(P.spell(p) == "c:/ws/Cargo.toml", p .. " -> " .. P.spell(p))
    end
    H.ok(P.spell("C:\\ws\\") == "c:/ws")
    H.ok(P.spell("C:\\") == "c:/")
    H.ok(P.spell("c:\\..\\x") == "c:/x")
  end)

  it("UNC paths: server and share are case-insensitive, the verbatim UNC form is the same share", function()
    for _, p in ipairs({
      "\\\\Server\\Share\\ws\\Cargo.toml",
      "//SERVER/share/ws/Cargo.toml",
      "\\\\?\\UNC\\server\\share\\ws\\Cargo.toml",
      "\\\\server\\share\\ws\\x\\..\\Cargo.toml",
    }) do
      H.ok(P.spell(p) == "//server/share/ws/Cargo.toml", p .. " -> " .. P.spell(p))
    end
    H.ok(P.spell("\\\\server\\share\\..\\..\\x") == "//server/share/x", "nothing above the share")
  end)

  it("the case of file and directory names is never folded without the file system", function()
    H.ok(P.spell("C:\\WS\\Cargo.toml") == "c:/WS/Cargo.toml")
    H.ok(P.spell("c:/ws/cargo.toml") ~= P.spell("c:/ws/Cargo.toml"))
  end)

  it("absolute names and joins: drive, rooted, drive-relative, UNC", function()
    for _, p in ipairs({ "C:\\x", "c:/x", "\\x", "/x", "\\\\s\\h\\x" }) do
      H.ok(P.is_abs(p), p)
    end
    H.not_ok(P.is_abs("x\\y"))
    H.not_ok(P.is_abs("C:x"))
    local d = "c:/ws/app"
    H.eq("d:/dep/Cargo.toml", P.join(d, "D:\\dep\\Cargo.toml"))
    H.eq("c:/dep", P.join(d, "..\\..\\dep"))
    H.eq("c:/dep", P.join(d, "\\dep"))
    H.eq("c:/ws/app/x", P.join(d, "C:x"))
    H.eq("e:/x", P.join(d, "E:x"))
    H.eq("//srv/share/dep", P.join(d, "\\\\SRV\\share\\dep"))
    H.eq("//srv/share/dep", P.join("//srv/share/ws", "\\dep"))
  end)

  it("parents stop at the drive and at the share", function()
    H.eq("c:/ws", P.parent("c:/ws/app"))
    H.eq("c:/", P.parent("c:/ws"))
    H.is_nil(P.parent("c:/"))
    H.eq("//s/h", P.parent("//s/h/ws"))
    H.is_nil(P.parent("//s/h"))
  end)

  it("a name below the root is relative whatever spelling it came in", function()
    for _, p in ipairs({ "c:\\ws\\Cargo.toml", "C:\\ws\\Cargo.toml", "\\\\?\\C:\\ws\\Cargo.toml" }) do
      H.ok(P.name("c:/ws", p) == "Cargo.toml", p .. " -> " .. P.name("c:/ws", p))
    end
    H.ok(P.name("//s/h/ws", "\\\\S\\H\\ws\\a\\build.rs") == "a/build.rs")
    H.ok(P.name("c:/ws", "c:\\wsx\\Cargo.toml") == "c:/wsx/Cargo.toml", "a sibling is not inside")
  end)

  it("stored alias names of older versions collapse to one; disagreeing contents collapse into neither", function()
    local files, changed = P.canon_files("c:/ws", { ["Cargo.toml"] = "aaa", ["c:\\ws\\Cargo.toml"] = "aaa" })
    H.ok(changed)
    H.eq({ ["Cargo.toml"] = "aaa" }, files)
    files = P.canon_files("c:/ws", { ["Cargo.toml"] = "aaa", ["C:\\ws\\Cargo.toml"] = "bbb" })
    H.ok(files["Cargo.toml"] ~= "aaa" and files["Cargo.toml"] ~= "bbb", files["Cargo.toml"])
    local same, c = P.canon_files("c:/ws", { ["Cargo.toml"] = "aaa" })
    H.not_ok(c)
    H.eq({ ["Cargo.toml"] = "aaa" }, same)
  end)

  it("saved files: every spelling of the saved manifest excuses its names, and only its names", function()
    fs({ "c:/ws/Cargo.toml", "c:/ws/build.rs", "c:/dep/Cargo.toml" })
    local changed = { "Cargo.toml", "c:\\ws\\Cargo.toml" }
    for _, saved in ipairs({ "C:\\ws\\Cargo.toml", "c:/WS/CARGO.TOML", "\\\\?\\C:\\ws\\Cargo.toml" }) do
      H.ok(P.only_saved("c:/ws", changed, saved), saved)
    end
    H.not_ok(P.only_saved("c:/ws", { "Cargo.toml", "build.rs" }, "c:/ws/Cargo.toml"))
    H.not_ok(P.only_saved("c:/ws", { "c:/dep/Cargo.toml" }, "c:/ws/Cargo.toml"))
    H.ok(P.only_saved("c:/ws", { "c:/dep/Cargo.toml" }, { "c:/ws/Cargo.toml", "D:/x", "C:\\dep\\cargo.toml" }))
  end)

  it("two files of a case-sensitive directory are two files", function()
    fs({ "c:/ws/cs/Cargo.toml", "c:/ws/cs/cargo.toml" }, { "c:/ws/cs" })
    H.not_ok(P.only_saved("c:/ws", { "cs/Cargo.toml" }, "c:\\ws\\cs\\cargo.toml"))
    H.ok(P.only_saved("c:/ws", { "cs/Cargo.toml" }, "C:\\ws\\cs\\Cargo.toml"))
  end)

  it("a moved link is never excused by a save", function()
    fs({ "c:/ws/Cargo.toml" })
    H.not_ok(P.only_saved("c:/ws", { "Cargo.toml" .. P.LINK }, "c:/ws/Cargo.toml"))
  end)
end)

describe("pathid elsewhere", function()
  before_each(function()
    P.win = false
  end)
  after_each(restore)

  it("leaves names alone: backslash, colon and '$' are characters of a name", function()
    for _, p in ipairs({ "/a/ws\\", "/a/b\\c", "/a/C:/x", "/a/$HOME/x" }) do
      H.ok(P.spell(p) == p, p)
    end
    H.not_ok(P.is_abs("c:/x"))
    H.eq("/a/$HOME/b", P.join("/a/w", "../$HOME/b"))
    H.eq("/a/w/~x", P.join("/a/w", "~x"))
    H.ok(select(2, P.canon_files("/a", { ["/a/x"] = "1", ["x"] = "2" })) == false)
  end)
end)
