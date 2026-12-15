-- Rust navigation helpers that rust-analyzer has no single request for.
local uri_of = require("xyno_rust.uri")
local M = {}

local function ra_client(buf)
  return vim.lsp.get_clients({ bufnr = buf, name = "rust-analyzer" })[1]
end

--- Go to super method (same idea as Ctrl+U in the JetBrains IDEs): from a method inside
--- `impl Trait for T`, jump to the same method in the trait definition.
function M.goto_super()
  local buf = vim.api.nvim_get_current_buf()
  local client = ra_client(buf)
  local node = vim.treesitter.get_node()
  while node and node:type() ~= "function_item" do
    node = node:parent()
  end
  if not (client and node) then
    return vim.notify("not inside a function", vim.log.levels.WARN)
  end
  local impl = node:parent()
  while impl and impl:type() ~= "impl_item" do
    impl = impl:parent()
  end
  local trait = impl and impl:field("trait")[1]
  if not trait then
    return vim.notify("not a trait impl method", vim.log.levels.WARN)
  end
  -- Land on the trait's own identifier: `fmt::Display`, `From<T>` -> `Display`, `From`.
  while trait:type() ~= "type_identifier" do
    local nxt = trait:field(trait:type() == "generic_type" and "type" or "name")[1]
    if not nxt then
      break
    end
    trait = nxt
  end
  local name = vim.treesitter.get_node_text(node:field("name")[1], buf)
  local row, col = trait:start()
  local params = {
    textDocument = vim.lsp.util.make_text_document_params(buf),
    position = { line = row, character = col },
  }
  client:request("textDocument/definition", params, function(err, res)
    -- a list (first entry) or a single Location; `{}` is "not found" (the
    -- `islist and res[1] or res` form returned the empty list itself)
    local loc = res
    if type(res) == "table" and vim.islist(res) then
      loc = res[1]
    end
    if err or not loc then
      return vim.notify("trait definition not found", vim.log.levels.WARN)
    end
    vim.lsp.util.show_document(loc, client.offset_encoding, { focus = true })
    -- skip doc comments that mention `fn name` (std's Display::fmt has them first)
    local pat = "\\<fn\\s\\+" .. name .. "\\>"
    vim.fn.search(pat, "cw")
    -- (by line text: the freshly shown buffer has no treesitter parser yet, so
    -- get_node() was nil and the first match was always kept)
    for _ = 1, 50 do
      if
        not vim.api.nvim_get_current_line():match("^%s*/[/*]") and not vim.api.nvim_get_current_line():match("^%s*%*")
      then
        break
      end
      if vim.fn.search(pat, "w") == 0 then
        break
      end
    end
    vim.cmd("normal! zz")
  end, buf)
end

--- Reads/writes of the symbol under the cursor in this file, labelled
--- [R]/[W], in the quickfix list (same idea as usage-type grouping in the JetBrains IDEs).
function M.local_usages()
  local buf = vim.api.nvim_get_current_buf()
  local client = ra_client(buf)
  if not client then
    return
  end
  local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
  client:request("textDocument/documentHighlight", params, function(err, res)
    if err or not res or #res == 0 then
      return vim.notify("no usages in this file", vim.log.levels.INFO)
    end
    -- rust-analyzer sends no kind on the declaration (`let x`): that is a write
    local kind = { [1] = "T", [2] = "R", [3] = "W" }
    local items = {}
    for _, h in ipairs(res) do
      local lnum = h.range.start.line + 1
      items[#items + 1] = {
        bufnr = buf,
        lnum = lnum,
        col = h.range.start.character + 1,
        text = ("[%s] %s"):format(
          kind[h.kind or 3],
          vim.trim(vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or "")
        ),
      }
    end
    table.sort(items, function(a, b)
      return a.lnum < b.lnum
    end)
    vim.fn.setqflist({}, " ", { title = "usages (this file)", items = items })
    vim.cmd("copen")
  end, buf)
end

-- ----------------------------------------------------- usages, grouped (project-wide)

M.GROUPS = { "code", "import", "tests", "docs" }
--- The row of the declaration (`all_usages({ declaration = true })`): listed first, not a usage.
M.DECLARATION = "decl"

--- Groups that are counted but not listed (`M.toggle_group`): nothing is left out of the count, and the view
--- says what is hidden. Kept for the session.
---@type table<string, boolean>
M.hidden = {}

--- Hide or show a group; returns whether it is hidden now.
---@param group string one of M.GROUPS
function M.toggle_group(group)
  M.hidden[group] = not M.hidden[group] or nil
  return M.hidden[group] == true
end

--- Which group a usage belongs to (the JetBrains Find window groups by usage type and by file kind):
--- `docs` = a doc comment line, `tests` = test code (a file under tests/, benches/ or examples/, or, from the
--- syntax tree, a `#[cfg(test)]` / `#[test]` item or test-only file), `import` = a `use` declaration, else `code`.
---@param path string
---@param text string the source line
---@param ctx? { use?: boolean, test?: boolean } what the syntax tree says about the position (usage_context.lua)
function M.usage_group(path, text, ctx)
  if text:match("^%s*///") or text:match("^%s*//!") then
    return "docs"
  elseif
    (ctx and ctx.test)
    or path:match("/tests/")
    or path:match("/benches/")
    or path:match("/examples/")
    or path:match("^tests/")
  then
    return "tests"
  elseif (ctx and ctx.use) or text:match("^%s*pub%s*%(?[%w%s]*%)?%s*use%s") or text:match("^%s*use%s") then
    return "import"
  end
  return "code"
end

--- The lines of a file that exists (nil otherwise), without making a buffer for a path that is not there.
local function lines_of_path(lines_of, path)
  if not vim.uv.fs_stat(path) then
    return nil
  end
  return lines_of(uri_of.from_fname(path))
end

--- Reference locations -> items sorted by group, file, line, and the summary line. Every location is counted;
--- those of a hidden group are left out of the items and named in the summary.
---@param locs table[] LSP Locations
---@param lines_of fun(uri: string): string[]  the lines of a file
---@param rel fun(path: string): string
---@param opts? { hide?: table<string, boolean>, encoding?: string, declarations?: table[] }
function M.group_usages(locs, lines_of, rel, opts)
  opts = opts or {}
  local hide = opts.hide or {}
  local context = require("xyno_rust.usage_context")
  local items, counts, files = {}, {}, {}
  local per_file, test_files = {}, {}
  for _, g in ipairs(M.GROUPS) do
    counts[g] = 0
  end
  local function read(path)
    return lines_of_path(lines_of, path)
  end
  for _, l in ipairs(locs) do
    local uri = l.uri or l.targetUri
    local range = l.range or l.targetSelectionRange
    local fname = uri_of.to_fname(uri)
    local path = rel(fname)
    local file = per_file[uri]
    if not file then
      local lines = lines_of(uri)
      file = { lines = lines, at = context.of(lines), test = context.test_only_file(fname, read, test_files) }
      per_file[uri] = file
    end
    local text = file.lines[range.start.line + 1] or ""
    local ok, col = pcall(vim.str_byteindex, text, opts.encoding or "utf-16", range.start.character, false)
    local ctx = file.at(range.start.line, ok and col or range.start.character)
    ctx.test = ctx.test or file.test
    local g = M.usage_group("/" .. path, text, ctx)
    counts[g] = counts[g] + 1
    files[path] = true
    if not hide[g] then
      items[#items + 1] = {
        group = g,
        path = path,
        lnum = range.start.line + 1,
        col = range.start.character,
        text = vim.trim(text),
        uri = uri,
        range = range,
      }
    end
  end
  local order = {}
  for i, g in ipairs(M.GROUPS) do
    order[g] = i
  end
  table.sort(items, function(a, b)
    if a.group ~= b.group then
      return order[a.group] < order[b.group]
    end
    if a.path ~= b.path then
      return a.path < b.path
    end
    return a.lnum < b.lnum
  end)
  for i = #(opts.declarations or {}), 1, -1 do
    local d = opts.declarations[i]
    local uri = d.uri or d.targetUri
    local range = d.targetSelectionRange or d.range
    local listed = vim.iter(items):any(function(it)
      return it.uri == uri and it.range.start.line == range.start.line
    end)
    if not listed then
      table.insert(items, 1, {
        group = M.DECLARATION,
        path = rel(uri_of.to_fname(uri)),
        lnum = range.start.line + 1,
        col = range.start.character,
        text = vim.trim(lines_of(uri)[range.start.line + 1] or ""),
        uri = uri,
        range = range,
      })
    end
  end
  local shown, hidden = {}, {}
  for _, g in ipairs(M.GROUPS) do
    if counts[g] > 0 then
      local list = hide[g] and hidden or shown
      list[#list + 1] = ("%s %d"):format(g, counts[g])
    end
  end
  local summary = ("%d usage(s) in %d file(s): %s"):format(#locs, vim.tbl_count(files), table.concat(shown, ", "))
  if #hidden > 0 then
    summary = summary .. (#shown > 0 and "; " or "") .. "hidden: " .. table.concat(hidden, ", ")
  end
  return items, summary
end

--- Specs replace these two.
function M.request_references(buf, client, cb)
  local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
  params.context = { includeDeclaration = false }
  client:request("textDocument/references", params, function(err, res)
    cb(res, err)
  end, buf)
end

function M.request_declaration(buf, client, cb)
  local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
  client:request("textDocument/definition", params, function(_, res)
    if type(res) == "table" and not vim.islist(res) then
      res = { res }
    end
    cb(res or {})
  end, buf)
end

function M.file_lines(uri)
  local b = uri_of.to_buf(uri)
  if vim.api.nvim_buf_is_loaded(b) then
    return vim.api.nvim_buf_get_lines(b, 0, -1, false)
  end
  local ok, lines = pcall(vim.fn.readfile, uri_of.to_fname(uri))
  return ok and lines or {}
end

--- The picker's title, shortened until it fits a picker on a screen `columns` wide. Snacks centres a title
--- that is too long and cuts it on BOTH sides, so at 93 columns the start ("Usages of x") was gone. The
--- order of giving up: the loading note, the file count, the name of the item, the end of the summary.
---@param word string
---@param summary string
---@param loading boolean
---@param columns? integer
function M.title(word, summary, loading, columns)
  columns = columns or vim.o.columns
  -- snacks' vertical layout (under 120 columns): half the screen, 80 at least; the border, the padding and
  -- the picker's flags ("i a") take about 12 of it
  local width = columns >= 120 and math.floor(columns * 0.8) or math.min(columns, math.max(80, math.floor(columns / 2)))
  local budget = math.max(width - 12, 24)
  local function make(w, sum, note)
    return ("Usages of %s: %s%s"):format(w, sum, note)
  end
  local function fits(t)
    return vim.fn.strdisplaywidth(t) <= budget
  end
  local sum = summary
  local note = loading and " (still loading: may be incomplete)" or ""
  local t = make(word, sum, note)
  if not fits(t) and loading then
    note = " (loading)"
    t = make(word, sum, note)
  end
  if not fits(t) then
    sum = sum:gsub(" in %d+ file%(s%)", "")
    t = make(word, sum, note)
  end
  if not fits(t) and vim.fn.strchars(word) > 14 then
    word = vim.fn.strcharpart(word, 0, 13) .. "\u{2026}"
    t = make(word, sum, note)
  end
  while not fits(t) and vim.fn.strchars(t) > 1 do
    t = vim.fn.strcharpart(t, 0, vim.fn.strchars(t) - 2) .. "\u{2026}"
  end
  return t
end

--- Show the picker for the references `res` of `word`. Called again when a group is hidden or shown from inside
--- the picker, without asking the server again.
local function show(res, declarations, word, encoding, opts)
  local loaded, status = pcall(require, "xyno_rust.lsp_status")
  local loading = loaded and status.ra_loading(0)
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local function rel(p)
    p = vim.fs.normalize(p)
    return p:sub(1, #cwd + 1) == cwd .. "/" and p:sub(#cwd + 2) or p
  end
  local function group(hide)
    return M.group_usages(res, M.file_lines, rel, { hide = hide, encoding = encoding, declarations = declarations })
  end
  local items, summary = group(M.hidden)
  local listed = #items - (items[1] and items[1].group == M.DECLARATION and 1 or 0)
  if listed == 0 then
    -- everything is in hidden groups: list it anyway, never an empty view
    vim.notify("xyno-rust: every usage is in a hidden group, showing all (" .. summary .. ")", vim.log.levels.INFO)
    items, summary = group({})
  end
  if opts.jump_single and #res == 1 then
    local it = items[#items]
    local here = uri_of.to_fname(it.uri) == vim.api.nvim_buf_get_name(0)
      and it.lnum == vim.api.nvim_win_get_cursor(0)[1]
    if not here then
      vim.lsp.util.show_document({ uri = it.uri, range = it.range }, encoding, { focus = true })
      return
    end
  end
  for _, it in ipairs(items) do
    it.file = uri_of.to_fname(it.uri)
    it.pos = { it.lnum, it.col }
    it.line_text = it.text
    it.text = ("%s %s:%d %s"):format(it.group, it.path, it.lnum, it.line_text)
  end
  local function toggle(group)
    return function(picker)
      picker:close()
      M.toggle_group(group)
      vim.schedule(function()
        show(res, declarations, word, encoding, vim.tbl_extend("force", opts, { jump_single = false }))
      end)
    end
  end
  local keys = {
    ["<a-x>"] = { "xyno_toggle_tests", mode = { "n", "i" }, desc = "Hide / show usages in tests" },
    ["<a-o>"] = { "xyno_toggle_imports", mode = { "n", "i" }, desc = "Hide / show imports" },
  }
  local picker_opts = {
    title = M.title(word, summary, loading, vim.o.columns),
    items = items,
    format = function(item)
      return {
        { ("%-6s "):format(item.group), item.group == "code" and "DiagnosticOk" or "Comment" },
        { item.path .. ":" .. item.lnum, "Directory" },
        { "  " .. item.line_text },
      }
    end,
    preview = "file",
    -- side by side only where there is room for it: at 93 columns it cut the paths and the title. Narrower, the
    -- picker's own configuration decides (snacks' default stacks the preview under the list).
    layout = vim.o.columns >= 120 and { preset = "default", preview = true } or nil,
    actions = { xyno_toggle_tests = toggle("tests"), xyno_toggle_imports = toggle("import") },
    win = { input = { keys = keys }, list = { keys = keys } },
  }
  if opts.pick then
    return opts.pick(items, picker_opts, summary)
  end
  local Snacks = require("xyno_rust.deps").snacks()
  if Snacks then
    Snacks.picker(picker_opts)
  end
end

--- :RustUsages - every usage in the workspace, grouped (code / imports / tests / docs), a picker with the
--- summary in its title; <a-x> / <a-o> in it hide or show tests / imports (counted either way).
--- opts.jump_single: a single usage elsewhere is jumped to; opts.declaration: the declaration is listed too (not
--- counted); opts.pick (specs): function(items, picker_opts, summary).
function M.all_usages(opts)
  opts = opts or {}
  local buf = vim.api.nvim_get_current_buf()
  local client = ra_client(buf)
  if not client then
    return vim.notify("xyno-rust: rust-analyzer is not attached to this buffer", vim.log.levels.WARN)
  end
  local word = vim.fn.expand("<cword>")
  M.request_references(buf, client, function(res, err)
    vim.schedule(function()
      if err or not res or #res == 0 then
        return vim.notify(
          "xyno-rust: no usages found" .. (err and (": " .. tostring(err.message or err)) or ""),
          vim.log.levels.INFO
        )
      end
      if not opts.declaration then
        return show(res, nil, word, client.offset_encoding, opts)
      end
      M.request_declaration(buf, client, function(declarations)
        vim.schedule(function()
          show(res, declarations, word, client.offset_encoding, opts)
        end)
      end)
    end)
  end)
end

return M
