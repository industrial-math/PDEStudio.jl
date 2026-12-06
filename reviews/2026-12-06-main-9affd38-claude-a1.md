# AI review of PDEStudio.jl `main` at 9affd38 (version 0.9.3)

- **Reviewer:** Claude Opus 5 (Anthropic) [effort=high], new session without the generating conversation (no
  access to the authoring sessions' memory or transcripts)
- **Reviewed:** the repository as it is on `main` at 9affd3808f17cd82d76c7ec374b5171d07c8b7a8 (whole files, see
  "What was checked"), against the registered PDEStudioCore 0.12.2, on 2026-12-06
- **Level:** A1
- **Highest finding:** major

This review looks at whole files as they are now, not at one change. So the guide's split into "in this change"
and "outside this change" doesn't apply: every finding below is a finding about the reviewed files. The highest
severity among them is the findings word of the attestation.

## Summary

PDEStudio's core paths hold up well. The CSV format round-trips the values I tried with their types: texts that
look like numbers or `nothing`, spaces, commas, quotes, newlines, `Float32`/`Float16`, tuples, pairs, `Dict`s and
`Char`s. Exports reload with the same configuration, labels and value labels. Blueprint folders are shared, checked
against their digest and reloaded with their objects (`Object` rows). Patch CSVs written by hand work. Visual presets
round-trip insets, External Series and axis options. The test suite passes and the docs build without warnings.

I found one major problem: an export whose CSV can't be written still reports success. There are five minor ones
(reversed axes with manual limits, marker/legend mismatch, non-atomic `studio_set!`, an exception escaping from the
layout step, dead UI options) and a few trivial doc issues.

## What was checked

- Read completely: `src/ConfigIO.jl`, `src/DataHandler.jl`, `src/Presets.jl`, `src/AgentAPI.jl`,
  `src/PlottingLogic.jl`, `src/MakiePlotting.jl`, `src/PlottingUtils.jl`, `src/Render.jl`, `src/UIStyles.jl`,
  `src/Controls.jl`, `src/PDEStudio.jl`, `src/Precompile.jl`, `ext/PDEStudioWGLMakieExt.jl`, `README.md`,
  `CHANGELOG.md`, `docs/src/index.md`, `docs/src/file_ops.md`, `docs/src/presets.md`, `docs/src/agents.md`,
  `docs/src/api.md`. Also the repository's `CLAUDE.md` and the guide's rules.
- Read in part (not attested): `src/UILogic.jl` (lines 280–840, the load/upload/run/drop handlers, and 2519–2858, the
  export, camera and animation handlers), `test/runtests.jl` (group setup only).
- PDEStudioCore 0.12.2 sources were consulted where PDEStudio relies on them (`generate_tasks`, `assemble_params`,
  `joint_sweep`, the example solvers).
- Experiments: scripts in a scratch folder outside the repository, each with `set_save_path!(mktempdir())`, headless
  (`studio_headless!()`), Julia 1.12 with `--project=test`. They covered CSV value round trips through
  `_write_rows`/`_read_csv`, an export→reload of a value-bound configuration, a `.jl` configuration with a helper
  include and a `@param_struct` object (export, reload, re-export into the same blueprint folder, and a hand-written
  patch CSV), the README and agents-page examples, visual preset round trips, and the reproductions listed with
  each finding. PNG exports were viewed where a finding is visual.

## Findings

| # | Severity | Where | Finding | Status |
|---|---|---|---|---|
| 1 | major | `src/UILogic.jl:2761` (and `:2729`), `src/ConfigIO.jl:1424-1427`, `src/AgentAPI.jl:437` | An export whose CSV can't be written still reports success. | confirmed |
| 2 | minor | `src/PlottingUtils.jl:632-661` (`xlims!`/`ylims!`/`zlims!` at 643, 648, 655) | Manual axis limits (`lims`) switch a reversed axis back to unreversed. | confirmed |
| 3 | minor | `src/Render.jl:578-579, 610-613` (also `:127-128`, line styles) vs `src/PlottingUtils.jl:1675-1682` | Markers and dashed line styles of the 1D styles come from the position among the methods that have data, but the legend uses the position among all active methods. | confirmed |
| 4 | minor | `src/AgentAPI.jl:830-850` | `studio_set!` isn't atomic for menu values: earlier changes stay applied and unapplied when a later value is invalid. | confirmed |
| 5 | minor | `src/MakiePlotting.jl:649-652`, `src/DataHandler.jl:15`, `src/UILogic.jl:2789` | With a configuration PDEStudioCore refuses, every layout rebuild throws out of the observable callback (export, Apply Layout, style change). | confirmed |
| 6 | minor | `src/UIStyles.jl:251, 354-355, 510` | UI options that do nothing (`sort_legend`, `show_lines`, `show_scatter`), and the `compact3d` preset writes an option that doesn't exist (`axis_general.legend_pos`). | confirmed by code search |
| 7 | trivial | `src/AgentAPI.jl:403` | `studio_export(...; rasterize = 2.5)` throws a `MethodError`. | confirmed by signature |
| 8 | trivial | `CHANGELOG.md:3-6, 255` | "Unreleased" holds the changes of the released 0.7.x–0.9.3, and it says "(the compat is 0.11)" while `[compat]` is 0.12. | confirmed |
| 9 | trivial | `README.md:7` | The build badge points to `.github/workflows/CI.yml`, which 6fb0397 deleted (the workflow is now `julia-ci.yml`). | confirmed |
| 10 | trivial | `CLAUDE.md:16`, `docs/Project.toml` | `julia --project=docs docs/make.jl` documents the registered PDEStudio, not the checkout. | confirmed |

### 1 (major): an export without its CSV is reported as a success

**What goes wrong:** the static and the animation export call `save_params_to_csv(...) && push!(...)`.
`save_params_to_csv` catches every error, logs it with `@error "CSV Save Failed"` and returns `false`. The export
handler ignores that result. It then sets the status line to "Exported <name> (png) to …" at level `:ok` (`UILogic.jl:2764`),
or "Animation saved …" (`:2732`). `studio_export` only checks that `manager.last_export` isn't empty
(`AgentAPI.jl:437`), so it returns the image path alone and throws nothing.

Two documented contracts are broken:

- the `studio_export` docstring: "A failed export throws an `ErrorException` with the status line";
- the CHANGELOG "Breaking" entry "An export fails if one of the configuration's `sources` is missing"; and, by
  the same code path, docs/src/file_ops.md: "a folder that holds another blueprint is never overwritten (the export
  fails instead)".

