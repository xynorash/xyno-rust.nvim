-- The URI helpers under the names this Neovim has: 0.13 deprecates vim.uri_* (vim.deprecate warns the
-- user on every first use) for vim.uri.*, which 0.12 does not have.
local u = vim.uri

return {
  to_fname = u and u.to_fname or vim.uri_to_fname,
  from_fname = u and u.from_fname or vim.uri_from_fname,
  from_buf = u and u.from_buf or vim.uri_from_bufnr,
  to_buf = u and u.to_buf or vim.uri_to_bufnr,
}
