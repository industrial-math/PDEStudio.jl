# Scripting & AI Agents

Everything a person does in the studio window is also available as a function: reading what the plots show, looking
at them, operating the controls and moving the camera. Scripts can use it to drive the studio, and AI agents (or any
program that reads text and looks at images) can explore results the way a person would, with or without a display.

The functions work on the open studio (`launch_plotter`) through the same widgets as a mouse: a visible window shows
what the script does, and when a function returns, the studio has finished updating.

A studio binds one `SimulationConfig` at a time, by design (see *One configuration per studio* on the [home page](index.md)):
results of other configurations are combined into that one (methods, a sweep), brought in as data
([`studio_add_series!`](@ref)) or plotted in a studio of their own.

## Without a display

[`studio_headless!`](@ref) makes CairoMakie the active backend. The studio is then built in memory, so no window,
X server or browser is needed (e.g. on a compute node, in CI, or in an agent's sandbox):

```julia
using PDEStudio
studio_headless!()
launch_plotter(test_heat_2d(); style = :heatmap)
describe_studio()                 # what is shown, as text
studio_snapshot("heat.png")       # what it looks like, as an image
```

With a visible window (GLMakie, or WGLMakie in a browser) the same functions work unchanged. A GLMakie window renders
snapshots itself; without a display, and in a browser, CairoMakie renders them. CairoMakie can't draw volumes: a
snapshot of a volume plot then shows the empty axes, and the status line says so.

[`reset_plotter!`](@ref)`()` only closes the window: the configuration, the look options (axis limits, styles, ...),
labels and External Series are kept for the next `launch_plotter`. Between two independent plots of a script, e.g.
two panels of a figure, use [`reset_manager!`](@ref)`()`, which clears them.

## Stored runs

Runs in the store can be opened without the solver or the configuration that made them: they become one
configuration, one method per file, with computing off (see [File Operations](file_ops.md), *Opening Stored Runs*):

```julia
set_save_path!("results")
files = find_sim_data(Dict(:sim_func_name => :cad_solver); verbose = false)
launch_plotter(files; labels = ["cons", "ghost", "gas"], style = :lines)    # a new window
set_sim_config!(files[1:2]); studio_press!(:run)                           # in the open one (Load does both)
studio_state().opened_files                                                # the files, in the order of the methods
set_sim_config!("two_runs.csv"); studio_press!(:run)                       # an export of them: rebuilt from the store
```

Files outside the data folder of the save path are refused with an `ArgumentError` that says what to do; nothing is
copied. `describe_studio` lists the opened runs; `set_compute!(true)` returns `false` while they are shown.

## Reading what is shown

[`describe_studio`](@ref) prints a summary meant to be read by a person or an agent:

```text
PDEStudio (CairoMakie, 1259×928 px)
Status [ok]: Simulation finished in 1.5 s: 6 runs, 6 ran, 0 cached.
Configuration: solver solve_heat_2d; methods adi, exact, explicit; active exact, explicit, adi
  swept r = 0.1, 0.25, 0.3
Plot: style heatmap_flat (2D); x = x, y = y, z = none, u = Solution, component 1
  plot 1: "R = 0.100 | Time (T) = 0.000" [Position (X) | Position (Y)] x ∈ [0.000, 1.000], y ∈ [0.000, 1.000]
    explicit: values [-0.212, 1.295]
Controls (studio_set! / studio_press!):
  plot_style [style, applies with :apply_layout] = :heatmap_flat  ∈ {:lines_1d, :lines_2d, …}
  x_axis [menu, applies with :update_plot] = :x  ∈ {:x, :y, :r, :t} — X-Axis (an entry :stat|dim puts the statistic on the x axis, against the dependent field)
  …
  r [slider] = 0.1  (0.100, 0.250, 0.300) — swept parameter (shown: 0.100)
  t [slider] = 0.0  (100 values, 0.000 … 0.050) — dimension
  run [button] — Run Simulation
  …
```

- [`studio_state`](@ref) returns the same as data: status line, configuration, plot style, the variables on the axes,
  comparison, sliders, and per subplot its title, labels, the shown limits (and the camera angles of 3D plots) and the
  range of the plotted values per method.
- A dimension slider (`:t`, …) has 100 evenly spaced positions, and the plots draw the stored snapshot (or grid line)
  nearest to it. The value reported for it is the time (or coordinate) of the data drawn, the one the title prints:
  with snapshots at t = 0, 0.5, 1, `studio_set!(:t => 0.3)` returns `t = 0.5`, and `describe_studio`,
  `studio_controls` and `studio_state` (`drawn`, `shown`) say 0.5; the slider position is the `value` of the slider in
  `studio_state().sliders` (here 0.303). Compare `studio_data` with an exact solution at the drawn time.
- Styles that show one method (heatmaps, surfaces, filled contours, volumes, …) show the method chosen by
  `studio_option!(:plot_style, :method_index, i)`; `describe_studio` names it. Compare the methods side by side with
  `studio_set!(:compare_target => :methods)`.
- Swept parameters beyond the window's parameter sliders (`set_max_params!`) have no slider: the plots show their
  first value, and `describe_studio` marks them.
- [`studio_data`](@ref) returns the plotted numbers themselves (coordinates and values per method), so a program can
  compute with what is shown instead of reading it from an image. With *Lines* (`:line_target`) over time or a swept
  parameter, the curves are keyed `Symbol("method##k")` (method `method` at the `k`-th value of the lines);
  `studio_data(p).labels` and `studio_state().plots[p].labels` give the legend's name of each key (e.g.
  `"explicit, R = 0.6"`), and `describe_studio` prints it next to the key. `studio_data(p).series` holds the External
  Series the subplot draws (`label => (x, y, errors)`, the points as added; see *Data from outside* below).
