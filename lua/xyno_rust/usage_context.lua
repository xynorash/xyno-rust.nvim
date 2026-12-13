-- What surrounds a position in a Rust source file: is it part of a `use` declaration, is it test code?
-- Read from the syntax tree, so that `:RustUsages` (rust_nav.lua) groups a reference correctly also when its
-- line says nothing by itself: a name inside a multi-line `use a::{ .. };`, inside an inline
-- `#[cfg(test)] mod tests`, inside a `#[test]` function, or in a whole file declared as `#[cfg(test)] mod x;`.
-- Without the tree-sitter rust parser everything answers false and the caller falls back to the path and line.
local M = {}

-- Attributes that make the item they sit on test code (the last segment of the path: `#[tokio::test]`).
local TEST_ATTRIBUTES = { test = true, bench = true, rstest = true, test_case = true, quickcheck = true }

--- Top-level comma separated parts of a cfg predicate list.
local function split_predicates(s)
  local out, depth, from = {}, 0, 1
  for i = 1, #s do
    local c = s:sub(i, i)
    if c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
    elseif c == "," and depth == 0 then
      out[#out + 1] = s:sub(from, i - 1)
      from = i + 1
    end
  end
  out[#out + 1] = s:sub(from)
  return vim.tbl_filter(function(p)
    return p ~= ""
  end, vim.tbl_map(vim.trim, out))
end

--- Is this cfg predicate only true in a test build? `test`, `all(test, ..)`, and `any(..)` when every branch is.
--- `not(test)` and `any(test, feature = "x")` are compiled without tests too, so they are not test code.
local function cfg_is_test(pred)
  pred = vim.trim(pred)
  if pred == "test" then
    return true
  end
  local op, inner = pred:match("^([%a_]+)%s*%((.*)%)$")
  if op == "all" then
    for _, p in ipairs(split_predicates(inner)) do
      if cfg_is_test(p) then
        return true
      end
    end
  elseif op == "any" then
    local parts = split_predicates(inner)
    for _, p in ipairs(parts) do
      if not cfg_is_test(p) then
        return false
      end
    end
    return #parts > 0
  end
  return false
end

--- `#[..]` / `#![..]` source text: does it mark test code?
function M.is_test_attribute(text)
  local body = text:match("^#!?%s*%[(.*)%]%s*$")
  if not body then
    return false
  end
  local path = body:match("^%s*([%w_:]+)")
  if not path then
    return false
  end
  if path == "cfg" then
    local pred = body:match("^%s*cfg%s*%((.*)%)%s*$")
    return pred ~= nil and cfg_is_test(pred)
  end
  return TEST_ATTRIBUTES[path:match("([%w_]+)$")] == true
end

local COMMENTS = { line_comment = true, block_comment = true }

--- The outer attributes sit before their item, as siblings.
local function item_is_test(node, src)
  local prev = node:prev_named_sibling()
  while prev and (prev:type() == "attribute_item" or COMMENTS[prev:type()]) do
    if prev:type() == "attribute_item" and M.is_test_attribute(vim.treesitter.get_node_text(prev, src)) then
      return true
    end
    prev = prev:prev_named_sibling()
  end
  return false
end

--- `#![cfg(test)]` at the top of a file or a module body.
local function inner_is_test(node, src)
  for child in node:iter_children() do
    if child:type() == "inner_attribute_item" and M.is_test_attribute(vim.treesitter.get_node_text(child, src)) then
      return true
    end
  end
  return false
end

--- Does `node` or anything around it make it test code, or a `use` declaration?
local function walk(node, src)
  local use, test = false, false
  while node do
    local t = node:type()
    if t == "use_declaration" or t == "extern_crate_declaration" then
      use = true
    end
    if t == "source_file" or t == "declaration_list" then
      test = test or inner_is_test(node, src)
    else
      test = test or item_is_test(node, src)
    end
    node = node:parent()
  end
  return use, test
end

local function parse(src)
  local ok, root = pcall(function()
    return vim.treesitter.get_string_parser(src, "rust"):parse()[1]:root()
  end)
  return ok and root or nil
end

--- A lookup for one file: `at(row0, bytecol)` -> { use = boolean, test = boolean }.
---@param lines string[]
function M.of(lines)
  local src = table.concat(lines, "\n")
  local root = parse(src)
  return function(row, col)
    if not root then
      return { use = false, test = false }
    end
    local node = root:named_descendant_for_range(row, col, row, col)
    local use, test = walk(node, src)
    return { use = use, test = test }
  end
end

--- Is the file `path` (absolute) test code as a whole, because the `mod name;` that brings it in is? Follows the
--- declaring files up to the crate root. `read(path)` returns the lines of a file, or nil when there is none.
---@param path string
---@param read fun(path: string): string[]?
---@param cache? table<string, boolean>
---@param depth? integer
function M.test_only_file(path, read, cache, depth)
  cache, depth = cache or {}, depth or 0
  if cache[path] ~= nil then
    return cache[path]
  end
  cache[path] = false -- (also stops a cycle)
  local dir, name = vim.fs.dirname(path), vim.fs.basename(path):match("^(.*)%.rs$")
  if not name or name == "lib" or name == "main" or depth > 16 then
    return false
  end
  if name == "mod" then
    dir, name = vim.fs.dirname(dir), vim.fs.basename(dir)
  end
  for _, parent in ipairs({ dir .. "/mod.rs", dir .. "/lib.rs", dir .. "/main.rs", dir .. ".rs" }) do
    local lines = parent ~= path and read(parent) or nil
    if lines then
      local src = table.concat(lines, "\n")
      local root = parse(src)
      local declaration
      local function find(node)
        for child in node:iter_children() do
          if child:type() == "mod_item" then
            local n = child:field("name")[1]
            if not child:field("body")[1] and n and vim.treesitter.get_node_text(n, src) == name then
              declaration = child
              return
            end
          end
          find(child)
          if declaration then
            return
          end
        end
      end
      if root then
        find(root)
      end
      if declaration then
        local _, test = walk(declaration, src)
        cache[path] = test or M.test_only_file(parent, read, cache, depth + 1)
        return cache[path]
      end
    end
  end
  return false
end

return M
