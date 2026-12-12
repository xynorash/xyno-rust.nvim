-- Per-line heat of a profile in the source buffers: a coloured bar in the sign column and the share of
-- the samples at the end of the line.
--   self   samples spent in the line itself (inlined library code included)
--   total  samples with the line anywhere on the stack (what it calls included)
local M = {}

M.ns = vim.api.nvim_create_namespace("xyno_profile_heat")
M.HOT, M.WARM = 20, 5 -- percent of all samples

local state = { profile = nil, shown = false }

local function highlights()
  vim.api.nvim_set_hl(0, "XynoHeatHot", { default = true, link = "DiagnosticError" })
  vim.api.nvim_set_hl(0, "XynoHeatWarm", { default = true, link = "DiagnosticWarn" })
  vim.api.nvim_set_hl(0, "XynoHeatCool", { default = true, link = "Comment" })
end

local function group(p)
  return p >= M.HOT and "XynoHeatHot" or p >= M.WARM and "XynoHeatWarm" or "XynoHeatCool"
end

local function decorate(buf)
  if not (state.shown and state.profile and vim.api.nvim_buf_is_loaded(buf)) or vim.bo[buf].buftype ~= "" then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  local name = vim.api.nvim_buf_get_name(buf)
  local real = vim.uv.fs_realpath(name)
  local lines = real and state.profile.lines[vim.fs.normalize(real)]
  if not lines then
    return
  end
  local total = math.max(state.profile.tree.total, 1)
  local st = vim.uv.fs_stat(real)
  local stale = state.profile.mtime and st and st.mtime.sec > state.profile.mtime
  local count = vim.api.nvim_buf_line_count(buf)
  local rows = vim.tbl_keys(lines)
  table.sort(rows)
  for i, row in ipairs(rows) do
    if row <= count then
      local l = lines[row]
      local own, all = 100 * l.self / total, 100 * l.total / total
      local hl = group(math.max(own, all >= M.HOT and own >= M.WARM and M.HOT or 0))
      local text = ("  self %.1f%%  total %.1f%%"):format(own, all)
      if stale and i == 1 then
        text = text .. "  (file changed since the profile)"
      end
      vim.api.nvim_buf_set_extmark(buf, M.ns, row - 1, 0, {
        sign_text = "▍",
        sign_hl_group = hl,
        virt_text = { { text, hl } },
        virt_text_pos = "eol",
        priority = 5, -- below diagnostics and breakpoints
      })
    end
  end
end

--- Show the heat of `profile` (or of the last one) in every source buffer, now and as they open.
function M.show(profile)
  state.profile = profile or state.profile
  if not state.profile or not next(state.profile.lines or {}) then
    return false
  end
  state.shown = true
  highlights()
  local g = vim.api.nvim_create_augroup("xyno_profile_heat", { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter" }, {
    group = g,
    callback = function(ev)
      decorate(ev.buf)
    end,
  })
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    decorate(buf)
  end
  return true
end

function M.clear()
  state.shown = false
  pcall(vim.api.nvim_del_augroup_by_name, "xyno_profile_heat")
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    pcall(vim.api.nvim_buf_clear_namespace, buf, M.ns, 0, -1)
  end
end

function M.shown()
  return state.shown
end

function M.toggle(profile)
  if state.shown and (profile == nil or profile == state.profile) then
    return M.clear()
  end
  if not M.show(profile) then
    vim.notify(
      "xyno-rust: no per-line data: open a profile with source lines (:RustProfile record)",
      vim.log.levels.INFO
    )
  end
end

return M
