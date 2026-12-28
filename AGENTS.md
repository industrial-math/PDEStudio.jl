# PDEStudio.jl

Makie-based interactive frontend for PDE simulations run with PDEStudioCore.jl (which it
reexports): an interactive plotter for Eulerian and Lagrangian data in 1–3 D, a
tabbed control panel with editor pages for the simulation config (and a raw `SimulationConfig` editor), visual and simulation presets, CSV
config files, and static/animated exports. Works with GLMakie (local) or WGLMakie +
Bonito (served from a compute node); CairoMakie is used for exports.

## Commands

```bash
julia --project -e 'using Pkg; Pkg.test()'                 # full suite (needs the X display; the container has Xvfb on :99)
julia --project=test -e 'using Pkg; Pkg.instantiate()'      # once
julia -t 8 --project=test test/runtests.jl                  # same suite, faster to iterate
PDESTUDIO_TEST_GROUP=editors julia --project=test test/runtests.jl   # one test group (helpers, plots-1, plots-2, editors, agent, rendering, figures-1, figures-2, smoke, browser)
julia --project=docs docs/make.jl                           # docs (instantiate docs env first)
pipx run aisignoff report --html docs/src/assets/aisignoff.html --with-source  # optional, before make.jl: the AI Signoff Report page (CI does it)
(cd test/browser && npm ci)                                 # once: playwright-core for the browser tests
```

The suite is compile-bound (~30 s per process for the first window, simulation and plot), so `runtests.jl` runs it
as test groups in parallel child processes (`PDESTUDIO_TEST_JOBS`, default: CPU threads / free memory, at most the
number of groups; `1` runs everything in one process). Every top-level `@testset`, and each new `@testset` in the
UI testset, needs an `ingroup("<group>") &&` in front (keep the groups balanced); every UI group runs the shared
setup first. The headless groups (`HEADLESS_TEST_GROUPS`: `agent` for the agent API and the UI logic behind it,
`rendering` for headless plot rendering and the state files, `figures-1` and `figures-2` for the figure layer,
`smoke` for one quick pass through every layer) run
without a display: they don't load GLMakie and remove `DISPLAY` and `WAYLAND_DISPLAY` themselves, also when started on
their own with a display. A group should take at most about 5 minutes alone; split one that grows beyond that.

Testsets don't depend on their order: every top-level testset of the headless groups starts with `fresh_studio!()`
(defined above the helpers in `runtests.jl`), and so does the shared setup of the UI groups
(`fresh_studio!(headless = false)`). It closes the window and resets the manager, the save path (a new temporary
one), the figure path, the statistic registry (to `:pointwise_diff` only: load `"hyperbolic"` where needed), the
mode, dimensions, compute and error-field settings and the file dialog. A new top-level testset starts with it too
and sets up everything else it needs itself; new global state goes into `fresh_studio!`, not into a testset that
happens to run earlier.

