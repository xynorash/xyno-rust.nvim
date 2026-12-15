# xyno-rust.nvim

Rust project plumbing for Neovim: a per-project Cargo context, a targets picker, an HTTP route picker, navigation helpers, language-server restart handling and a readiness indicator for the statusline.

I use this in my own Rust setup, [xynovim](https://github.com/xynorash/xynovim), and pulled it out as a standalone plugin. It is also the shared base of my other `xyno-*` Rust plugins, which require its modules (`xyno_rust.rust_context`, `xyno_rust.crate_meta`, `xyno_rust.code_actions`, ...).

The Cargo context and the tools picker are inspired by the Cargo tool window of the JetBrains IDEs. I still use JetBrains tools; this plugin is my own independent project and is not affiliated with JetBrains.

## Why

rust-analyzer and bacon-ls (clippy) are two servers that each run cargo. If they disagree on features or target, mutually exclusive features give bogus errors from one of them. This keeps one choice per workspace and applies it to both. The rest is the small glue I kept rewriting around it: run a target, find the route handlers of a web service, restart a server that died, see in the statusline whether the servers are ready.

## Requirements

- Neovim 0.12+
- `cargo` in `$PATH`
- rust-analyzer started through `vim.lsp` (I use [rustaceanvim](https://github.com/mrcjkb/rustaceanvim)) for the navigation helpers, code actions and the live part of the context
- the tree-sitter `rust` parser for `:RustRoutes` and the navigation helpers, the `yaml` parser for `:ActJob`
- [snacks.nvim](https://github.com/folke/snacks.nvim) (picker and terminal) for `:RustContext`, `:RustTargets`, `:RustTools` and `:RustRoutes`. It is not required to load the plugin: without it those commands print one error line and nothing else happens.
- optional tools, only for the entries that call them: `rustup`, `samply`, `cargo-flamegraph`, `cargo-bloat`, `cargo-machete`, `cargo-deny`, `cargo-audit`, `cargo-llvm-cov`, `act`, `curl`, bacon-ls

No other plugin is required. The profile entries of `:RustTargets` and the profiler setting of a run configuration build with `--profile profiling`, which is defined on the command line (`--config profile.profiling.inherits="release"` and `--config profile.profiling.debug=true`): no `[profile.profiling]` is needed in your `Cargo.toml` or `~/.cargo/config.toml`. If `samply` or `cargo-flamegraph` is missing, the entry says so (with the install command) instead of opening a terminal that fails.

## Install (lazy.nvim)

```lua
{
  "xynorash/xyno-rust.nvim",
  dependencies = { "folke/snacks.nvim" }, -- pickers and terminals
  ft = "rust",
  cmd = { "RustContext", "RustTargets", "RustRunCurrent", "RustRun", "RustRunLast", "RustRename", "RustUsages", "RustProfile", "TokioConsole", "RustTools", "RustRoutes", "RustNew", "RustRestart", "RustTrust", "ActJob" },
  opts = {},
  keys = {
    { "<leader>rF", "<cmd>RustContext<cr>", ft = "rust", desc = "Cargo features / target" },
    { "<leader>rX", "<cmd>RustTargets<cr>", ft = "rust", desc = "Cargo targets: run / test / bench" },
    { "<leader>rZ", "<cmd>RustTools<cr>", ft = "rust", desc = "Cargo tools" },
    { "<leader>rN", "<cmd>RustRoutes<cr>", ft = "rust", desc = "HTTP routes" },
    { "<leader>ru", function() require("xyno_rust.rust_nav").goto_super() end, ft = "rust", desc = "Go to super method" },
    { "<leader>rl", function() require("xyno_rust.rust_nav").local_usages() end, ft = "rust", desc = "Usages in file (R/W)" },
    { "<leader>tD", function() require("xyno_rust.rust_tasks").doctests() end, ft = "rust", desc = "Doctests" },
  },
}
```

Load it when you open Rust (`ft`) or run one of its commands (`cmd`): the server-restart handling and the statusline component start with `setup()`. If you want a crashed server restarted in every session, load it with `event = "VeryLazy"` instead.

## Options

`require("xyno_rust").setup(opts)`; the defaults:

```lua
{
  commands = true, -- :RustContext :RustTargets :RustTools :ActJob :RustNew :RustRoutes :RustRestart :RustTrust
  keymaps = false, -- false | true | { context = lhs, targets = lhs, ... }
  modules = {
    context = true, -- xyno_rust.rust_context
    tasks = true,   -- xyno_rust.rust_tasks
    routes = true,  -- xyno_rust.rust_routes
    status = true,  -- xyno_rust.lsp_status (autocommands)
    restart = true, -- xyno_rust.rust_restart (autocommands)
    trust = true,   -- xyno_rust.trust (only defines :RustTrust; the trust API works without it)
  },
  tools = {},    -- :RustTools list, see below
}
```

Options are validated: a wrong type, an unknown module or an invalid tool gives one warning listing every problem, the valid parts apply and the rest keeps its default.

| option | default | meaning |
| --- | --- | --- |
| `commands` | `true` | define the user commands |
| `keymaps` | `false` | `true` or a table (below) |
| `modules.<name>` | all `true` | `context`, `tasks`, `routes`, `status`, `restart`, `trust` |
| `tools.hide` | `{}` | ids to drop from `:RustTools`: `timings`, `bloat_crates`, `bloat_functions`, `machete`, `deny_fetch`, `deny_check`, `audit`, `tree_dups`, `llvm_cov` |
| `tools.extra` | `{}` | entries appended to `:RustTools`: `{ text = "typos", cmd = { "typos" }, flags = false }`. `cmd` is an argv list (never a shell string); `flags = true` appends the stored features / target of the workspace |

The built-in list is `require("xyno_rust.rust_tasks").default_tools`. A second `setup()` replaces the tool options of the first.

### Highlight groups

The pickers are snacks.nvim's. The route picker's columns have their own groups, linked to theme groups with `default = true` (your colorscheme or config wins; the links come back after `:colorscheme`): `XynoRustRouteKind` (`Keyword`), `XynoRustRoutePath` (`String`), `XynoRustRouteDetail` (`Function`), `XynoRustRouteFile` (`Comment`).

No global keymap is set by default. `keymaps = true` maps these, buffer-local in Rust files: `<leader>rF` context, `rX` targets, `rZ` tools, `rN` routes, `ru` go to super method, `rl` usages in file, `<leader>tD` doctests. A table maps only the actions you list, to the keys you choose (`false` skips one).

## Commands

| Command | What it does |
| --- | --- |
| `:RustContext` | Pick Cargo features (multi-select with `<Tab>`), then a target; applies it to the running rust-analyzer and bacon-ls and stores it for the workspace. |
| `:RustContext show` / `reset` | Print the context of this workspace / forget the stored choice. |
| `:RustTargets` | Pick a target of the workspace (bin, example, test, bench, lib) and run, test, build, bench or profile it in a bottom terminal. The target of the current file comes first (so it is preselected), run before test before build; profilers last. |
| `:RustRunCurrent` | Run the current file's target without a picker: a binary or example runs, a test or bench target is tested, a library's tests run. In a buffer that belongs to no target (the run terminal, `Cargo.toml`) the last run is repeated. `<leader>r.` with `keymaps = true`. |
| run terminal keys | In the terminal of `:RustTargets`, `:RustRunCurrent` and `:RustRun`: `r` run again, `s` stop, `e` compiler errors, warnings and panics to the quickfix list, `q` hide. The window bar shows them. While the program runs press `<Esc><Esc>` first; a finished terminal is in normal mode already. |
| `:RustRun [name]` | Run configurations, saved per project (name, cargo command, target, program arguments, cargo arguments, environment variables, optional profiler). No name: a picker (`<CR>` runs, `<C-e>` edits, `<C-x>` deletes, "+ new configuration..." makes one with a few prompts); the first time it offers one run configuration per binary / example and "test all". See "Run configurations". |
| `:RustActions` / `:RustRefactor` | Code actions at the cursor or selection in a picker, each with the diff it would make as a preview (computed from the action's own edit, after `codeAction/resolve`); `:RustRefactor` lists only `refactor.*` (extract, inline, rewrite). The chosen action's edit is applied as plain text (snippet tab stops are dropped, their default text stays), then its command. |
| `:RustFixAll` | Apply rust-analyzer's *preferred* quick fixes for the diagnostics of the buffer as one text edit (one undo step): rust-analyzer has no `source.fixAll`. Details below. |
| `:RustRunLast` / `:RustRunEdit [name]` / `:RustRunDelete name` | Run the previous configuration again / edit or create one / delete one. |
| `:RustRunShare name` | Copy a personal run configuration into `.xynovim/run.toml` (to commit it). See "Shared run configurations". |
| `:RustRename [name]` | Rename with a preview: every file, every single edit and every file move with its own tick box, the current and the resulting file side by side; applying is one undo step across all files. See "Rename preview". |
| `:RustRenameUndo` / `:RustRenameRedo` | Take the last previewed rename back / again from anywhere (`u` / `<C-r>` do it in the files it touched). |
| `:RustUsages` | Usages of the symbol under the cursor in the whole workspace, grouped code / imports / tests / docs, with a summary in the title. Test code is recognised from the syntax tree (`#[cfg(test)]`, `#[test]`, test-only files, not only `tests/`). `<a-x>` hides or shows usages in tests, `<a-o>` imports: hidden ones stay in the count and the title says so. The count is only complete when rust-analyzer's `references.excludeImports` / `excludeTests` are off (their default). |
| `:RustProfile [file]` / `record [target] [-- args]` / `test` / `heat` / `clear` / `stop` | Record a target under Linux `perf` and browse it without leaving the editor. See "Profiling". |
| `:TokioConsole [check \| address]` | Checks tokio / console-subscriber / `--cfg tokio_unstable` / the init call / the `tokio-console` binary, prints what is missing with the line to add, and launches `tokio-console` when all is there. A debug session in a `#[tokio::main]` file gets a one-time hint. A debugger shows threads, not tokio tasks. |
| mouse click on a lens | Clicking rust-analyzer's "Run" / "Debug" lens line (virtual line above a function) runs that lens; other clicks are normal. Module `lens`. |
| `:RustTools` | Pick a workspace tool: timings, bloat, machete, deny, audit, duplicate versions, coverage summary. |
| `:RustRoutes` | Pick an axum / actix / rocket route and jump to it. |
| `:RustNew [name]` | `cargo new` (bin or lib) in the current directory and open it. |
| `:ActJob` | Run the GitHub Actions job under the cursor with `act`. |
| `:RustRestart` | Restart rust-analyzer and bacon-ls, also when one has died. |
| `:RustTrust [list \| add [dir] \| revoke [dir] \| revoke-all \| status [dir]]` | Workspaces you allowed to run code (see Workspace trust). The bare command lists them and revokes the one you pick. |
| `:checkhealth xyno-rust` | Versions, tools, the state files (invalid stored values are flagged), trust of the current workspace, how long `cargo metadata` takes there. |

## Lua API

Every module can be required on its own. `:help xyno-rust-api` has the signatures.

| Module | Public functions |
| --- | --- |
| `xyno_rust` | `setup(opts)`, `defaults`, `default_keymaps`, `api_version`, `version`, `compatible(want)` |
| `xyno_rust.cargo` | `metadata_async(root, cb, opts?)`, `metadata(root, opts?)`, `locate_async`, `locate`, `installed_targets_async(cb)`, `exec(argv, opts, cb)`, `invalidate(root?)`, `reset_caches()`, `pending()`, `config` |
| `xyno_rust.trust` | `is_trusted(root)`, `require(root, what, cb)`, `ask`, `trust(root, opts?)`, `revoke(root)`, `revoke_all()`, `list()`, `drift(root)`, `rehash(root, saved?)`, `fingerprint(root)`, `prime(root, cb?)`, `primed(root)`, `ra_overrides(root)`, `normalize(path)`, `file()` |
| `xyno_rust.fsutil` | `rename(tmp, dest)`, `slash(path)` |
| `xyno_rust.rust_context` | `root(path?, opts?)`, `root_async(path, cb)`, `warm()`, `get(root)`, `apply(root, ctx?)`, `pick()`, `reset()`, `describe(ctx?)`, `ra_cargo(ctx?)`, `cargo_flags(ctx?)`, `bacon_args(ctx?)`, `canon(path)`, `valid_feature(name)`, `valid_target(triple)`, `sanitize(ctx)` |
| `xyno_rust.rust_tasks` | `targets()`, `tools()`, `new(name?)`, `act_job()`, `doctests()`, `samply_cmd(build, bin)`, `target_items(root, meta)` |
| `xyno_rust.rename_preview` | `rename(name?, opts?)`, `preview(edit, enc, name, opts?)`, `items(edit, enc)`, `combine(items)`, `split(edit)`, `apply(edit, enc)` |
| `xyno_rust.rename_txn` | `apply(edit, enc?, opts?)`, `undo(txn?)`, `redo(txn?)`, `changes(edit)` |
| `xyno_rust.profiler` | `command(args)`, `open_file(path, cb?, opts?)`, `parse(text, kind?, opts?)`, `show(profile, title?)`, `hot`, `hot_lines`, `callers`, `jump` |
| `xyno_rust.profile_record` | `command(args)`, `test()`, `stop()`, `again()`, `targets(meta)`, `check()` |
| `xyno_rust.action_menu` | `open(opts)`, `actions()`, `refactor()`, `fix_all(buf, opts, cb)`, `fix_all_cmd()`, `edit_diff(edit, enc?)`, `plain_edit(edit)`, `strip_snippet(s)`, `sort(list)`, `items(list)`, `apply(action, cb)`, `wait_idle(buf, ms, cb)` |
| `xyno_rust.run_configs` | `split_args(s)`, `join_args(words)`, `parse_env(s)`, `format_env(env)`, `sanitize(cfg)`, `load(root)`, `save(root, cfg, replace?)`, `delete(root, name)`, `set_last(root, name)`, `build(cfg, ctx_flags, meta?)`, `defaults(meta)`, `run(root, cfg, meta)`, `pick()`, `run_named(name?)`, `edit(root, meta, cfg?)`, `prompt(...)`, `PROFILING_FLAGS`, `file()` |
| `xyno_rust.rust_routes` | `scan_source(src)`, `collect(root)`, `collect_async(root, cb)`, `clear_cache(root?)`, `pending()`, `pick()`, `config` |
| `xyno_rust.rust_nav` | `goto_super()`, `local_usages()` |
| `xyno_rust.lsp_status` | `component()`, `rust_analyzer(buf?)`, `bacon(buf?)`, `deps(buf?)`, `bacon_failed(id)`, `deps_begin(root, buf?)`, `deps_clear(root?)` |
| `xyno_rust.rust_restart` | `on_exit(name)`, `restart()`, `sweep()`, `check_shadow()`, `manifest_saved(file, buf?)`, `server_pids()`, `kill_survivors(pids, ms?)`, `kill_uninitialised()`, `resume_servers()` |
| `xyno_rust.code_actions` | `request`, `request_wait`, `wait_for`, `filter`, `apply`, `apply_async`, `apply_all`, `resolve_async`, `clients`, `client_name` |
| `xyno_rust.crate_meta` | `metadata`, `metadata_async`, `invalidate`, `normalize`, `dependencies`, `member_of`, `root`, `registry_dir`, `source_dir`, `read_manifest`, `read_lib`, `parse_features`, `info`, `info_async`, `search`, `search_async`, `index_path`, `parse_index`, `valid_name`, `valid_version`, `compare_versions`, `is_known_path_head`, `exec`, `config`, `std_crates` |
| `xyno_rust.deps` | `snacks()` |

A context is `{ all = boolean, no_default = boolean, features = string[], target = string? }`; nothing stored means all features and the host target. It lives in `stdpath("state")/rust-context.json`, keyed by workspace root. The buffer variable `vim.b.xyno_rust_stopped` (`{ [server] = true }`) marks the buffers of a server that exited.

## Fix all, and why it is careful

`:RustFixAll` applies only quick fixes rust-analyzer marks as preferred (remove an unused import, prefix an unused variable, remove a needless `mut`), never "ignore" or "allow" fixes, and only when the whole edit stays inside the buffer (no command, no file operation). Identical fixes are applied once; overlapping ones wait for the next run. It is one round: after the edit the diagnostics are stale until the next publish, so chaining is running it again.

With bacon-ls attached, clippy's machine-applicable fixes are applied in the same undo step, saved or not: the command first waits until a clippy run has read the very text that is in the buffer (a held change is sent at once), and when that does not happen within 60 s it applies rust-analyzer's fixes and says why clippy's were left out. When fixes of the two servers touch, one is applied and the other waits for the next run. bacon-ls only carries those fixes when it sends a lint's help as its own diagnostic (`cargo.separateChildDiagnostics = true`; with `relatedInformation` it sends none), so the configuration has to set that. It also reports rustc's character columns as protocol positions: the edit guard converts them, or a fix on a line with an emoji would cut into the neighbouring characters.

## Clippy as you type, and at once on save

bacon-ls has one debounce for every change and a save does not end it. `require("xyno_rust.live_check").protect(client, ms)` (a bacon-ls client configured with `updateOnInsertDebounceMillis = 0`; call it from `on_init`) keeps the quiet period on the editor's side: the newest text of each file is sent after `ms` without a change, or immediately on save. Cargo runs as often as before.

The reason for the care was measured: a quick-fix request for a stale diagnostic comes back as an edit for the *old* positions (three lines inserted above the code, and the fix deleted two of them). Diagnostics from `cargo check` (`rustc`, `clippy`, bacon-ls) describe the last saved text and do not move while you type, so with unsaved changes only rust-analyzer's own diagnostics are used and the others are reported as skipped ("save and run again"). The command also waits (up to 8 s) for rust-analyzer to be idle, as the statusline component sees it, and right after `:w` for the check that reads the saved text (it asks for one itself when the save starts none).

## No edit for a text it was not computed for

A save is not enough: for a moment after `:w` rust-analyzer still serves the fix of the previous check, with no document version. `xyno_rust.edit_guard` (always on after `setup()`) covers every consumer, Neovim's own `vim.lsp.buf.code_action` and `rename` and rustaceanvim included:

- requests to rust-analyzer and bacon-ls that answer with edits are stamped with the state of the buffers when they were sent;
- compiler quick fixes are handed out only when the check provably read the current text (the file equals the buffer, no check is running, the newest finished check started after the file last changed, and the quoted source lines match; for bacon-ls: nothing typed since it reported and no change still held back);
- `apply_workspace_edit` refuses, as a whole, an edit one of whose files changed since it was asked for or is older than the version the server named (Neovim itself checks only the first file).

## Rename preview

`:RustRename` asks the server for the rename but does not apply it. A tab opens with a tree at the bottom (files, each edit with its line and column, file moves such as a module rename) and above it the file under the cursor now and as it would be, in diff mode (one unified diff below 100 columns). `<Space>` / `<Tab>` / `x` or a click ticks the edit, file or move under the cursor; `a` all or none; `h` `l` `za` fold; `]f` `[f` next / previous file; `<CR>` applies what is ticked; `q` discards. If a file changes between the preview and `<CR>`, nothing is applied.

Applying is one undo step: `u` in any touched (or moved) file takes back every edit and every file move, `<C-r>` does it again. A file you have edited since keeps your edit; only the places the rename changed are put back. Files that had no unsaved changes are written, so disk, moved files and the editor agree (`require("xyno_rust.rename_preview").save = false` leaves them unwritten). The undo step lives in the running session.

## Profiling

`:RustProfile record` builds a binary, example, test target, bench or lib tests with release optimisation, debug info and frame pointers (profile `xyno-profiling`, your own rustflags are kept), runs it under `perf record` in a terminal at the bottom, and opens the result: hot functions and hot source lines (self and total, with CPU time), the call tree, `i` callers of a function, `f` a zoomable flame view, `H` per-line heat in the source buffers, `o` jump to the line. `:RustProfile test` records the `#[test]` under the cursor; `:RustProfile stop` (or `Ctrl-C` in the terminal) ends a long-running program and opens what was recorded. Inlined standard-library and dependency frames count as the line that calls them (`I` shows them). Recordings are kept in `target/xyno-profile/`; `:RustProfile` without argument lists them.

It works with the kernel default `kernel.perf_event_paranoid = 2` (only user space is sampled). Some distributions ship 3 or 4, which forbids `perf` for ordinary users: then the command says to run `sudo sysctl kernel.perf_event_paranoid=2`. Call chains use frame pointers, not DWARF: perf's DWARF unwinder lost the callers in binaries linked by rust-lld (seen with perf 7.3). Recording is Linux only; on other systems `:RustProfile <file>` still opens `perf script` output and collapsed stacks. Heap, off-CPU and kernel profiles are not recorded.

## Run configurations

A run configuration is a named, saved `cargo run --bin x -- args` with environment variables, the JetBrains idea without the dialog. It is data, not a shell line: `cargo_args` and `args` are split into words (quotes group, a backslash escapes; nothing is expanded, so `$HOME`, backticks and `;` stay literal arguments), the words become one argv list for the terminal, and the program's arguments follow `--`. A configuration can therefore run nothing but `cargo` (or `samply` / `cargo flamegraph` when a profiler is set) with what you typed. The `:RustContext` features are added unless the cargo arguments name `--features`, `-F`, `--all-features` or `--no-default-features` themselves.

Personal ones are stored in `stdpath("state")/xyno-rust-run-configs.json`, keyed by workspace root. Running one asks for workspace trust once, like `:RustTargets`. Profilers (`samply`, `cargo flamegraph`) need a binary run; `samply` builds the `profiling` profile and records `target/profiling/<bin>`, with the program's arguments passed as separate arguments to `samply record`. On Windows, where there is no POSIX shell, the build and the recording are run by a small Lua runner of this same Neovim (`lua/xyno_rust/build_then.lua`), so no argument is ever read by `cmd.exe`; `perf` exists only on Linux, and a `perf` configuration says so there.

## Shared run configurations

Opt-in, twice: `<root>/.xynovim/run.toml` must exist, and the workspace must be trusted (`:RustTrust`) before one of its entries is even listed (an untrusted workspace gets one line saying how many there are). The file holds `[[run]]` tables with the same fields (`name`, `cmd`, `package`, `bin` / `example` / `test` / `bench` / `lib`, `cargo_args`, `args`, `profiler`, `env = { K = "v" }`). They are merged with the personal ones (a personal one with the same name wins), are read-only in the picker, and go through the same sanitizing and argv splitting, so the file can run nothing but cargo (or the profilers). The workspace fingerprint of the trust store includes the file: a `git pull` that changes it asks again. The reader understands a small TOML subset and rejects the rest with a line number. `:RustRunShare name` writes a personal configuration into the file.

## Nothing waits on a process

`cargo metadata` (up to 30 s), `cargo locate-project` (up to 5 s), `rustup target list` (up to 10 s) and the scan of every `.rs` file for routes used to run on the main thread. They no longer do (`xyno_rust.cargo`, `xyno_rust.rust_routes`):

- each query is a `vim.system` call with a callback and a timeout; the process is killed when the timeout passes, even if a wrapper such as the rustup proxy left the real cargo holding the pipes
- answers are cached: metadata until a `Cargo.toml` of the workspace or `Cargo.lock` changes, the workspace root per directory and manifest mtimes, installed targets for 60 s
- a request for something already being asked joins the running request (ten pickers, one `cargo` process)
- the route scan walks and parses in slices of at most `rust_routes.config.slice_ms` (8 ms) and gives the event loop back in between; the treesitter query is compiled once, and a rescan parses only the files whose size or mtime changed. Sources over `max_file_bytes` (1 MiB) are skipped.
- `:RustContext`, `:RustTargets`, `:RustTools`, `:RustRoutes`, `:RustNew` and the doctests mapping return at once and open their picker when the answer is there. `:RustRoutes` says "scanning routes ..." only when a scan takes more than 0.4 s.

`locate` keeps only a definitive answer: a root, or cargo's "could not find `Cargo.toml`" (for 30 s, `cargo.config.locate_negative_ttl_ms`). A timeout, a spawn failure or any other cargo error is not cached, so the next ask retries (the blocking `locate()` does not wait again for `locate_retry_ms`, 3 s, after such a failure). A trust prompt (`trust.ask`) whose `vim.ui.select` raises is answered "no" at once, one that never answers is dropped after `trust.ask_timeout_ms` (5 min), and the state-file lock records its owner and is only removed by it.

The synchronous forms that stay exist because other plugins call them and cannot take a callback: `rust_context.root(path)` (used by xyno-new, xyno-crates, xyno-macros and `crate_meta`), `cargo.metadata()`, `cargo.locate()` and `rust_routes.collect()`. `root()` answers from the cache; only the first call for a directory waits for cargo, for at most `cargo.config.wait_ms` (2 s), and then returns the answer of the file-system walk (the late cargo answer still fills the cache). `root(path, { nowait = true })` never waits. The plugin asks cargo about every Rust buffer you enter (`rust_context.warm()`), so that first call is normally already answered. Calling `root()` for a directory cargo has never been asked about, on a slow cargo, is still a wait of up to 2 s; use `root_async` if you can.

`crate_meta` (the crates.io and `cargo metadata` client used by xyno-imports, xyno-crates and xyno-macros) already had asynchronous variants and is unchanged except for the trust handling below.

## Workspace trust

Running a target, a test, a bench, a doctest, `samply`, `cargo flamegraph`, any `:RustTools` entry or `:ActJob` executes code that comes with the project (build.rs, proc macros, tests, workflow steps). In a workspace you did not trust, the plugin asks first, once per workspace root:

- Trust this workspace / Trust everything under `<parent>` / Run this once / Do not run
- "Trust" is remembered in `stdpath("state")/xyno-rust-trust.json` (shared by all Neovim instances, written under a lock); "run once" and "do not run" remember nothing
- `:RustTrust` lists, adds and revokes entries; `:checkhealth xyno-rust` shows them and whether the current workspace is trusted
- the entry is the workspace root as reported by cargo, with symlinks resolved; a sibling directory with the same prefix is not covered, and a path *below* a trusted root is not either (only an "everything under" entry covers what is below it)
- one file has one name in the fingerprint however it is spelled: on Windows `\` or `/`, either case of the drive letter, `\\?\`, 8.3 names and the case of a case-insensitive directory all mean the same file, as the file system says; two files of a case-sensitive directory stay two. Where a watched file is a link, what it points at is watched too

- **Trust follows the content.** An entry of its own stores a fingerprint of every `Cargo.toml` and `build.rs` below the root (target/, .git/, node_modules skipped; at most 400 files, 6 levels), a build script at a custom path (`package.build = "x/gen.rs"`) and the modules it declares, path dependencies and workspace members outside the root (manifest and build script; at most 64 manifests are followed), every source file of a proc-macro crate (at most 200), and the `.cargo/config(.toml)` and `rust-toolchain(.toml)` files of the tree and of its parent directories. The list comes from `cargo metadata --no-deps --offline`, read in the background after `trust(root)` (`trust.prime(root, cb)`), plus a bounded scan of the manifests that needs no cargo and serves the synchronous calls until the metadata is there. Files are hashed whole up to 32 MiB; beyond that the first 32 MiB, the last MiB and the size. Entries recorded by an earlier version ask once more for a workspace that has such files. If any differs later (a `git pull`, another branch, a tool that edited them), the workspace is untrusted again and the next action asks once more, naming the changed files. `.rs` sources and `Cargo.lock` are not part of it, so ordinary work never asks; a config can call `trust.rehash(root, saved_file)` for a file saved in the editor (it records only if that file is the only difference). This is direnv's model (it re-asks after `.envrc` changes); VS Code asks once per folder and never again. "Trust everything under <parent>" is one explicit decision about a tree and keeps no fingerprint. Entries stored before this existed take the current content the first time they are looked at.

What does not need trust: reading `cargo metadata --no-deps` and `cargo locate-project` (what the pickers and the root lookup use). Checked with a workspace that has a `build.rs` and a `.cargo/config.toml` setting `rustc`, `rustc-wrapper` and `rustc-workspace-wrapper` to a logging script: neither command ran any of them, while `cargo check` on the same workspace did (the control in `tests/trust_spec.lua`).

A resolving `cargo metadata` (without `--no-deps`, which `xyno_rust.crate_meta` needs for the dependency graph) does run the configured rustc wrapper; the same check showed it. So in a workspace that is not trusted `crate_meta` overrides those settings through the environment (`RUSTC`, `RUSTC_WRAPPER`, `RUSTC_WORKSPACE_WRAPPER`) and does not retry online after the offline run failed (the error says `:RustTrust add`). If you rely on xyno-crates / xyno-imports / xyno-macros needing the network in a project, trust it once.

Other plugins use the same store:

```lua
local trust = require("xyno_rust.trust")
trust.is_trusted(root)                       -- boolean
trust.require(root, "cargo run", function(ok) -- asks once if needed; may call back before it returns
  if ok then ... end
end)
trust.ra_overrides(root)                     -- rust-analyzer settings without build scripts / proc macros ({} if trusted)
```

Limits: the plugin does not start rust-analyzer or bacon-ls, so it cannot stop them from running build scripts and proc macros in an untrusted workspace; `ra_overrides(root)` gives the settings to merge into your server config, and nothing applies it for you (xynovim's `lua/config/workspace_trust.lua` is one such config: it merges them, adds `checkOnSave = false`, does not start clippy, restarts the servers when `trust.trust` / `trust.revoke` run, and shows `RESTRICTED` through `lsp_status.add_part(fn)`, where `fn(bufnr)` returns a string added in front of the server states). There is no enterprise-style policy, no per-action allow list and no restricted-mode UI. When Neovim has no UI to ask (headless), the answer is "do not run".

## Compatibility contract

`require("xyno_rust").api_version` is `"major.minor"` (now `"1.3"`; `version` is the plugin release). The major number changes when a function the other xyno plugins call is removed or changes meaning, the minor number when functions are added. A dependent checks it once:

```lua
local ok, why = require("xyno_rust").compatible("1.1")
if not ok then vim.notify(why, vim.log.levels.ERROR) end
```

`tests/api_spec.lua` keeps a list of the functions xyno-new, xyno-imports, xyno-crates and xyno-macros call. The specs of those four plugins pass against this version (see Tests).

## Hardening

- The stored context is checked where it is read, and again when a flag list is built. A feature name must look like a cargo feature (`name`, `dep:name`, `pkg/feat`, `pkg?/feat`, no comma, no space, not starting with `-`); a target must look like a triple. Anything else is dropped (one warning per workspace and session; `:checkhealth` lists it). Before, `{"features": ["--config=build.rustc-wrapper=..."]}` in the state file went into cargo's argument list.
- Servers that did not initialise are SIGKILLed at exit only if they are direct children of this Neovim with the server's executable name; the pid is checked again when the signal is sent (parent, name, and the process start time from `/proc` on Linux), so a recycled pid is not signalled. When an initialised server of the same name runs too, only the newest children are killed (the ones that have not initialised yet); without `/proc` nothing is killed in that case. Neovim does not expose a server's pid, so this is as exact as it gets without it.
- The samply item builds into `target/<triple>/profiling/` when a target is stored, and records that binary (before, it looked in `target/profiling/` and failed). There is no samply item for a `wasm` target.
- Debounce timers are closed on a second `setup()` and at exit; "deps resolving" no longer leaves two timers per saved manifest registered for two minutes; the statusline state of dead clients is dropped; a burst of progress events costs one redraw per loop turn.

### Statusline component review (`xyno_rust.lsp_status`)

Read through for leaks and per-redraw cost. Found and fixed: the per-client state table was never pruned (one entry per server restart for the life of the session); every progress event scheduled its own `redrawstatus` (200 events in one tick meant 200 redraw calls, now one); `deps_begin` left two timers per saved manifest registered for 6 s and 120 s (now replaced per workspace and closed by `deps_clear`); the edit counter of a wiped buffer stayed. The specs for each are in `tests/server-supervision-statusline_spec.lua`. Kept as it was: the component is event driven and starts no timer while idle (the spec that asserts this still passes), it returns `""` outside Rust buffers, and it depends on `client.handlers` being replaceable after attach (rustaceanvim's own handler is called through). Not measured: the cost of one `component()` call (three `vim.lsp.get_clients` lookups and one `vim.diagnostic.count`); there is no number for it here.

### Measured (this machine, Linux, nvim 0.12.6, cargo 1.99.1)

`nvim -l bench/latency.lua <old-or-new checkout> <workspace> 5` (and `bench/gen.lua` for the synthetic one). Each number is the median of 5 cold runs, each in a fresh headless nvim whose main loop is fed a key every 4 ms from outside; "input stall" is the longest gap between two processed keys, so a blocked editor shows as one large gap. Before = commit `dbb2c0e`, after = this version.

| Workspace | Operation | total before / after | input stall before / after |
| --- | --- | --- | --- |
| demo/netwatch (1 crate, 3 files) | `:RustTargets` | 27 / 27 ms | 28 / 4.2 ms |
| | `:RustRoutes` | 44 / 43 ms | 46 / 29 ms |
| a real 114-target workspace (201 `.rs` files, 64 routes) | `:RustTargets` | 63.5 / 62.7 ms | 66 / 5.7 ms |
| | `:RustRoutes` | 335 / 325 ms | 337 / 29.6 ms |
| synthetic: 40 crates, 1640 files, 9600 routes (generated, not a real project) | `:RustTargets` | 29 / 30 ms | 31 / 5.1 ms |
| | `:RustRoutes` | 543 / 555 ms | 546 / 28.7 ms |
| netwatch with a `cargo` shim that sleeps 2 s (slow registry, toolchain download, network share) | `:RustTargets` | 4033 / 4031 ms | 4031 / 5.0 ms |
| | `:RustRoutes` | 2046 / 2045 ms | 2046 / 30 ms |
| | cold `root()` (sync wrapper) | 2015 / 2015 ms | 2018 / 2016 ms |
| | `root_async` | - / 2016 ms | - / 4.7 ms |

What this says: the work takes as long as before (the total does not improve, cargo and the parser are the same); what changed is that the editor keeps reading keys while it runs. The remaining ~29 ms stall in `:RustRoutes` is loading the tree-sitter parser and compiling the query in the first slice. The cold synchronous `root()` still blocks, now for at most 2 s instead of 5 s (the table row shows it hitting that cap with a 2 s shim); `root_async`, which the plugin's own commands use, does not. On a machine where cargo answers in 13-30 ms (all of the rows without the shim) the blocking was short; I saw the real problem once: `cargo metadata` in a workspace with a `rust-toolchain.toml` whose toolchain was not installed took 53 s on first run (longer than the old 30 s wait; I did not capture it again because the toolchain is installed now).

## Wiring it to the servers

The modules do not configure rust-analyzer or bacon-ls. This is how I wire them with rustaceanvim (taken from my config; it is not run by the specs here):

```lua
vim.g.rustaceanvim = {
  server = {
    on_exit = function(...)
      return require("xyno_rust.rust_restart").on_exit("rust-analyzer")(...)
    end,
    settings = function(root, default_settings)
      local settings = require("rustaceanvim.config.server").load_rust_analyzer_settings(
        root,
        { default_settings = vim.deepcopy(default_settings) }
      )
      local ctx = require("xyno_rust.rust_context")
      local cargo = ctx.ra_cargo(ctx.get(ctx.root(root and (root .. "/x"))))
      if cargo then
        local ra = settings["rust-analyzer"]
        ra.cargo = vim.tbl_extend("force", ra.cargo or {}, cargo)
      end
      return settings
    end,
  },
}
```

For bacon-ls, `on_exit` is the same with `"bacon_ls"`, and `before_init` rebuilds `extraArgs` from `rc.bacon_args(rc.get(root))`. The statusline component, with lualine: `lualine_x = { require("xyno_rust.lsp_status").component }`.

## How it works

The context is a small JSON file per workspace root. `:RustContext` writes it (under a lock file, then rename, so two Neovim instances cannot drop each other's entry), sends `workspace/didChangeConfiguration` to the rust-analyzer clients that serve the workspace, asks rustaceanvim to reload and restarts bacon-ls. The workspace root is the one `cargo locate-project --workspace` reports. The route picker is tree-sitter only: no LSP, it walks the `.rs` files. The status component is event driven (LSP progress, server status, text changes) and polls nothing while idle. Restart handling brings back a server that crashed (at most three times a minute) and restarts bacon-ls when Cargo.toml or Cargo.lock was saved, git HEAD moved or the manifest changed on disk.

## Platforms

- Linux: tested by the specs in this repository (`nvim -l tests/run.lua`), with a real rust-analyzer and cargo where the specs need them. The live bacon-ls half of the original supervision specs is not part of this repository, so bacon-ls itself is not exercised here.
- Windows: the Windows guards of the original code are kept (rename retries, backslash paths, the profile entry), but I have no evidence for them from this repository. In xynovim's CI the Windows job passed overall (run 39673715062). The context, crate-metadata, tasks and routes specs were not skipped whole there, but the live rust-analyzer parts of the context spec are skipped as a known issue, and the supervision and statusline spec is skipped whole on Windows. On Windows the parts of `rust_restart` that accept only absolute paths starting with `/` do nothing.
- macOS: nothing tested here. In xynovim's CI the supervision and statusline spec is skipped on macOS, and the macOS runs there were not stable (one fully green run, others flaky or failed elsewhere), so I do not claim it works.

## Extracted from xynovim

These modules come from [xynovim](https://github.com/xynorash/xynovim), my Neovim configuration for Rust. The code is the same apart from the namespace (`config.*` became `xyno_rust.*`), `setup()` taking options, the picker and terminal calls checking that snacks.nvim is there, and a few renamed identifiers: the buffer variable `xynovim_stopped` is now `xyno_rust_stopped`, the autocommand groups are `xyno_rust_lsp_status` and `xyno_rust_restart`, and the crates.io user agent and cache directory carry this plugin's name.

## Tests

```sh
nvim -l tests/run.lua                      # specs, each file in its own headless nvim; state files go to a temp XDG_STATE_HOME
XYNO_TEST_RTP=/dir/with/parser nvim -l tests/run.lua   # a runtimepath holding parser/rust.so and parser/yaml.so
XYNO_LAZY=/path/to/lazy.nvim nvim --headless -u tests/e2e/init.lua -c "luafile tests/e2e/smoke.lua"
```

The other plugins' specs run against this one with `XYNO_RUST_DIR=/path/to/xyno-rust.nvim nvim -l tests/run.lua` in each of them. Specs that need cargo, rust-analyzer or a tree-sitter parser skip with a message when it is missing. CI builds the two parsers from pinned commits.

What is not covered here: the original xynovim specs ran `:RustRestart` and the status line against a live bacon-ls next to rust-analyzer (kill -9 of both servers, SIGSTOP-ed hung servers, repeated quick kills, FocusGained restarts). Those cases were not ported, so the restart and sweep logic has no real-process spec in this repository.

## License

MIT, Copyright (c) 2026 Xynorash.
