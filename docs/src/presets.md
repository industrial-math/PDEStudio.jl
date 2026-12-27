# Presets: the Look and the Physics

A study usually has two independent halves: *how it looks* (layout, axes, colors, camera, labels) and *what is computed* (parameters, methods, sweep). PDEStudio keeps them apart with two kinds of presets:

| | Look (visual) Preset | Simulation Preset |
| :--- | :--- | :--- |
| **Holds** | Layout, plot axes, slider positions, camera, labels, exploration options, all UI styles | Shared parameters, the active methods and their parameters, the sweep, the reference and post-processing functions |
| **Ignores** | The simulation (parameters, methods, sweep, functions) | Everything visual, and source files |
| **Folder** | `<save path>/Presets/` | `<save path>/Presets/Simulation/` |
| **Save** | *Files → Look → Save* · [`save_plot_preset`](@ref) | *Files → Simulation → Save* · [`save_sim_preset`](@ref) |
| **Apply** | *Files → Look → Presets ›* + **Apply** · [`set_plot_preset!`](@ref) | *Files → Simulation → Presets ›* + **Apply** · [`set_sim_preset!`](@ref) |
| **Reset** | *Files → Look → Reset* · `set_plot_preset!()` | *Files → Simulation → Reset* · [`reset_sim_config!`](@ref) |

Both are ordinary state files (TOML, `<name>.toml`; or CSV, `<name>.csv`, the format of earlier versions and of `PDEStudio.DEFAULT_STATE_FORMAT[] = :csv`), so they can be versioned, shared and written by hand. The preset lists show both formats; a preset saved again keeps the format of its file. Full exports (the state file next to every exported figure) contain both halves; see [File Operations](file_ops.md), which also describes the TOML layout.

## In the Studio

1.  Open the **Files** tab and type a name into the **Name / path** box (`Coarse Grid` is stored as `coarse_grid.toml`).
2.  *Optional:* type a description into the **Description** box.
3.  Click **Save** in the *Simulation* row (the physics) or the *Look* row (the visual settings). The status line confirms it.
4.  To apply a preset, click **Presets ›** in its row (one line per preset with its description) and the preset's **Apply** button. Applying a simulation preset sets the `Run Simulation` lock; click it to compute.
5.  **Edit ›** opens the rows of the preset file (`Category, Scope, Parameter, Value`; the built-in look presets have no file): change a value, delete a row with ✕, or add one at the bottom (`Category, Scope` — a simulation preset may give just the scope, e.g. `Shared` — key and value, written as in the file). Changes are written to the file right away.

Preset files you copy into the folders appear the next time you open *Presets ›*.

## From Code

```julia
save_plot_preset("paper"; description = "Two columns, no titles")
save_sim_preset("coarse"; description = "N = 64, explicit methods only")

set_plot_preset!(:paper)      # the look
set_sim_preset!(:coarse)      # the physics (flags a re-run)
force_simulation()

reset_sim_config!()           # back to the configuration bound with set_sim_config!
set_plot_preset!()            # back to the default look
```