In the window, the person sees a green "Exported" while the reproducibility record (the CSV and the blueprint) is
missing. Nothing but the log says so.

**Evidence (confirmed):** I loaded a `.jl` configuration that includes a helper, ran it, deleted the `.jl` file, then
ran `studio_export("after_rm"; formats = [:png])`. The log shows `CSV Save Failed: ArgumentError: source file not
found: …/config.jl`. The call returned `["…/figures/after_rm.png"]` and the status read "Exported after_rm (png) to
…/figures". The folder held only `after_rm.png`. The blueprint-folder conflict throws inside the same `try` of
`save_params_to_csv` (`ConfigIO.jl:1355-1363`), so it ends the same way; I followed that case in the code but didn't
run it.

### 2 (minor): manual axis limits un-reverse a reversed axis

**What goes wrong:** the 0.9.3 CHANGELOG says "Reversed axes stay reversed: … The studio now sets limits in the
axis's direction" (`_limits!`). `apply_axis_limits_overrides!` still calls Makie's `xlims!`/`ylims!`/`zlims!` with
increasing limits. Makie then sets `xreversed = false`. This function runs after `_apply_axis_styles!` in the UI step
and at the end of every data step, so an axis with both `reversed = true` and `lims = [a, b]` is always drawn
unreversed: in the window, in snapshots and in exports. The workaround is `studio_view!(xlims = …)`, which uses
`_limits!`, instead of `lims`.