- With the 1D line styles `describe_studio` notes "line_styles inactive: dashed_lines = false" while the curves are
  drawn solid: the `line_styles` list is used only with `studio_option!(:plot_style, :dashed_lines, true)`.

## Looking at it

[`studio_snapshot`](@ref) writes a PNG and returns its path (by default a new file in `<figure path>/snapshots/`, see [`set_figure_path!`](@ref)):

```julia
studio_snapshot()                                   # the plot grid with colorbars and legends
studio_snapshot("window.png"; area = :window)       # the whole studio, control panel included
studio_snapshot("detail.png"; plot = 2, px_per_unit = 2)   # subplot 2 alone, twice the resolution
```

Figures for a paper or report come from [`studio_export`](@ref), which does what the *Export* button does. It draws
the plots anew without the controls and writes them to `<figure path>/figures/`, together with a CSV of the studio
state that reloads the view. It returns the paths of the files:

```julia
studio_export("profiles")                                  # the formats of the export settings (PNG), plus profiles.csv
studio_export("profiles"; formats = [:pdf, :svg], dpi = 600)
studio_export("density"; formats = [:pdf], rasterize = true)  # plots as images inside the PDF: small files for fine grids
studio_set!(:anim_target => :t); studio_export("evolution.mp4"; fps = 24, duration = 5)
```

In a headless studio (`studio_headless!()`) nothing is opened in an image viewer.

**Convergence rates and tables:** [`studio_rates`](@ref) gives the local log-log slopes of the 1D curves of a
subplot (for an error over `N` the observed order is the negative slope), `describe_studio` lists them when the x
axis is a swept parameter, and [`studio_export_data`](@ref) writes the plotted numbers with them, as Markdown
(`"convergence.md"`: a table per subplot) or CSV. The External Series a 1D subplot draws (a paper's errors, below)
are included: in `studio_rates` under `Symbol(label)` (`Symbol("label (series)")` if a method already has that
key), in the tables after the methods under their labels, so the observed order of a paper's data is read like the
study's (`studio_rates()[Symbol("SL7 (paper)")]`).

**Data from outside:** [`studio_add_series!`](@ref) draws a small table in the plot's coordinates, e.g. a paper's
errors next to the study's (`studio_set!(:x_axis => :N, :u_axis => :l1error); studio_add_series!("SL7 (paper)", Ns,
errors)`) or a front `t(x)` over a heatmap (`studio_set!(:plot_style => :heatmap, :x_axis => :x, :y_axis => :t)`
first). The series belong to the axes shown when they are added (x and the vertical variable: the dependent field
of a 1D plot, the y variable of a 2D plot) and are hidden while the plot shows others; they get a legend entry
where the style has one, count for the limits of 1D plots and are drawn by exports. Their options are the UI scope `series`
(`studio_option!(:series, :line_style, :dot)`, `:data` holds the points), saved with the look;
`studio_clear_series!()` removes them. In the window the same comes from loading a plain two-column CSV.

Each series can have its own look and error bars, and the columns of a table can be chosen by name:

```julia
studio_add_series!("experiment", Ns, errs; style = :markers, marker = :rect, marker_size = 12, color = :black,
                   errors = σ)                                  # markers only, symmetric bars y ± σ