CI (the organisation's shared Julia CI, `test-groups` input) runs **one job per test group**, under `xvfb-run`, with
the group in `PDESTUDIO_TEST_GROUP`; the check names end in the group. The **full groups run only on the lowest
supported Julia** (1.12, Project.toml's compat; `.github/workflows/julia-ci.yml`, which also builds the docs and the
AI signoff report and uploads the coverage), and the **latest release runs only `smoke`**
(`.github/workflows/julia-ci-latest.yml`, a few minutes: the package loads, the PDEStudioCore API check, an agent-API
round trip through CSV and TOML state files, a one-panel `render_figure` with digests and `verify_figure`, a heatmap
and a lines plot drawn headless). They are two workflows because the shared workflow's `Tests` check accepts only one
`Tests` job per workflow run; the checks to require are `ci / Tests` and `ci-latest / Tests`. Keep `smoke` small (no
detailed assertions, those belong to the other groups) and extend it only for something that breaks with a new Julia
or Makie release. A new group goes into `TEST_GROUPS` in `runtests.jl` **and** into one of the workflows'
`test-groups` lists (normally julia-ci.yml's): a group in neither list silently doesn't run in CI. Group names match `^[a-z0-9][a-z0-9._-]*$`. (The GitHub App can't push
workflow files; a change of the list goes to the maintainer as a patch.)

The **Syntax** workflow (`.github/workflows/syntax.yml`) fails within about a minute, before any precompilation, when a
`.jl` file under `src/`, `test/` or `docs/` doesn't parse (a merge that dropped an `end`), when `test/runtests.jl` has two
top-level testsets of the same name, when a top-level testset (or one in the shared UI testset) isn't in exactly one
group of `TEST_GROUPS` (missing `ingroup`, unknown group), when a group has no testset or when the `test-groups`
lists of the workflows calling the shared Julia CI together differ from `TEST_GROUPS` (a group in neither, an unknown
group), or when a tracked md/jl/toml/yml file has merge conflict markers. Run it locally
(a few seconds, no environment needed) before committing a merge or rebase: `julia .github/scripts/syntax_check.jl`.

The suite ends with browser tests (`test/browser/`): the studio served with WGLMakie, driven in headless
Chromium by `upload.js` (real clicks, file chooser, drops). They run when node, `test/browser/node_modules` and a
Chromium (`chromium` on the PATH, `PDESTUDIO_CHROMIUM`, or Playwright's) are there, and are skipped otherwise;
`PDESTUDIO_BROWSER_TESTS=true` makes them required, `false` skips them. CI doesn't run `npm ci` in `test/browser`,
so its `browser` job skips them (one skipped test). Playwright's `evaluate` counts
as a user gesture in the page, which matters for anything gated on user activation (file pickers).

The window is invisible in the container. To check what a change looks like, export a
frame (or `save("x.png", fig)`) and view the PNG with the Read tool; don't claim a visual
fix without having looked at the result.

## Layout

| Path | Contents |
|:-----|:---------|
| `src/PDEStudio.jl` | Module, plot caches, `PlotManager` (the single `manager`), `LOCK_HIERARCHY`, `@with_lock` |
| `src/UILogic.jl`, `src/Controls.jl`, `src/UIStyles.jl` | Window layout, tabs and editor pages (fixed widgets, parked off-screen when hidden), menus, sliders, styles |
| `src/PlottingLogic.jl`, `src/MakiePlotting.jl`, `src/Render.jl`, `src/PlottingUtils.jl` | Building and updating plots, render primitives (lines, heatmap, contour, scatter, volume) |
| `src/DataHandler.jl` | Loading sweep data from PDEStudioCore into `PlotSweepData` |
| `src/ConfigIO.jl` | CSV config read/write, provenance (git commit, package versions), exports |
| `src/StateFiles.jl` | State files as TOML (reader, writer, `convert_state_file`, `DEFAULT_STATE_FORMAT`): the same rows as the CSV, read into the same `(parsed, raw)` dictionaries (`_read_state`) |
| `src/Presets.jl` | Visual and simulation presets (stored under `<save path>/Presets/`) |
| `ext/PDEStudioWGLMakieExt.jl` | Browser uploads (Browse… picker, drag & drop) via the Bonito session of each WGLMakie screen; `receive_upload!` in `src/UILogic.jl` does the rest |

## Reactive architecture (read before touching UI code)

- State lives in the typed `PlotManager` (`PDEStudio.manager`); `reset_manager!` rebuilds it
  from the field defaults, so new state is a new field with a default, not a dictionary key.
- Updates flow through observables in tiers:
  `:Simulation → :Data → :Layout → :Plot → :Slider → :PlotData → :UI`.
  Tier work is wrapped in `@with_lock :Tier begin … end`. The locks are re-entrancy
  guards for synchronous observable cascades, not thread locks: the body is **silently
  skipped** if the same tier or any higher tier is currently held (except with
  `manager.bypass_locks`, used for headless exports). So code that "does nothing" is
  often running inside a higher tier's cascade; put the work in the right tier instead of
  removing the lock.
- Listeners are stored in `manager.listeners` (one per key) or `main_render_observers`;
  reuse those so they're replaced and cleaned up on rebuilds rather than stacking up.
- Keep the frontend backend-agnostic: no GLMakie- or WGLMakie-only calls in `src/`
  (only `Makie`/`CairoMakie`); backend-specific code goes into a package extension
  (`ext/`) behind a hook with a generic fallback in `src/` (e.g. `_open_upload_picker(screen) = false`).

### Static panel draw and the private panel renderer

The export button and the private `_render_panel!(fig, layout)` (phase 1 of the publication figures,
`src/UILogic.jl`, not exported) draw the studio's plots into a figure of their own through the same helpers:
`_stop_animation!`, `_hold_camera!`, `_shut_down_window_plots!`, `_draw_static_panel!` (`setup_render_lift!` into the
other layout, then the window's limits and 3D camera are copied) and, in `finally`, `_release_static_panel!` and
`_restore_window_plots!` (a `:Layout` rebuild of the window). Keep the two paths on these helpers: the export's PNGs
must stay byte-identical to `_render_panel!`'s (tested). Facts the seam relies on:

- `setup_render_lift!` writes the global listener slots (`manager.listeners[:Plot]`, `:Slider`, `:PlotData`,
  `:PlotData_Sync_Widget`, `:UI`); the window's own listeners are off during the draw and the rebuild afterwards puts
  the window's back. The draw's listeners are switched off before `_render_panel!` returns (also after an error), so
  the panel is frozen.
- `Render.jl` puts each plot into a fresh cache object in `manager.caches` (emptied by the next plot step, the objects
  stay with the panel). Legends of categories are kept in `manager.category_legends` and deleted by the next plot
  step: the seam takes them out of the list.
- Computing off alone is not read-only: PDEStudioCore appends conversions to run files when its opt-in conversion
  cache (`enable_cache!`) is on. `_render_panel_csv!` loads a state CSV with both off and puts them back.
- Only the styles in `_PANEL_STYLES` are drawn (those the agent testset "Panel renderer seam" covers); add a style
  there only together with its fidelity test.
- `render_figure` (`src/Figures.jl`, phase 2) is the public user of the seam: it reads a `.figure.toml` manifest
  (`_read_figure`, all checks before drawing), draws each panel with `_render_panel_csv!` in a fresh headless studio
  (`reset_manager!` + `launch_plotter()` per panel; an open studio is refused), scales the page uniformly and stages
  its output. The manifest owns page-level things only (decision pdestudiodev-D11): don't add plot settings or
  per-panel look overrides to it; new keys need a new manifest version or an optional key with a test.
- Shared guides (`[[guide]]`, phase 3, `_share_guides!` in `src/Figures.jl`) are a page operation: after all panels are
  drawn, the members' guides are compared as drawn (`_panel_guides` right after each panel, while the studio still
  holds it; `_guide_signature`), then hidden (`blockscene.visible`, their layout space stays; with `[[guide]]
  collapse = true`, `_collapse_guide!` takes them out of the panel's layout and removes the row or column they had
  alone) and a copy of the first member's is drawn in the page grid. Never change a panel's ranges, colour maps or styles there, and never fall back
  to unshared guides silently; the legend's entry identities come from `manager.legend_ids`.
- Digests, verification and batches (phase 4, `src/FigureVerify.jl`): `digests = true` fingerprints the input files
  (SHA-256 of the bytes, one report entry per normalized path although a file is read more than once, paths relative to
  the manifest's folder or the store's `data/`; the one exception: a run file used through a panel's own store and as
  the render's store has one entry per base, both with the fingerprint of the one read before and the one after
  drawing); they are file-change fingerprints, never described as fingerprints of
  the plotted values, of the drawing code, or of files a blueprint reads by other means than Core's tracked includes.
  Reports are trusted local provenance (checked for consistency, not authenticated) and hold absolute paths.
  `verify_figure` reads files only (no studio, no writes). A render with digests reads the inputs before and after
  drawing and fails on a change; `_FIGURE_PANEL_HOOK` (called after each panel) is the test seam for that. Bump
  `_REPORT_VERSION` when the report's digest schema changes. The manifest is read once (`_FigureSpec.bytes`: parsed and
  fingerprinted from the same bytes), and a verification baseline once (`_load_report`, which checks the report's
  schema, paths and coverage before any file it names is opened); keep both single reads. A run file's first hash is
  taken after the first panel using it is drawn (not before drawing); until then its time stamp, size and inode from the
  start of the render catch a replacement, and the second read after drawing catches a later change, but no read can
  catch a change that is reverted in between. `only_stale` rerenders accept current inputs: verification of a kept
  report is the strict check.
- Publishing (`_check_destinations`, `_publish!` in `src/Figures.jl`): destinations are checked before drawing and
  again before the move (no folder, link, special file or input is ever replaced), the files are renamed into place
  (never `mv(...; force = true)`, whose fallback removes recursively), and a failing move puts the previous files back
  (only targets it installed, checked by inode; when putting back fails, the backups and the stage stay and are named);
  `_FIGURE_PUBLISH_HOOK` (before each move) and `_FIGURE_PAGE_HOOK` (the fitted page) are test seams. A batch refuses manifests whose outputs collide (`_batch_collisions`).
- Page fitting (`_fit_page!` in `src/Figures.jl`, after `_page_scale!`): a shared legend at an edge is laid out with
  `tellwidth`/`tellheight` off, so it gets `nbanks` raised until it fits the cells it spans (else an error), and a tag
  whose text overlaps any text of the page (`_text_boxes`, from the blocks' `blockscene` text plots) is lifted above its
  panel's top protrusion (else an error); text reaching over the page's edge (`_text_overhang`: Makie doesn't count the
  sideways overhang of end tick labels) widens the margin on that side (the `edge` argument of `_layout_page!`, in
  panel units; else an error). All are listed in `render.operations`. Never let a page be written with a
  guide or tag that doesn't fit.
- Correctness gates (`_render_panel_csv!`, `_render_panel!`): a panel fails rather than differ from its CSV. The
  CSV's choices in the data menus (`_PANEL_SELECTIONS`) must be the effective selections after the run
  (`_check_panel_selections`; the ordinary studio still falls back), the comparison must be the CSV's
  (`_check_panel_comparison`: target laid out, no unmatched *Compare Values* entry, the identities the export recorded in
  `Metadata, General, compare_resolved`), `_ERROR_FIELD` is set from the CSV for the panel's load only
  (`_panel_error_field`), a reference that fails (`manager.reference_failures`) or a font file that is gone fails it,
  stored runs must all be opened, `manager.failed_runs` must be empty, every axis must show a finite value of a data
  plot (`_axis_shows_values` with `_panel_data_plots`: cache primitives and External Series, not decoration), and an
  Error-level log record during a panel fails it (`_WarnCollector.errors`). Loaders that catch errors rethrow
  interrupts, also wrapped ones (`_is_interrupt`). Run files come from the panel's own run (`manager.run_file_list`, recorded by
  `_run_simulations`), not from a second dry run; a file gone afterwards fails closed.
- State isolation (`_session_settings`, `_restore_window_settings!`, `_restore_process_settings!` in `src/Figures.jl`):
  each panel starts from the caller's mode, dimensions and parameter sliders, and target module, statistic registry,
  conversion cache, error field, computing and `_CONFIRMED_CODE` are restored after every panel and at the end, in
  nested `finally` blocks (the store before `reset_manager!`, which reads presets; the temporary folder last). A new
  process setting a panel can change belongs in these snapshots. Never catch `InterruptException` in the draw
  listeners or loaders without rethrowing it.

## Conventions

- Requires Julia 1.12.
- **One configuration per studio (1.0 contract).** The studio binds exactly one `SimulationConfig`
  (`set_sim_config!`): sliders, caches, comparisons, lines, the CSV state and the agent API all
  assume one sweep and one method list. Never add features that make the studio hold a second
  configuration (panels or lines from another config, several bound sweeps). Results of different
  configurations are combined into one (methods, a swept parameter), brought in as data (External
  Series) or plotted separately. Documented in `docs/src/index.md`.
- **CSV config format is a user-facing file format.** Changing categories or keys
  (`Simulation, Sweep`, `Simulation, Config`, …) breaks users' saved files; only when asked,
  and documented in the CHANGELOG under "Breaking". CSV files store backend keys, never
  display labels. The TOML state format (`src/StateFiles.jl`, `[meta] version`) holds the same rows: a new
  category, scope or key works in both; a new option type that TOML can't say exactly falls back to the
  `{ julia = … }` literal (the agent testset "State files as TOML" sets a value of every option type).
- Every user-visible change gets a line in `CHANGELOG.md` under "[Unreleased]" (Breaking / Added /
  Changed / Fixed / Removed; the full description) and, if a user has to act on it or would
  notice it (breaking change, CSV format, changed results or hashes, stricter inputs, new API,
  a newer PDEStudioCore, big speed change), a short line in `RELEASE_NOTES.md` under
  "Unreleased". At a release (the bump PR, on the user's request) both sections become the
  version's heading (`## X.Y.Z - YYYY-MM-DD`). Keep the notes short; link to the changelog.
- Tests open the real plotter (`launch_plotter()` on GLMakie/WGLMakie, Xvfb display) and
  drive it through the manager, widgets and observables. New UI features need such a test,
  not only a manual check.
- Tests and experiments use a temporary save path (`set_save_path!(mktempdir())`).
- Every export needs a docstring; docs build with `checkdocs = :exports` (warnings only for
  missing docs and cross references, but don't add new ones). UI changes: update the
  matching page in `docs/src/` (the plot styles: `docs/src/render/`).
- Commit subjects: short and imperative, describing the user-visible change.

<!-- aisignoff:begin -->
## AI signoff

This repository declares AI use with [aisignoff](https://www.industrial-mathematics.org/aisignoff/).
Before you commit or open a pull request, run `aisignoff guide --role dev` and follow it.
If you are reviewing a change instead, run `aisignoff guide --role review`: a reviewer only reviews and changes nothing.
<!-- aisignoff:end -->

## Orchestration

State lives in files, not in any agent's memory: `.agents/state/` (tasks, decisions,
handoff) and `.agents/runs/` (worker output). Read and change it through the `agents`
MCP server (or the `agents` command), so that any model can take over at any time.

- Start a session as orchestrator with `get_briefing`; end it with `write_handoff`.
- Route work, don't do it: create tasks, `dispatch` them to the aliases in
  `.agents/config.json`, check the runs, review, mark tasks done.
- Record every decision that a later orchestrator must not undo with `add_decision`.
- Your own memory or notes system is a cache. If it disagrees with `.agents/state/`,
  the files win.
