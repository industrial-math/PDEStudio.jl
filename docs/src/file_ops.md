## Deep Dive: File Operations & Execution

The **Files** tab (name / path and description boxes, loading, export, presets) and the execution buttons below the tabs handle serialization and execution. Because PDE simulations and 3D graphics can be computationally heavy, this region works with a lock system that keeps the UI responsive.

### 🚦 The Reactive State Machine (Triggers & Locks)

To keep the Makie rendering engine from stuttering while the backend computes, the studio uses hierarchical locks: **Simulation → Layout → Plot**.

The three execution buttons (`Run Simulation`, `Apply Layout`, `Update Plot`) are your traffic lights:

*   **Green (Synced):** The plot matches the backend data and your UI settings.
*   **Yellow (Pending Action):** You changed something, and the studio waits for you to confirm it with a click on the yellow button.
*   **Coral / Red (Locked):** A higher-priority action is required first. For example, after changing a physics parameter, `Apply Layout` and `Update Plot` stay locked until you click `Run Simulation`.

Simulations that already exist on disk (same parameters, same hash) are loaded instead of recomputed.

### 📂 Loading a Saved State

In the **Files** tab, choose the file with **Browse…** (the system's file dialog; in a browser, an upload), type its path into the **Name / path** box and click **Load**, or drop it anywhere onto the window; the status line reports the result. A bare file name is enough: the studio searches the working directory, the `figures` and `animations` folders of the figure path and of the save path, the preset folders and `./Experiments` (each including one level of subfolders; a name without extension means a state file, `<name>.toml` or `<name>.csv`). The same works from code: `set_sim_config!("my_run.toml")`, `set_sim_config!("my_run.csv")`, `set_sim_config!("configs/euler2d.jl")`.

Two kinds of files can be loaded:

*   **State files** (exports and presets), TOML (`.toml`) or CSV (`.csv`), see *State files: TOML and CSV* below: values only, parsed safely. A state file that names a *blueprint* (the code that builds its configuration, see below) runs that code when it loads; one without never runs code. (A figure manifest, `.figure.toml`, is no state file: the studio says so and loads nothing; draw it with `render_figure`.)
*   **Julia files** (`.jl`) whose last expression is the `SimulationConfig`, or a function without arguments (no positional, optional or keyword arguments) that returns it; anything else is an error. The file runs in the target module (`set_target_module!`) and becomes the last of the configuration's `sources` (moved there if the configuration lists it elsewhere): runs include it after the helper files, so it may use and override what they define, and exports copy it into their blueprint.

> **⚠️ Code execution:** loading a Julia file, or a state file (TOML or CSV) that names a blueprint (see below), **runs that code with your rights**. Only load files you trust. In the studio, such a file needs a second click on **Load**: the first one only shows the warning in the status line. The second click confirms that file as it was at the first one: the file itself and, for a state file, its blueprint (the digest of its files, which is all the code it runs, or its function); another file under the same name (a new upload) or a change in between asks again. A blueprint that ran in this session doesn't ask again: other state files with the same blueprint load with one click. For a Julia file, the files its code includes (`include("helper.jl")`) are **not** covered: a change of those between the two clicks runs without a new warning.

The load button turns **green** when the file was read; press *Run Simulation* to compute and show it. A file of
another configuration loaded into a window that shows data keeps its view (plotted axes, field, component, animation,
compare and line targets) until then: the menus offer the choices of the shown data, and the data of that run takes
the file's choices.

**File dialog:** *Browse…* uses the tools the operating system brings: AppleScript on macOS, PowerShell on Windows, `zenity` or `kdialog` on Linux (GNOME, KDE and most desktops install one of them; otherwise install `zenity`, or type the path or drop the file). `PDEStudio.FILE_DIALOG[]` can be replaced by any function returning a path.

**In a browser (WGLMakie):** *Browse…* opens the browser's own file picker, and files can be dropped onto the studio; both **upload** the file to the computer running Julia, so a studio served from a remote compute node loads configurations from your own computer. The files are stored under `<save path>/Uploads/<name>/` and loaded like the *Load* button (files that run code ask for the second click). Choose (or drop) the files that belong together at once: a state file (TOML or CSV) **with the files of its blueprint folder** (the source files and its `blueprint.csv`, which tells the studio where each file belongs), or a Julia file with the helpers it includes relative to `@__DIR__`; they are stored where the loader finds them. A browser's file picker and a drop take files of one folder: a blueprint whose files lie in subfolders (`lib/solvers.jl`) can't be chosen together with its state file. Copy such an export (the state file and its blueprint folder) to the computer running Julia and load it there. Uploads are limited to 20 MB per file. If the browser doesn't open the picker right away (it only does so shortly after a click), a small panel asks for one more click on *Choose file…*.

If the file needs more parameter sliders or other physical dimensions than the open window has, the buttons turn **orange**: the configuration is staged, and the next click on *Run Simulation* rebuilds the whole window with the new limits, applies the file and runs it. (Save your current look as a preset first if you want to keep it.) Without an open window, the limits are applied directly.

### 🗄️ Opening Stored Runs

Runs already in the store (`<save path>/data/<hash>.jld2`, e.g. computed on a cluster with a solver this session doesn't have) can be looked at without the code or configuration that made them. **Load** one or several run files (`.jld2`): type their paths, or their names in the data folder of the save path, into the **Name / path** box separated by `;` (`3f2a….jld2; 9c01….jld2`), choose one with **Browse…**, or drop them onto the window together. They become **one configuration** (PDEStudioCore's `config_from_files`): one method per file, named `run_1`, `run_2`, … in the order given; the parameters all files share are shared, everything else (also a parameter that differs between them, e.g. a resolution) belongs to the file's method, so the runs are compared as methods and have no slider of their own. One file is the configuration without methods. The sliders and menus come from the data as for any configuration, and the runs are shown at once.

**Computing is off** for them (*Compute: off*; `set_compute!(false)`): *Run Simulation* only loads what is stored and nothing is written into the run files, also with statistics registered that the files don't hold (the field menu offers the statistics the files have). Switching computing on while they are shown only takes effect for the next configuration, which gets the setting from before the runs were opened.

Only runs of the store are opened. A file outside the data folder of the save path, under another name than its hash, of another file format or a symbolic link is refused, and the status line says what to do: set the save path to its store (`set_save_path!`) or bring it in with `import_sim_data`. Files are never copied into the store on their own. In a browser (WGLMakie) an uploaded run is not stored either: it opens if the store holds the same file (same name and content), otherwise the status line says what to do on the computer running Julia.

From code: `launch_plotter(files; labels = ["cons", "gas"], style = :lines)` opens a window with them, `set_sim_config!(files; labels)` binds them in an open one (then *Run Simulation*, `studio_press!(:run)`), `set_sim_config!("3f2a….jld2")` opens a single run; `labels` names the methods (one per file). `files` may be any vector of paths, e.g. `filter(!isnothing, s.files)` of a `run_all_simulations` result; a `nothing` entry (a run that isn't stored) is refused with a message.

**Exports of such a studio** record the run files and the methods' names (`Metadata, General, opened_files` and `opened_labels`). Loading the CSV rebuilds the configuration from those run files that are in the data folder of the current save path, with the exported view (active methods and their order, axes, sliders, look); runs that are missing there are left out and the status line names them, and with none of them there the load is refused with the remedy. Drop the CSV together with its run files (or `set_sim_config!([csv; files])`) to reproduce the figure: the run files are checked to be runs of the store, and the CSV opens them. These exports name no blueprint, so they run no code.

Opening stored runs needs a PDEStudioCore with `config_from_files` (the release after 0.12.3); with an older one these functions and the Load of `.jld2` files say so.

### 🧩 Blueprints and Realizations

A configuration has two parts. Its **blueprint** is the code that builds it: the configuration file with the files
it includes, or a function of a package. A state file (TOML or CSV) is a **realization** of a blueprint: it holds the concrete values
(resolution, parameters, the sweep, which methods are active) and names the blueprint. Several CSV files can name
the same blueprint: one general configuration, and a file per resolution, method or figure.

**An export writes both.** Next to its state file `<name>.toml` (or `<name>.csv`), the code is copied into a folder named after the configuration
file and the content of the code, e.g. `dmr-3fa9c2e1/`:

*   the files of `sources`, and **the files they include themselves** (helpers such as `include("lib/solvers.jl")`,
    recorded when the configuration file is loaded and at every *Run Simulation*, and the ones with a literal path,
    found in the files' text; no need to list them), each with
    its path relative to the folder they all lie in, so relative `include`s find the copies;
*   `blueprint.csv`, which says what the folder holds: the sources in their order, the other files, what builds the
    configuration (`file`: the last source; `code`: nothing in the folder, the CSV or a function it names) and the
    digest (SHA-256) of all of it: the files with
    their paths, and what builds the configuration. Changing any of it makes another blueprint.

The eight digits in the folder's name are the start of that digest. Exports with the same code share the folder,
exports with other code get another one, and a folder that holds another blueprint is never overwritten (the export
fails instead). Keep blueprint folders byte for byte, also in git (`* -text` in a `.gitattributes`): converted line
endings are other files. The CSV names the
folder (`Metadata, General, blueprint`) and pins the digest (`blueprint_digest`).

**Loading a CSV that names a blueprint** checks the folder (every file is there, and the files are the ones the
digest was made of: a blueprint runs as it was exported, or not at all), runs it, and applies the CSV's rows to the
configuration it builds:

*   the folder runs **on its own**: its sources are the copies, the originals are not looked at, and an `include`
    of any file the blueprint doesn't list (outside the folder, or added to it later) is refused before that file
    runs. The sources of a loaded export can't be changed (e.g. in the Advanced tab): load the `.jl` file for that. To change the code, load the configuration's
    `.jl` file instead: **a CSV reproduces, a `.jl` file develops** (and its next export gets a new folder);
*   an **export** (`Metadata, General, mode, replace`) is the whole realization: the shared parameters, the sweep,
    the active methods and their parameters are the file's. The blueprint's other methods stay available in the
    Methods tab: **the CSV decides which methods are active, the blueprint offers the pool**;
*   a **file written by hand** (no `mode` row) is a patch: only what it lists changes, everything else is the
    blueprint's. A whole realization can be as short as this:

    ```
    Category,Scope,Parameter,Value
    Metadata,General,blueprint,dmr-3fa9c2e1
    Simulation,Shared,Grid_Ns,"(800, 200)"
    Simulation,Config,defaults,"[:mood_u2]"
    ```

*   the blueprint always runs when the file loads (it defines the solvers, the post-processor and the statistics
    the values need). In the window this asks once per blueprint and session: a second file with the same blueprint
    loads without another click;
*   *Run Simulation* checks the folder again: a file changed since the load stops the run.

**A function as the blueprint.** Bind the function that builds the configuration, not its result:
`launch_plotter(test_advection_1d)` or `set_sim_config!(my_config)` (HyperCloud's `@plot name` does). Exports name
it (`Metadata, General, blueprint_function`), and loading one calls it again, so configurations of packages, which
have no file, get their objects back. If the configuration lists source files (e.g. a file that defines several
builders, one per variant), the blueprint folder holds that code, and the CSV names the builder: **several builders
of the same code share one folder** (the folder's `blueprint.csv` says `builds, code`). Loading runs the folder's
files, then calls the builder. It is looked up where the files ran first (a file may load a package that sets
another target module, as `using HyperCloud` does), then in the target module. Each builder is confirmed on its own.
The function must be found again by its name: one that the target module defines (like solvers), or one that the
configuration's source files define; the file that defines it becomes the last source (the folder is named after it). A configuration bound as a value (`launch_plotter(test_advection_1d())`) has no
blueprint: its exports hold values only.

**A CSV without a blueprint** holds values for solvers of packages: it loads without running code, in a session
that has the packages loaded. It can't hold objects.

**Objects come from the blueprint.** Values the CSV can only hold as text, *objects* such as a struct (a boundary
condition), an enum or a container holding one, are written as **`Object` rows** with the scopes of the
`Simulation` rows (`Object, Shared, bc, Wall(id=1)`, `Object, upwind, flux, …`, `Object, Sweep, ic, …`). The loader
takes each from the blueprint's configuration, at the same parameter (shared, the same method, or the sweep), and
checks that it has the text the CSV holds. A value whose text is too large or deep for the CSV parser (more than
10⁶ elements, nesting deeper than 32) is an object, too. Objects are never changed in the studio (the editors
refuse them), so change them in the configuration file and load that. Loading fails with an error naming the
parameter if:

*   the blueprint's configuration has no such object there, or another one, or the file has no blueprint that
    builds a configuration;
*   a `Simulation` row sets a parameter whose key is an object anywhere in the blueprint's configuration (shared,
    a method or the sweep: a struct and its text have the same identity, so the text would silently replace the
    struct; the same holds for simulation presets and the bound configuration);
*   a parameter has both a `Simulation` and an `Object` row.

Functions are no parameters (PDEStudioCore can't tell runs apart by them; give them a name or a struct instead): an
export of a configuration PDEStudioCore refuses warns that it can't run.

What a blueprint folder doesn't hold, and so can't use:

*   **files included by an absolute path** (the copy is in the folder, but the `include` still names the original:
    loading is refused). Include relative to the file: `include("solvers.jl")`, `include(joinpath(@__DIR__, …))`;
*   **data files** the code reads (meshes, tables): they are not copied. Keep them in a package, or build the data
    in code;
*   **code that is loaded in other ways** than `include` (`Base.include_string` on a text that is read, an `include`
    in another task such as `@async` or `Threads.@spawn`): it is neither recorded nor checked;
*   **files whose path is computed** and whose `include` didn't run when the configuration was loaded or run
    (`include(joinpath(@__DIR__, name))` in a branch that wasn't taken): a loaded blueprint runs exactly the files it
    lists. Includes with a literal path are found in the files' text, also where they didn't run
    (`isdefined(@__MODULE__, :f) || include("helpers.jl")`), and copied.

A configuration that was bound as a value but lists source files (`SimulationConfig(…; sources = ["solvers.jl"])`
in a script) gets a blueprint of code only: the folder runs when the export loads, and the CSV is the whole
configuration (without objects).

Configuration files that reload reliably, from the studio and from any blueprint folder:

1.  **End with the configuration:** the last expression is the `SimulationConfig`, or a function without arguments
    that returns it (`() -> SimulationConfig(...)`, `get_config() = SimulationConfig(...)` followed by `get_config`;
    not `get_config(N = 12)`: a function with arguments is refused); nothing interactive (no `launch_plotter()`, no
    `display`).
2.  **Objects in the configuration file:** structs and other objects among the parameters are created by the file
    that returns the configuration (or its helpers), never by the studio or the CSV.
3.  **No absolute paths:** include helper files relative to the file (`include("solvers.jl")` or
    `include(joinpath(@__DIR__, "solvers.jl"))`); they are copied into its blueprint. List a file in `sources`
    (`sources = [joinpath(@__DIR__, "solvers.jl")]`) if the configuration's file doesn't include it itself (code that
    was loaded before, e.g. by your startup script).
4.  **Solvers in a package** are the most robust: `using MySolvers` at the top, and the blueprint only holds the
    configuration. Packages must be installed in the environment that loads the file.
5.  **Data files** (meshes, initial conditions) are not copied: a loaded export doesn't find files that were read
    relative to `@__DIR__`. Keep them in a package (or generate them in code).
6.  **Post-processor, reference and statistics too:** an export records only their names, and the statistics are
    global (not part of the configuration). Define the post-processor, the reference, custom statistics
    (`register_stat!` + `calc_stat`) and the `set_stat_preset!` call in a file of `sources`, or in a package.

An export checks this: solvers, reference, post-processor and statistics defined neither in a file of the blueprint nor
in a package (e.g. in the REPL, or in a script that isn't a source) are named in the status line and the log, and
recorded in the CSV (`Metadata, General, code_outside_sources`): the export can't run them elsewhere. The CSV also
lists the registered statistics (`statistics`); loading it warns about the ones the session doesn't register
(after its blueprint ran). An export with objects that nothing builds again (a configuration bound as a value)
warns that the CSV can't be loaded.

```julia
# configs/advection.jl
using PDEStudio
include("solvers.jl")                    # defines advection_1d (relative to this file)

SimulationConfig(create_param_dict(:N => 100, :cfl => 0.5, :sim_func_name => :advection_1d),
                 create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                 varied = create_varied_dict(:cfl => [0.3, 0.5]),
                 sources = [joinpath(@__DIR__, "solvers.jl")])   # (optional: the file includes it itself)
```

### 💾 Exporting (Images & Animations)

The **Name / path** box is also the gateway for saving your work. Exports land in `<figure path>/figures` (static frames; with the export option `create_savefolder`, in a subfolder per name) and `<figure path>/animations`. A path in the name (`study/run_1`, or an absolute path) is honoured.

**An export is refused while *Run Simulation* is pending** (the button is yellow after an edit, a loaded or bound configuration, toggled methods or *u − u_ref*): the plots would still show the data of the previous configuration while the CSV describes the new one. Nothing is written, the status line says so, and `studio_export` throws its status as an `ErrorException`; run the simulation (or *Reset Simulation*) first. This holds for figures, animations and number tables alike.

The figure path is the save path of the data unless [`set_figure_path!`](@ref) sets another folder. When the data lies on a remote machine, e.g. a server drive mounted locally and given to `set_save_path!`, this keeps figures, animations and snapshots on your own computer while the cached runs stay on the server:

```julia
set_save_path!("/mnt/cluster/results")   # the data
set_figure_path!("~/Pictures/study")     # figures, animations, snapshots
get_figure_path()                        # where exports go now
set_figure_path!()                       # back to the save path
```

**The Direct Format Trick:**
By default, **Export** saves the figure in every format listed in the export setting `save_formats` (*Files → Settings ›*, usually `png`). Typing an extension into the filename bypasses that list:
*   **Static formats** (`png`, `jpg`, `jpeg`, `pdf`, `svg`, `eps`): `my_figure.svg` exports exactly that one file.
*   **Animations** (`mp4`, `webm`, `mkv`, `gif`): select a variable in the **Anim Target** dropdown (e.g. `t`), type `my_video.mp4` and click Export. The studio locks the camera and records the target's whole slider range (duration and frame rate: `animation_time` and `animation_FPS` in *Files → Settings ›*).
*   **Anything else** is part of the name: `run_dt0.5` exports `run_dt0.5.png` (and the other listed formats).

**Physical size: the axis in cm.** To reproduce a figure of a journal column, set the size of the axis (the plot area of
each subplot, without its tick labels, axis labels, legend and colourbar) in the export option `axis_size`
(*Files → Settings ›*) or for one export:

```julia
studio_export("column"; formats = [:pdf, :png], axis_size = (8.5, 6.0, :cm))   # each axis 8.5 cm × 6 cm
studio_export("column"; formats = [:pdf], axis_size = (85, :mm))               # the width; the height keeps the window's ratio
```

`axis_size` is `[]` (the default: the window's *Plot Width* and *Plot Height*), `(width, height, unit)` or
`(width, unit)`, with the units `:cm`, `:mm`, `:in`, `:pt` and `:px`. The window keeps its size; the export lays the
figure out again around axes of that size, and the status line names it (`axis 8.50 × 6.00 cm`). The state CSV of the
export stores the option, so loading it reproduces the figure. The page grows by the labels, the legend and the
colourbar around the axes.

The units are fixed, so sizes can be planned:

| | |
| :--- | :--- |
| Makie's unit | 1/96 inch: a *px* of the window, of *Plot Width* and of font sizes, line widths and marker sizes |
| PDF, SVG, EPS | 1 unit = 0.75 pt (CairoMakie's `pt_per_unit`); the page is the figure, in whole points |
| PNG, JPEG, animations | 1 unit = `dpi / 96` pixels (export option `dpi`, 300 by default) |

Font sizes, line widths and marker sizes are not scaled with the axis: a font size of 12 is 9 pt in a PDF (and
12 / 96 inch in a PNG at any dpi), a line width of 1.33 is 1 pt. For 8 pt text in an 8.5 cm column, set the sizes of
*Axis General* to about 10.7. The font is the look option `font` (see [Editors](editors.md)).

> **Note:** All exports are pristine. The studio renders a fresh copy of the plot for the export, so UI artifacts (slider handles, unapplied states) never appear in your files.

### 🎨 Presets vs. Full Exports

| Button | Saves | Typical use |
| :--- | :--- | :--- |
| **Export** | The figure/animation **and** a state file (TOML, or CSV, see below) with the entire state: physics, sweep, look, git commits, Julia versions, and copies of the configuration's source files. | Reproducing a figure months later. |
| **Look → Save** | The look only: layout, axes, slider positions, camera, labels, exploration options, UI styles. | Applying a house style to any simulation. |
| **Simulation → Save** | The physics only: shared and method parameters, active methods, sweep, reference/post-processing functions. | Switching between setups (coarse/fine grid, test cases) without touching the look. |

Presets are listed under **Presets ›** in the Files tab, with **Apply** and **Edit ›** (the rows of the preset file). **Look → Reset** restores the default look, **Simulation → Reset** the configuration you bound with `set_sim_config!` (or loaded from a CSV). See [Presets](presets.md) for the file format and the API.

### 📄 State files: TOML and CSV

Exports, look presets and simulation presets are **state files**: a list of rows `Category, Scope, Parameter, Value`
(the categories `Metadata`, `Git`, `Julia`, `Scene`, `UI`, `Simulation`, `Object`, `Config`). A state file is a TOML
file (`.toml`) or the CSV table of earlier versions (`.csv`); the extension decides, both hold the same rows and load
exactly alike. **New files are TOML**: the state file of an export (`profile.png` + `profile.toml`), a look preset
(`Presets/paper.toml`), a simulation preset. A preset that exists as a CSV stays a CSV when it is saved again.

**Keeping CSV.** Every CSV file written before loads unchanged and can be edited and saved as before. To write CSV
again by default, set the switch (e.g. in your `startup.jl`, after `using PDEStudio`):

```julia
PDEStudio.DEFAULT_STATE_FORMAT[] = :csv   # :toml is the default
```

**Converting.** [`convert_state_file`](@ref) converts a state file both ways. What it guarantees is checked: it reads
the new file back before it puts it in place, and the new file must hold the same rows (no row more or less) with the
same values and types, also of the elements (`Any[0xff]` holds a `UInt8`), and the same text in the text rows; else it
is an error naming the row (with both types where the texts agree), and nothing is written. So a file converts only
where the other format can say it: TOML holds every value of a CSV, but a CSV cell can't hold everything a TOML
value can (a `UInt64` the cell writes as an integer, a `Float32` look option the cell writes as `0.1`, a label of the
text `"<empty>"` with its quotes): such a file stays TOML. The rows come out in a fixed order. A hand-written CSV cell
that isn't the studio's own text, such as `1e3`, is converted as its value (`1000.0`); labels and other text rows keep
their text. The new file never replaces a folder, a link or another file that isn't a regular file, an existing file
only with `force = true`, and a TOML file that isn't a state file (a figure manifest, `Project.toml`) not at all.

```julia
convert_state_file("figures/profile.csv")                      # -> figures/profile.toml
convert_state_file("figures/profile.toml"; dest = "old.csv")   # back to CSV (force = true replaces a file)
```

An export's blueprint folder (its code) stays where it is: keep the converted file next to it.

**The TOML layout** (version 1): a `[meta]` table, then one table per category and scope with the parameters as keys.
An export of a 1D advection study (shortened):

```toml
# PDEStudio state file (TOML). Load it with set_sim_config!("<file>"), Load or a drop in the studio;
# convert_state_file converts it to CSV and back. Format: docs page "File Operations".

[meta]
format = "pdestudio-state"
version = 1

[metadata.General]
"Save Type" = "Static Frame"
Timestamp = "2026-12-26T00:35:20.745"
mode = "replace"
run_files = ["9cc087bc….jld2", "cb8cfe28….jld2"]
save_path = "/home/me/results"
statistics = []

[provenance.git."PDEStudio.jl"]
git_commit_hash = "7c88422de12a24fe0c7c53d2b57b5f859a991b5a"
git_dirty = false

[provenance.julia.System]
Julia_Version = "1.12.4"

[scene.Plot]
t = 0.0
u_axis = "Solution"
x_axis = "x"
y_axis = "none"

[scene.Layout]
compare_target = "none"
plot_height = 400
plot_style = "lines_1d"
plot_width = 500

[scene.Camera]
Axis_1_Limits = [0.0, 6.02, 0.95, 3.05]

[scene.Labels]
upwind = "Upwind"
x = "space"

[ui.labels]
title = "default"
x_label = "default"

[ui.plot_style]
color_map = "viridis"
colors = [["black", 0.8], "blue", "teal", "darkgoldenrod", "deeppink", "saddlebrown"]
line_styles = ["solid", "dash", "dot", ["dash", "dense"], ["dot", "dense"]]
line_width = 3.0
markers = ["circle", "rect", "utriangle", "dtriangle", "cross"]

[ui.y_axis_1d]
lims = []
log_floor = 1.0e-12
log_scale = true

[simulation.Shared]
N = 24
cfl = 0.5
sim_func_name = "advection_solver_1d"

[simulation.upwind]
scheme = "upwind"

[simulation.Config]
defaults = ["upwind", "lf"]
methods = ["lf", "upwind"]
postprocess = "none"
reference = "exact_advection_factory"

[simulation.Sweep]
N = [20, 40, 80]

[config.Dimensions]
allowed_dims = ["x", "y", "z", "t"]
max_params = 2
resolution_set = []

[config.Resolution_Base]
t = 50
x = 100
```

| Table | Rows of the category |
| :--- | :--- |
| `[meta]` | `format = "pdestudio-state"` and `version = 1` (required; a newer version is refused with a message) |
| `[metadata.General]`, `[metadata.Preset]` | `Metadata`: export information, blueprint, run files (`General`); description, type, mode of a preset (`Preset`) |
| `[provenance.git.<repo>]`, `[provenance.julia.<scope>]` | `Git` and `Julia`: the commits and package versions of the export |
| `[scene.Plot]`, `.Layout`, `.Camera`, `.Labels`, `.Exploration`, `.Value_Labels` | `Scene` |
| `[ui.<scope>]` | `UI`: one table per option scope (`labels`, `export`, `plot_style`, `y_axis_1d`, …) |
| `[simulation.Shared]`, `.<method>`, `.Config`, `.Sweep` | `Simulation`; `[object.<scope>]` the `Object` rows (structs of the blueprint, as text) |
| `[config.Dimensions]`, `.Resolution_Base`, `.Resolution_Ref` | `Config`: the structure of the studio. `resolution_set` lists the data resolutions that were set (used exactly); the others are limits, so coarser grids are drawn at their own points. A file without the key (written before 0.9.7) uses every `Resolution_Base` row it has exactly, as it did |
| `[types.<table>.<scope>]` | the Julia types TOML can't say, under the values' keys (see *Values*) |

A category or scope the studio doesn't know (a typo such as `[scene.plot]`) is ignored with a warning, as in a CSV;
so is a value outside a scope table (`[ui]` + `title = …`). A file that is no valid TOML, has no `[meta]` table or
another `format` is an error that says so.

**Values.** Four rules say what a value is:

1.  A value is TOML's own: boolean, integer (`Int64`), float (`Float64`), string, array (a vector), table.
2.  It has another Julia type where one is declared: in `[types.<table>.<scope>]` under the same key, else by the
    option's default (`color_map = "viridis"` is a Symbol because the default is one; `colors = [["black", 0.8]]`
    holds a tuple and Symbols because the default's elements are). A declared type applies element-wise
    (`Vector{Float32}`, `Tuple{Symbol, Float64}`, `Dict{Symbol, Int64}`); a dictionary whose keys aren't text is an
    array of `[key, value]` pairs. Type names are written as Julia prints them and read with the same safe parser as
    a CSV cell (nothing is evaluated).
3.  Text rows are strings: labels, text options (such as the title), metadata, objects. A label `"24"` stays the text
    `24`.
4.  Anything else is its literal, `{ julia = "<literal>" }` (a `Rational`, a complex number, `nothing`, a matrix, an
    integer beyond `Int64`, a vector of `Any` with elements of other types than TOML's). A literal names its own type
    and needs no `[types]` entry. A table of the one key `julia` is always a literal, so a dictionary of that one key
    is written as its literal too.

The studio writes a `[types]` entry only where rule 2's default and rule 1 don't already give the type, so an export
usually has none; simulation parameters that are Symbols, `Float32` or tuples get one:

```toml
[scene.Labels]
N = "24"                              # a text row: always a string

[scene.Value_Labels]
N = [[24, "coarse"], [48, "fine"]]    # Dict{Any, String}, known row

[ui.plot_style]
color_map = "viridis"                 # Symbol by the default
colors = [["black", 0.8], "blue"]     # tuple and Symbols by the default's elements

[ui.y_axis_1d]
lims = [0.5, 2.0]                     # Vector{Any} by the default

[simulation.Shared]
N = 24
cfl = 0.1
limiter = "minmod"
stencil = [1, 2.5]
tags = []
ratio = { julia = "1//2" }

[simulation.Sweep]
scheme = ["upwind", "lf"]

[types.simulation.Shared]
cfl = "Float32"
limiter = "Symbol"
stencil = "Tuple{Int64, Float64}"
tags = "Vector{Symbol}"

[types.simulation.Sweep]
scheme = "Vector{Symbol}"
```

A `Float32` is written as its shortest decimal (`cfl = 0.1`, not `0.10000000149011612`) and reads back as the same
`Float32`. NaN and infinities are TOML's `nan`, `inf`, `-inf`. Dates and times of TOML have no meaning in a state file
(an error).

**Editing by hand.** The file is checked strictly, so a slip is an error that names the table and key rather than a
silently different value:

*   a `[types]` entry without a value under that key is an error (a renamed or mistyped key: rename the entry with
    its value, or remove it);
*   a value that doesn't fit its type (`cfl = "fast"` under `Float32`, `N = 1.5` under `Int64`) is an error; a float
    under `Float32` is rounded as `Float32(0.1)` would;
*   an integer where the type is a float (`cfl = 1` under `Float32`) is accepted, a float for an integer type only if
    it is whole;
*   a type name the parser doesn't know (`"Float33"`, any code) is an error; an entry that disagrees with the
    option's default wins;
*   a `[types]` entry for a text row or for a `{ julia = … }` literal is an error, and so is an entry that isn't a
    type name under a key of a scope table (`missing = {}`, `[types.simulation] Shared = "Int64"`);
*   an option whose default is `true` or `false` takes `true` or `false` only (`rasterization_enabled = 1` is an
    error, also with a declared type); numeric options take TOML's numbers (`animation_FPS = 12.5`);
*   the same row twice, in tables spelled differently (`[simulation.Shared]` and `[Simulation.Shared]`), and the same
    key twice in `[key, value]` pairs (`[[1, 2], [1, 3]]`, also `1` and `1.0` of a `Dict{Any, …}`) are errors; a CSV
    keeps its last row of a key, as before;
*   `version` in `[meta]` is the integer 1 (not `true`);
*   `types`, like `meta` and `provenance`, is a reserved table name.

The types live apart from the values: **copy a `[simulation.*]` block together with its `[types]` entries.** Without
them the file still loads, but the values have TOML's own types (`limiter = "minmod"` is then the text `"minmod"`,
`cfl = 0.1` a `Float64`), which is a different configuration (a different run in the store). A file without any
`[types]` table is read the same way. Files of a development version of this format that used the tags
`{ symbol = … }` or `{ tuple = … }` are refused with a message: export them again.

The studio checks every TOML file it writes: each row reads back with the value and type the writer was given,
compared recursively (and each text row as its text), else it is written as its literal. An export writes the values
of the studio and of the configuration themselves where their CSV cell would lose the type (a `Float32` option, a
`UInt64` parameter); the preset editor keeps the values of the preset file in the rows it doesn't change, and refuses
to save a value TOML can't keep (the preset stays as it was). So exporting, loading and exporting again gives the same
file (but for the time stamp), and a preset saved unchanged holds the same values.

Limits: TOML's numbers are `Int64` and `Float64`, and some types are read from them. A declared `BigFloat` starts
from the `Float64` TOML reads (`0.1` under `BigFloat` is `BigFloat(0.1)`, not `big"0.1"`); write a `BigFloat` of more
precision as a literal (`{ julia = "big\"0.1\"" }`); the studio writes a `BigFloat` as the `Float64` of its cell, as
in a CSV. An integer beyond `Int64` (`Int128`, `UInt64`) is a literal; under a declared `Int128` or `UInt64` type a
TOML integer is limited to `Int64`'s range. A float under `Float32` or `Float16` is rounded as `Float32(x)` would:
`1e39` becomes `Inf32` and `1e-50` zero, without an error. A value whose literal doesn't say its element types (the
studio's literal of `Any[Int32(1)]` is `Any[1]`) reads back as that literal says, in TOML as in a CSV.

Data tables stay CSV: the plotted numbers (`table.csv` → `table_data.csv`), rates and External Series files are
not state files. A figure manifest (`.figure.toml`) points to panel state files of either format with its `csv` key; the name
`<name>.figure.toml` is the manifest's: no state file is written under it (an export named `paper.figure.png` is
refused before anything is written), and no state writer overwrites an existing TOML file that isn't a state file.

## Data buttons, number tables and data from outside

*   **Data row of the Files tab:** *Resolution ›* (the display resolutions), *Compute: on/off* (the session setting
    `set_compute!`: off, *Run Simulation* and loaded files only show what is stored and list the missing runs) and
    *u − u_ref: on/off* (`set_error_field!`: the pointwise difference to the reference as a field, added when data is
    loaded, so *Run Simulation* after switching).
*   **Number tables:** a name ending in `.md`, `.txt` or `.csv` makes **Export** write the plotted numbers of the 1D subplots
    (`studio_export_data`: the points with the local log-log slopes, a Markdown table per subplot or CSV text) instead
    of a figure; `foo.csv` writes `foo_data.csv`, because `foo.csv` is the state CSV of the export `foo`; `md` or `txt` among the export formats (*Settings ›*) writes them next to the figure.
*   **Data from outside:** **Load** (or a drop) of a plain CSV file with two numeric columns draws it in the 1D and 2D
    plots as an *External Series* named after the file (`studio_add_series!`), in the plotted x variable and the
    vertical one (the dependent field of a 1D plot, the y variable of a 2D plot, e.g. a curve separating regions of
    a heatmap): it is hidden while the plot shows other axes. The format: one point per line, its first two numbers, separated by a
    comma, a semicolon, a tab or spaces (a decimal comma is read with a semicolon or tab, `0,25;2e-3`); quotes and a
    header line are skipped. A file that is neither this nor a studio CSV is reported in the status line. The series are an option page, *UI →
    External Series* (points per label, line style, width, marker size; colours and markers continue the methods'
    lists; `series_colors` gives a series its own colour, or a method's: `Dict("Euler" => :mood_u2)`, also
    `studio_add_series!(label, x, y; color = :mood_u2)`), get legend entries and are saved with the look (presets, exports). Loading the same file again replaces
    it; `studio_clear_series!()` removes them.
*   **Columns by name, looks and error bars per series:** for a table with a header, type the column names into the
    rows `csv_x`, `csv_y`, `csv_errors` (one column for symmetric bars, two as `low, high`) and `csv_group` (one
    series per value of that column) of *UI → External Series* before **Load**; empty rows read the first two numbers
    of each line as before. Rows with a missing or non-numeric value in a column read are left out. The same page
    has `series_styles` (a series' own look: `Dict("paper" => Dict(:style => :markers, :marker => :rect,
    :marker_size => 12))`, with `:style` one of `:lines`, `:markers`, `:markers_lines`, and `:line_style`,
    `:line_width` optional), `series_errors` (`Dict("paper" => [(down, up), …])`, one pair per point) and
    `series_order` (the labels in the order the series were added, `["paper", "fit"]`: legend entries, colours and
    markers follow it; series it doesn't list come after, alphabetically, so a look written before the key draws them
    alphabetically as before; to reorder, type the list). Scripts
    use `studio_add_series!(label, x, y; style, marker, errors, …)` or `studio_add_series!(path; x = :t, y = :CD_cv,
    errors = :err, group = :case)`. The points are copied into the look: an exported state CSV dropped into the
    studio draws the series again without the table.
*   **A table at its own points instead of a series:** grid styles draw grid data with at most the display
    resolution (100 points per space axis by default, see [Rendering](rendering.md)) at its own points, so a table
    given as 1D grid data keeps its points (e.g. a solver `table_solver(p) = create_sim_data(collect(Float64,
    p[:xs]), collect(Float64, p[:ys]), p)` and `launch_plotter(cfg; style = :scatter_lines)`). A table of more than 100 points needs
    `set_resolution!(:x, length(xs))`, or External Series.
