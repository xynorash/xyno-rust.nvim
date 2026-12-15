-- The winbar of a run terminal (xyno_rust.run_term): at 93 columns a long command was cut on the LEFT
-- ("<rface eth0"), because `%<` takes the start of what follows. The keys are never cut, the label loses its end.
local H = require("xyno_rust_test.helpers")
local run_term = require("xyno_rust.run_term")

local LABEL = "cargo run --release --bin netwatch-collector -- --interface eth0"

local function shown(bar)
  return vim.api.nvim_eval_statusline(bar, { maxwidth = 400, use_winbar = true })
end

describe("run terminal winbar", function()
  it("fits the window: the keys stay, the command keeps its beginning", function()
    for _, width in ipairs({ 140, 120, 93, 80, 70, 60, 45 }) do
      local r = shown(run_term.bar(LABEL, width))
      H.ok(r.width <= width, ("%d columns: %d wide: %s"):format(width, r.width, r.str))
      for _, key in ipairs({ "rerun", "stop", "hide" }) do
        H.has(r.str, key)
      end
      H.no_match(r.str, "<%S*%s*$") -- the old cut: a "<" in front of the tail of the command
      if width >= 60 then
        H.has(r.str, "cargo run")
      end
    end
  end)

  it("the whole command is shown where it fits, and a % in it is not a field", function()
    local r = shown(run_term.bar("cargo test 50%% -- name", 200))
    H.has(r.str, "cargo test 50%% -- name")
    H.has(shown(run_term.bar(LABEL, 200)).str, LABEL)
  end)

  it("the window's own width decides (the 'winbar' expression)", function()
    vim.cmd("vsplit")
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_width(win, 70)
    vim.b.xyno_run_label = LABEL
    vim.g.statusline_winid = win
    local r = shown(run_term.winbar())
    vim.g.statusline_winid = nil
    vim.cmd("close")
    H.ok(r.width <= 70, r.str)
    H.has(r.str, "cargo run")
  end)
end)