studio_add_series!("fit", Ns, fit; style = :lines, line_style = :dot, line_width = 2,
                   errors = (down, up))                         # line only, asymmetric bars
studio_add_series!("forces.csv"; x = :t, y = :CD_cv, errors = (:lo, :hi), group = :label)   # one series per label
```

`style` is `:lines`, `:markers` or `:markers_lines`; `marker`, `marker_size`, `line_style` and `line_width` override
the scope's options for that series (kept in `series_styles`, `label => Dict(:style => :markers, …)`), the error bars
are kept in `series_errors` (`label => [(down, up), …]`). Legend entries, colours and markers follow the order the
series were added (`series_order`, a list of labels; the same label again keeps its place). The points of a CSV are copied into the look, so an
exported state CSV dropped into the studio draws the series again, error bars and looks included. On a log axis
the points it can't show are left out, with their error bars, and so is a bar whose low end isn't positive. The
window offers the same on the page *UI → External Series*: the rows `series_styles`, `series_errors` and
`series_order`, and
`csv_x`, `csv_y`, `csv_errors`, `csv_group`, the columns that **Load** (or a drop) of a CSV with a header reads.

**Zoom insets:** [`studio_inset!`](@ref) adds a small axis in a corner of a 1D subplot that shows its curves in a
region (e.g. a contact discontinuity), with a box marking the region; exports draw it, `studio_clear_insets!()` removes
them. The insets are the UI option page *UI → Zoom Inset*, saved with the look: the first has the named options
(`studio_option!(:inset, :x_lims, (0.45, 0.6))`, `:y_lims`, `:position`, `:size`, `:plot`, `:visible`), `more_insets`
lists further ones as `(x_lo, x_hi, y_lo, y_hi)` with the corner, size and subplot optional; `studio_inset!` appends
to it.

**Expensive data:** with `set_compute!(false)` (or `launch_plotter(config; compute = false)`, or the Files tab's
*Compute: on/off* button) the studio computes nothing: *Run Simulation*, launching and loading a configuration file only look at what is stored. Missing runs
stay gaps in the plots and are listed in the status line, in `studio_state().missing_runs` and by
`describe_studio()`. An export records its save path and the data files of its runs (`Metadata, General, save_path`
/ `run_files`); loading it with another save path names the files that are missing there, so you know what to copy.

## Operating the controls

[`studio_controls`](@ref) lists every control with its kind, value and choices, under the names
[`studio_set!`](@ref) and [`studio_press!`](@ref) take:

```julia
studio_set!(:t => 0.02)                                    # a dimension slider (returns the time of the snapshot drawn)
studio_set!(:r => 0.25)                                    # a swept parameter, by its name
studio_set!(:plot_style => :contour, :y_axis => :t)        # style and axes (a group name gives its first style)
studio_set!(:compare_target => :methods, :compare_columns => 3)
studio_set!(:methods => [:explicit, :exact])               # the active methods (runs the simulation)
studio_press!(:run)                                        # a button
```

`studio_set!` presses the button a change needs (*Update Plot*, *Apply Layout* or *Run Simulation*) once after all
changes, and returns the new values and the status line. The changes of one call are made in the order the controls
depend on each other, whatever order they are given in (style, methods, layout and comparison, x/y/z axes, the
dependent field, then the sliders after the rest is applied), so `studio_set!(:compare_target => :none, :r => 0.25)`
sets the slider the comparison held (a slider that the same call puts on an axis or into the comparison is left as it
is). Every name is checked before anything is set. A name or value that doesn't exist throws an `ArgumentError` listing the valid
ones, so an agent can correct itself, and the studio stays as it was before the call (a value found invalid only after
earlier controls of the call were set, e.g. a dependent field the new axes don't offer, returns those to their former
values).

**Statistics** (errors, mass, …) are dependent fields (`:u_axis`) over the dimensions they keep or over swept
parameters, in a 1D grid style such as `lines` (particle data is converted). A run computes the statistics registered
before it, so register them first (`set_stat_preset!("hyperbolic")`: errors, mass, norms; or `register_stat!`), then
run; without statistics the solution is the only dependent field:

```julia
set_stat_preset!("hyperbolic")                                           # before the run (in an open studio: then studio_press!(:run))
launch_plotter(test_advection_1d())
studio_set!(:plot_style => :lines, :x_axis => :t, :u_axis => :l1error)   # the error over time
studio_set!(:x_axis => :cfl, :u_axis => :l1error, :t => 1.0)             # the error over a swept parameter, at t = 1
```

For lines with markers (a convergence plot), use the style `:scatter_lines` (*Scatter Lines*) instead of `:lines`;
`studio_option!(:plot_style, :marker_size, 10)` sets the size of its markers.

Over a swept parameter, each run is taken at its stored time nearest to the `:t` slider; runs with other time steps can
differ there (the title shows one of them), so for convergence studies use a common output time or a statistic of the
final state. A 2D plot over a swept parameter and a data axis (a heatmap over the final time `T` and `t`) is drawn
over the axis of the run with the largest extent along it: each run shows its values at its own nearest points, and
is blank where its own axis ends.

The `:u_axis` entry of `studio_controls` (and `describe_studio`) names the statistics the current axes don't offer and
how to get them, or, when the data has none, how to compute them. An x-axis entry `:l1error|t` is something else: it puts the statistic on the x axis, against the
dependent field.

The look (the *UI* tab) is changed with [`studio_option!`](@ref); [`studio_options`](@ref) lists the scopes and keys:

```julia
studio_option!(:plot_style, :color_map, :plasma)
studio_option!(:y_axis_1d, :log_scale, true)
studio_option!(:labels, :title, "Heat equation")
```

Particle pictures (see *Particle Pictures* on the [Scatter](render/scatter.md) page): markers in particle spacings
(`studio_option!(:plot_style, :marker_unit, :spacing)`, then a `marker_size` of about 1: the size is kept when
switching, and a warning says when it is larger than 3 spacings), one colour and a legend entry
per value of a field such as `tags` (`studio_option!(:plot_style, :categorical, true)`, names by
`set_value_label!(:tags, 1 => "inlet")`, listed by [`studio_categories`](@ref)), and the clip of a 3D particle plot
([`studio_clip!`](@ref)`(:y, 0.0; side = :above)`, `thickness` for a slab, [`studio_clear_clip!`](@ref)); `studio_data`
then returns the particles drawn and `describe_studio` names the categories and the clip.

On a log-scaled axis, values of a line or scatter plot that aren't positive (an error that is exactly 0 at t = 0) are
left out of the drawing; the axis stays logarithmic. A log-scaled x axis over a swept parameter (a convergence plot over
`N`) has its ticks at the swept values (20, 40, 80, …; every second or third one if the labels don't fit), other log
axes at decades.

To keep such values visible, the axes of 1D plots take a floor or a symlog scale (see *Log Axes with Zeros* in the
rendering guide): `studio_option!(:y_axis_1d, :log_floor, 1e-16)` draws the values at or below 1e-16 at the floor
(a dotted line, tick label `≤ 10⁻¹⁶`; `studio_rates` gives no slope there), and `studio_option!(:y_axis_1d, :symlog,
true)` a scale linear for `|u| ≤ linthresh` (`:linthresh`, 0: automatic) and logarithmic beyond, for signed values
too (it switches `log_scale` off). `studio_state().plots[i].scales` reports the scale, linear range and floor of each axis.

2D plots of a domain that isn't square: `studio_option!(:axis_general, :aspect, :equal)` draws one unit of x as long
as one unit of y (*Equal Aspect of 2D Plots* in the rendering guide). Exports keep the axis width and take the height
from the limits; `studio_state().plots[i].aspect` is `:equal` where it is drawn, and `describe_studio` says why it
isn't (1D, 3D, log axes).

Ticks of one's own on any axis scope: `studio_option!(:x_axis_1d, :ticks, [0.01, 0.1, 1, 10, 1000])` and
`studio_option!(:x_axis_1d, :tick_labels, Dict(1000 => "∞"))` (e.g. Kn = ∞ run at 1000; the other ticks
keep the axis's labels; the plain "∞" lines up with them, a math `raw"$\infty$"` sits a few pixels higher). `[]` and an empty `Dict` give the automatic ticks back.

1D curves can be drawn transformed, without changing the data: `studio_option!(:y_axis_1d, :transform, kind)` with
`kind` one of `:none`, `:abs`, `:change` (`u − u₀`), `:relative_change` (`u / u₀ − 1`), `:abs_relative_change`,
`:diff` (`u[i] − u[i−1]`) or `:ratio_to` (`u / u_ref`, the method set with `studio_option!(:y_axis_1d,
:transform_reference, :upwind)`); `u₀` is the curve's first value. `studio_data`, `studio_rates`,
`studio_export_data` and `describe_studio` report the transformed values, `studio_state().transform` the transform and
what it can't draw. The export's CSV stores it (see *Display Transforms* in the rendering guide):

```julia
studio_set!(:plot_style => :scatter_lines, :x_axis => :t, :u_axis => :mass)
studio_option!(:y_axis_1d, :transform, :abs_relative_change)    # |M / M₀ − 1|, the drift of the mass
studio_option!(:y_axis_1d, :log_scale, true)                     # (the 0 at t = 0 is left out)
```

Lines (`:line_target`) over the variable that is on a plot axis are off (the status line says so): they would draw
the same curve once per value. Stored runs that can't be shown, e.g. because the display resolution needs more than
5 × 10⁷ points (x × y × t), are reported in the status line as an error, and `studio_export` refuses to write a
figure without them: lower the resolution (`set_resolution!(:t, 50)`) first.

## Moving the camera

| Function | What it does |
|:---------|:-------------|
| [`studio_view!`](@ref) | sets the limits (`xlims`, `ylims`, `zlims`) and, for 3D plots, the camera angles in degrees (`azimuth`, `elevation`) |
| [`studio_zoom!`](@ref) | zooms in (`factor > 1`) or out, around the middle or a `center`, optionally along some axes only (`dims = :x`) |
| [`studio_pan!`](@ref) | moves the view by fractions of its size (`studio_pan!(0.25)`: a quarter view to the right) |
| [`studio_rotate!`](@ref) | turns the camera of 3D plots by some degrees |
| [`studio_reset_view!`](@ref) | returns to the automatic view that follows the data |

All of them act on every subplot or on one (`plot = 2`); linked 2D subplots (*Compare Link*) move together, as in
the window. The view they set stays while sliders move and the data updates (the camera is locked, as with the *Lock
Camera* button), until [`studio_reset_view!`](@ref) or until [`studio_set!`](@ref) or [`studio_press!`](@ref) changes
the plotted variables, the plot style or the comparison: the old limits would show the wrong range, so the plots follow
the data again. A view locked with the *Lock Camera* button, or loaded with a preset or CSV file, stays. Angles
are in degrees; log and symlog axes zoom and pan on their scale. Zooming a 3D plot narrows its limits, so what lies
outside is cut off, as when zooming with the mouse.

## An agent's loop

A typical exploration alternates looking and acting, and checks every step with the returned values or the state:

```julia
studio_headless!()
launch_plotter(test_advection_1d())
describe_studio()                                   # what is there, which controls exist
studio_set!(:t => 1.0)                              # the final time
img = studio_snapshot()                             # look at it
studio_zoom!(4; center = (0.5, 0.0))                # a closer look at a feature
studio_snapshot()
d = studio_data(1)                                  # the numbers, e.g. to compare methods
maximum(abs, d.methods[:upwind].u .- d.methods[:lax_wendroff].u)
studio_reset_view!()
```