Built-in look presets: `:publication`, `:heatmap`, `:component`, `:compact3d`, `:nolabels` and `:darkmode`. `:publication` sets
font sizes, line styles and the label offsets of the 2D axes; it leaves the label offsets of the 3D axes as they are
(at `:publication`'s 5 the labels would sit on the tick labels), `:compact3d` is the preset that pulls them in.
Built-in presets are incremental: each changes only what it sets and keeps the rest of the current look. So
`:compact3d` and then `:publication` keeps the compact 3D offsets; to get `:publication` on the default look, return to
the default look first (`set_plot_preset!()` or *Global Reset*) and then apply `:publication`.

## Replace or Patch

A simulation preset is applied in one of two modes:

*   **`replace`** (written into every preset saved by the studio): the preset *is* the simulation. Shared parameters, the sweep, the active methods, their parameters and the functions all come from the file; the bound configuration's other methods stay available in the Methods tab (inactive).
*   **`patch`** (the default for hand-written files): only the entries in the file change; everything else of the bound configuration stays. Ideal for small variations such as "high resolution" or "long time".

The mode is stored in the file (`Metadata, Preset, mode, …`) and can be overridden: `set_sim_preset!(:coarse; mode = :patch)`. In both modes the code of the bound configuration is kept (its source files, its blueprint and its objects), since a preset swaps parameters, not code. A preset is to the bound configuration what an exported CSV is to its blueprint: a realization (see *File Operations*, which uses the same two modes for CSV files that name a blueprint).

*Files → Simulation → Reset* / `reset_sim_config!()` returns to the configuration last bound with [`set_sim_config!`](@ref) or loaded from a project CSV, discarding presets and editor changes applied since.

## Writing Presets by Hand

In TOML, write one table per scope (`[simulation.Shared]` with `N = 400`, see *File Operations*). In a CSV, every row is `Category, Scope, Parameter, Value` (spaces after the commas are fine); values use Julia literal syntax and are parsed safely (nothing is evaluated). Unknown categories and scopes (typos such as `Scene, plot`) are ignored with a warning. A minimal patch preset, `Presets/Simulation/hires.csv`:

```csv
Category,Scope,Parameter,Value
Metadata,Preset,description,Four times the resolution
Simulation,Shared,N,400
Simulation,Sweep,cfl,"Float64[0.2, 0.4]"
```

The simulation rows a full (replace) preset contains:

| Category | Scope | Parameter | Value (example) |
| :--- | :--- | :--- | :--- |
| `Simulation` | `Shared` | any shared parameter | `200`, `:advection_solver_1d`, `upwind` |
| `Simulation` | *method name* | any parameter override of that method | `lax_friedrichs` |
| `Simulation` | `Config` | `methods` | `Symbol[:lax_friedrichs, :upwind]` |
| `Simulation` | `Config` | `defaults` (active methods) | `Symbol[:upwind]` |
| `Simulation` | `Config` | `reference`, `postprocess` | `exact_solution`, `none` |
| `Simulation` | `Sweep` | each swept parameter | `"Float64[0.3, 0.5]"` |
| `Metadata` | `Preset` | `description`, `type` (`simulation`), `mode` | `replace` |

Text values are written as plain text (`upwind`); text that would read back as something else, such as `1e3`, is written in quotes. Numbers and vectors whose type the plain literal doesn't show are written with it: `1.5f0` (`Float32`), `Float16(0.1)`, `SA{Float64}[1.0, 2.0]` (an `SVector`), so they read back with their type.

!!! note "Which values keep their type through a CSV file"
    Simulation parameters are the values PDEStudioCore accepts: `Int` (`Int64`), `Float64`, `Float32`, `Float16`
    (also `Inf`/`NaN`), `Bool`, `Char`, `Symbol`, text (any, including empty text, quotes, commas and newlines),
    `nothing`, `SVector`s, tuples, pairs, vectors and matrices with their element type, `Dict`s, and structs with an
    identity (`@param_struct`) and enums. A CSV reads the data among them back with value and type; ranges and
    `MVector`/`SMatrix` come back as plain arrays (the data hash is the same). Structs, enums and containers holding
    one are *objects*: the CSV holds them as text in `Object` rows, a reload takes them from the configuration that
    its blueprint builds (see *File Operations*), and the editors don't change them. A visual preset uses the categories `Scene` (scopes `Plot`, `Layout`, `Camera`, `Labels`, `Exploration`) and `UI` (one scope per style group, e.g. `UI, export, animation_FPS, 30`). The axes are stored per variant (`x_axis_1d`, `y_axis_1d`, `x_axis_nd`, `y_axis_nd`, `z_axis_3d`); files from earlier versions use `x_axis`, `y_axis` and `z_axis`, which are read as the variant of the file's plot style. Keys are always the backend names, never display labels.

!!! note
    Applying a *visual* preset never changes the simulation, and applying a *simulation* preset never changes the look. Loading a full export CSV (load button, drag & drop or `set_sim_config!("file.csv")`) applies both.
