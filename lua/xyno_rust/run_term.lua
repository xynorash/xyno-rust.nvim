-- The keys of a run terminal (`:RustTargets`, `:RustRunCurrent`, `:RustRun`): rerun, stop, and the compiler
-- errors / panics of its output in the quickfix list. The window says which keys there are (its winbar).
-- They are normal-mode keys: while the program runs, <Esc><Esc> (or <C-\><C-n>) leaves terminal mode first;
-- when it has finished the terminal is in normal mode already, so that a key does not throw its output away.
local M = {}

--- Terminal rows are cut at the window's width: join a full row with the next one.
local function unwrap(lines, width)
  local out, carry = {}, ""
  for _, l in ipairs(lines) do
    carry = carry .. l
    if not (width and width > 0 and vim.fn.strdisplaywidth(l) >= width) then
      out[#out + 1] = carry
      carry = ""
    end
  end
  if carry ~= "" then
    out[#out + 1] = carry
  end
  return out
end

local function absolute(path, root)
  if path:match("^/") or path:match("^%a:[/\\]") or path:match("^\\\\") then
    return vim.fs.normalize(path)
  end
  return vim.fs.normalize(root .. "/" .. (path:gsub("^%./", "")))
end

--- Quickfix items of cargo / rustc / clippy / test output: each `error` / `warning` with the location rustc
--- prints under it, and each panic with its message. Relative paths are relative to `root` (cargo prints them
--- from the workspace root).
---@param lines string[] terminal rows
---@param root string
---@param width? integer the terminal's width, to join wrapped rows
function M.parse_errors(lines, root, width)
  lines = unwrap(lines, width)
  local items, seen = {}, {}
  local function add(path, lnum, col, kind, text)
    local file = absolute(vim.trim(path), root)
    local key = table.concat({ file, lnum, col, text }, ":")
    if not seen[key] then
      seen[key] = true
      items[#items + 1] = { filename = file, lnum = tonumber(lnum), col = tonumber(col), type = kind, text = text }
    end
  end
  local header
  for i, l in ipairs(lines) do
    local level, rest = l:match("^%s*(%a+)(.*)$")
    local code, msg
    if level == "error" or level == "warning" then
      code, msg = rest:match("^(%[[%w_:]+%]):%s*(.*)$")
      if not code then
        msg = rest:match("^:%s*(.*)$")
      end
    end
    if msg then
      header = { type = level == "error" and "E" or "W", text = (code and code .. " " or "") .. msg }
    end
    local path, lnum, col = l:match("^%s*%-%->%s*(.-):(%d+):(%d+)%s*$")
    if path and header then
      add(path, lnum, col, header.type, header.text)
      header = nil
    end
    -- panics: "panicked at src/x.rs:1:2:" then the message, or (older) "panicked at 'msg', src/x.rs:1:2"
    path, lnum, col = l:match("panicked at ([^'].-):(%d+):(%d+):%s*$")
    if path then
      add(path, lnum, col, "E", "panicked: " .. vim.trim(lines[i + 1] or ""))
    else
      local what
      what, path, lnum, col = l:match("panicked at '(.-)', (.-):(%d+):(%d+)")
      if what then
        add(path, lnum, col, "E", "panicked: " .. what)
      end
    end
  end
  return items
end

local function hint(label)
  local function key(k, what)
    return ("%%#Special#%s%%* %s"):format(k, what)
  end
  return (" %s  %s  %s  %s  (<Esc><Esc> first while it runs)  %%<%s"):format(
    key("r", "rerun"),
    key("s", "stop"),
    key("e", "errors to quickfix"),
    key("q", "hide"),
    (label or ""):gsub("%%", "%%%%")
  )
end

--- Put the run keys on a terminal (a Snacks terminal: `buf`, `win`, `opts`).
---@param term table
---@param spec { cwd: string, label?: string, rerun: fun() }
function M.attach(term, spec)
  local buf = term and term.buf
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local function map(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, desc = desc, nowait = true })
  end
  map("r", function()
    spec.rerun()
  end, "Run: again")
  map("s", function()
    local job = vim.b[buf].terminal_job_id
    if job and vim.fn.jobwait({ job }, 0)[1] == -1 then
      vim.fn.jobstop(job)
    else
      vim.notify("xyno-rust: the program has already finished", vim.log.levels.INFO)
    end
  end, "Run: stop")
  map("e", function()
    local width = term.win and vim.api.nvim_win_is_valid(term.win) and vim.api.nvim_win_get_width(term.win)
    local items = M.parse_errors(vim.api.nvim_buf_get_lines(buf, 0, -1, false), spec.cwd, width or vim.o.columns)
    if #items == 0 then
      return vim.notify("xyno-rust: no errors, warnings or panics with a location in this output", vim.log.levels.INFO)
    end
    vim.fn.setqflist({}, " ", { title = spec.label or "run", items = items })
    vim.cmd("copen")
  end, "Run: errors to quickfix")

  local bar = hint(spec.label)
  if term.opts and term.opts.wo then
    term.opts.wo.winbar = bar -- kept when the window is hidden and shown again
  end
  if term.win and vim.api.nvim_win_is_valid(term.win) then
    vim.api.nvim_set_option_value("winbar", bar, { scope = "local", win = term.win })
  end

  -- a finished terminal in terminal mode closes on the next key: stay in normal mode there
  local finished = false
  local function leave_terminal_mode()
    vim.schedule(function()
      if vim.api.nvim_get_current_buf() == buf and vim.api.nvim_get_mode().mode == "t" then
        vim.cmd("stopinsert")
      end
    end)
  end
  local group = vim.api.nvim_create_augroup("xyno_rust_run_term_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("TermClose", {
    group = group,
    buffer = buf,
    callback = function()
      finished = true
      leave_terminal_mode()
    end,
  })
  vim.api.nvim_create_autocmd({ "BufEnter", "TermEnter" }, {
    group = group,
    buffer = buf,
    callback = function()
      if finished then
        leave_terminal_mode()
      end
    end,
  })
end

return M