**Evidence (confirmed):** I ran `test_advection_1d()` with lines over x, then
`studio_option!(:x_axis_1d, :reversed, true)`. `ax.xreversed[]` was `true`. After
`studio_option!(:x_axis_1d, :lims, [0.2, 0.8])` it was `false`, and it stayed `false` after a slider move. The PNG
export shows 0.2 on the left and 0.8 on the right.

### 3 (minor): markers and line styles don't match the legend when a method has no data

**What goes wrong:** `initialize_base_plot!` for `:scatter_lines`, `:scatter_colors` and `:lines_1d` takes the marker
and the dashed line style from `m_idx`, the index into `valid_methods` (the methods that have data at this slider
position). The UI step later re-colours each primitive by `_style_index(method)`, its index among all active methods,
but sets only the marker *size*, not the marker or the line style. The legend (`_collect_legend_elements`) uses
`_style_index` for colour, marker and line style. So when a method before another one has no data, the later
methods are drawn with the colour of their own index but the marker and line style of the previous index, and the
legend shows a different marker. A method can have no data because its runs failed, or because they are missing
with `set_compute!(false)`, or because of a gap in the sweep.

**Evidence (confirmed):** I used `test_advection_1d()` plus a method `:bogus` (unknown scheme, so its runs fail),
with `defaults = [:exact, :upwind, :bogus, :lax_wendroff]` and the style `:scatter_lines`. `lax_wendroff` is drawn
with marker `:utriangle` (index 3) in orange (index 4), and its legend entry shows `:dtriangle` (index 4).

### 4 (minor): `studio_set!` leaves earlier changes applied when a later value is invalid

**What goes wrong:** the docstring says "Every name is checked before anything is set; an invalid name or value
throws an `ArgumentError`". Names are checked up front, and so are slider values (`AgentAPI.jl:834, 844-846`). Menu
values are not: `_set_control!` runs control by control (`:847-850`), and an invalid menu value throws in the middle.
The controls set before it keep their new values, and the apply step (`_apply_steps!`) never runs. The window then
shows menus that don't match the drawn plot, with *Apply Layout* and *Update Plot* pending. An agent that corrects
the value and retries works on a different state than it assumes.

**Evidence (confirmed):** I ran `test_heat_1d()` with lines (no statistics registered), then
`studio_set!(:plot_style => :scatter_lines, :x_axis => :t, :u_axis => :l1error)`. It throws "u_axis has no option
:l1error". Afterwards `studio_state()` reports style `scatter_lines`, x = `t`, pending `[:Layout, :Plot]`, while
`active_plot_type` is still `lines_1d`.

### 5 (minor): with a configuration PDEStudioCore refuses, layout rebuilds throw out of the callbacks

**What goes wrong:** take a configuration with a parameter PDEStudioCore refuses, such as a struct without
`param_identity`/`@param_struct`. *Run Simulation* handles it well: the status line reads "Running failed: …". But
the `:Layout` listener has no `try`. Its first step, `_template_data` → `does_sim_data_exist(params)`, throws the same
`ArgumentError`. So every layout rebuild throws out of the observable callback: Apply Layout, a style change, and
the rebuild at the end of every export (in the `finally` at `UILogic.jl:2789`). From `studio_export` this surfaces as a
raw `ArgumentError` after the files were written, not as the documented `ErrorException`. The `:Plot` and `:UI`
steps catch their errors and report them in the status line; `:Layout` and `:PlotData` don't.

**Evidence (confirmed):** I loaded a `.jl` configuration whose shared parameter `bc` was a plain struct, then ran
`force_simulation()`, which reported "Running failed: … doesn't declare what identifies it". `studio_export` then
wrote the PNG and the CSV (with the warning "the configuration can't run") and threw that `ArgumentError` from the
`:Layout` listener, with a stack trace through `_handle_layout_trigger!` → `update_plot_data_collection!` →
`_template_data` → `does_sim_data_exist`.

### 6 (minor): UI options that do nothing

The *UI* tab and `studio_options()` list `axis_general.sort_legend`, `plot_style.show_lines` and
`plot_style.show_scatter`. Nothing in `src/`, `ext/` or `docs/` reads them (`grep` finds only their definitions).
They are saved in presets and exports. The built-in `compact3d` preset sets `axis_general.legend_pos = :td`, which
nothing reads either, and which then appears as an extra option in the UI tab and in saved files. The CHANGELOG
already removed the `:convergence` preset for doing nothing; these are the same kind of problem.

### 7–10 (trivial)

- **7:** `studio_export`'s docstring says "a number sets the resolution factor", but the keyword is typed
  `rasterize::Union{Nothing, Bool, Integer}`, so `rasterize = 2.5` throws a `MethodError`, not the
  `ArgumentError` the other inputs get.
- **8:** `CHANGELOG.md` says "What has changed since the last release" over an "Unreleased" section, but the tags
  v0.7.2 … v0.9.3 exist and the section describes them. The Breaking entry at line 255 says "(the compat is 0.11)";
  `Project.toml` has `PDEStudioCore = "0.12"`.
- **9:** `README.md:7` links the badge of `actions/workflows/CI.yml`. Commit 6fb0397 deleted that workflow and
  9affd38 added `julia-ci.yml`, so the badge points to a workflow that no longer exists.
- **10:** `docs/Project.toml` lists `PDEStudio` without a `[sources]` path and no manifest is committed, so
  `julia --project=docs -e 'Pkg.instantiate()'` resolves the *registered* PDEStudio. The docs are then built from
  it, not from the working tree. Today they are identical: the tree of v0.9.3, cfc1e31, is the one in the resolved
  manifest, and `src/`, `ext/` and `docs/` are unchanged since. On a branch with source changes, the
  `CLAUDE.md` command builds docs of the release instead.

## Plausible, not confirmed (no severity counted)

- `_handle_data_trigger!` (the `:PlotData` step, `MakiePlotting.jl:769-777`) has no `try`, unlike the `:Plot` and `:UI`
  steps. An error while a slider moves would escape into Makie's event handling. I found no input that triggers it.
- `scatter_2d` on grid data (`Render.jl:464-467`) builds its points with a `lift` on `obs_x`, `obs_y` and `obs_u`.
  `_sync_eulerian_data_to_cache!` notifies the changed coordinates before `obs_u`, so during a resolution change the
  points and the colour vector can briefly have different lengths. I didn't reproduce this.

## Test and docs results

- Test suite, `DISPLAY=:99 timeout 40m julia -t 8 --project=test test/runtests.jl` (6 groups in parallel): exit 0.
  `helpers` 351 passed, `editors` 495 passed, `plots-1` 116 passed, `plots-2` 72 passed, `agent` passed (the runner
  prints the last testsets: 12 + 6 passed), `browser` 1 broken (skipped: no node in the container, as expected).
- Docs: `julia --project=docs docs/make.jl` (after instantiating the docs environment) built without errors or
  warnings about missing docstrings or cross references. Only the expected "could not auto-detect the building
  environment. Skipping deployment". Every export has a docstring. See finding 10 for which package version the
  docs environment builds.

## Files not read completely (left out of the attestation)

- `src/UILogic.jl` (3205 lines; read 280–840 and 2519–2858)
- `test/runtests.jl` (4606 lines; read the group setup only), `test/browser/*`
- `docs/src/overview.md`, `docs/src/editors.md`, `docs/src/rendering.md`, `docs/src/sliders.md`,
  `docs/src/aisignoff.md`, `docs/src/render/*.md`, `docs/make.jl` (read the page list only)
- `Project.toml`, `CITATION.*`, `REUSE.toml`, `SIGNOFF.toml`, `.github/`, `logos/`
