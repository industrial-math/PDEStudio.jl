## Deep Dive: Rendering Configuration

The two red-titled sections of the **Plot** tab—**Layout options** and **Plot options**—are the visual engine room of PDEStudio. These panels define exactly how your high-dimensional simulation tensors are sliced, projected, and compared on the screen. 

### 🏗️ Layout Options (Structural Geometry)

The Layout Options section dictates the physical structure of the Makie grid. Because changes here require destroying and rebuilding plot axes and legends, modifying these settings will turn the **Apply Layout** button yellow, signaling that a structural rebuild is required.

#### 1. Plot Style
*   **Plot Style:** the button shows the current plot type and opens a page with every supported style, grouped by geometry (*Lines*, *Scatter*, *Contour*, *Heatmap*, *Volume*); the current one is highlighted, a click chooses another (◀ Back keeps it). The page adapts to the mode: Lagrangian (particle) data offers the scatter styles matching the dimension of the particles.
*   **Plot Width / Plot Height:** the size of each subplot in pixels, any whole number from 50 to 5000 (type it and press Enter; other input is refused with a message in the status line). It is the size of the axis (the plot area, without tick labels, axis labels, legend and colourbar), in Makie's unit (1/96 inch). Exports can draw the axis at a physical size instead: the export option `axis_size` (see [File Operations](file_ops.md)).

#### 2. The Comparison Engine
Instead of constantly tweaking sliders to compare states, you can unroll your dimensions across a multi-column grid.
*   **Compare Target:** You can compare *almost anything* side-by-side. You can unroll different **Methods** (e.g., comparing an Upwind solver vs. a WENO solver), split vector **Components** into separate plots, compare **Time** steps, compare **Fields** (one subplot per dependent field, e.g. the L1 errors of several statistics: list them in *Compare Values*; each subplot keeps its own y label and range, with colour-mapped styles its own colour range and labelled colorbar; coupling shares the x axes), or compare across any **Varied Parameter** (e.g., different grid resolutions `N`, or text-valued sweeps such as scheme names; each subplot is titled with its value).
*   **Grid Columns:** the number of subplots per row of a comparison, any whole number from 1 to 12.
*   **Compare Values:** which values the comparison shows: `all`, or a list in the order of the subplots, e.g. `1e-5, 1e-3` (swept values or times: the nearest one each), `1, 4` (components) or names (methods, text-valued sweeps). Entries that match nothing are named in the status line. It goes back to `all` when a configuration with other swept values is bound. Scripts set it with `studio_set!(:compare_values => [1e-5, 1e-3])`.
*   **At most 12 subplots:** with `all`, comparisons over time or over long sweeps show up to 12 evenly spaced values (always including the first and the last), so a run with hundreds of time steps does not create hundreds of axes. The compared variable's slider is disabled while the comparison is active.
*   **Times of the drawn run:** a comparison over time and lines over time take their times from the run the sliders select (with several methods, the first numerical one drawn), and each subplot title or legend label names the time of the snapshot it draws (typed times: the stored one nearest to each). When a swept parameter changes the time axis (e.g. a sweep over the end time) and its slider moves to a run with other times, the comparison or the lines are rebuilt for that run by themselves, without *Apply Layout*.
*   **Axis labels** are shown once per row (y) and column (x) of the grid: on the leftmost and the lowest subplot.
*   **Lines / Line Values:** 1D plots draw one line per method, or, with *Lines* set to time or a swept parameter, one line per method and value (all of them, or those listed in *Line Values* as in *Compare Values*), each in its own colour and labelled in the legend (`upwind, N = 40`; the value alone with one method). The three initial conditions of a study in one panel, a lattice next to a jittered cloud, or profiles at several times. The parameter's slider is off meanwhile and the titles leave it out. It combines with a comparison over something else: with *Compare: Methods* every subplot shows one method, its lines are named and coloured by their value alone (the same in every subplot) and the legend lists the values once; lines over the compared variable itself are off (the status line says so). The rows *Legend*, *Legend Placement*, *Lines* and *Line Values* are shown for the 1D line and scatter styles, which have a legend; other styles hide them. A detached legend at the top or bottom is one row of entries as long as it fits the width of the plots; a longer one is wrapped into as few rows as fit (in the window and in exports, again whenever the plot width changes), and one too wide even with one entry per row gets room beside the plots, so it is never cut off; the axes keep their size. The window is sized to fit the plots at their *Plot Width* and *Plot Height* with the legend and the controls: making the window smaller by hand doesn't shrink the plots or rewrap the legend, it shows only part of the layout (the right side is cut off). To fit a smaller window, lower *Plot Width*; the legend then rewraps. Scripts: `studio_set!(:line_target => :ic, :line_values => [1, 3])`.
*   **Compare Link (Coupling):** When comparing multiple plots, this dropdown dictates how they share visual limits:
    *   *Fully Coupled:* All subplots share the exact same X/Y/Z axis limits and a single global Colorbar. Perfect for 1-to-1 visual comparisons.
    *   *Axes Only:* Limits are locked together, but each plot gets its own local color range.
    *   *Colorbar Only:* Axes can zoom independently, but the color mapping is universally locked.
    *   *Decoupled:* Every plot scales completely independently.
    *   Compared **Fields** are different quantities: every subplot keeps its own colour range and colorbar in every mode, the coupling only links the axes.

### 🔀 Grid and Particle Styles

The style page groups the styles by geometry; the last group, **Particles**, draws the data as particles at their
positions (Lagrangian, as computed, nothing is resampled), every other style draws it on a grid (Eulerian), at the
display resolution (*Files → Resolution ›*, `set_resolution!`; 100 points per space axis by default). Unless you set
it, the resolution of a space axis is a limit: grid data with at most that many points on the axis is drawn at its
own points (a table of six uneven values keeps its six points, a 31 × 31 field shows its 31 × 31 cells; nothing is
interpolated to more points), finer grid data is resampled onto even points, with a warning if its stored points were
uneven (they move; set the resolution to their number to draw them as stored). A resolution you set (`set_resolution!`
or a number on the *Resolution* page, which then says "data" instead of "data, at most") is used exactly, also above
the stored points; ↺ makes it a limit again. Data from outside (`studio_add_series!`, a CSV table) is drawn at its own
points as an External Series, with its own look and error bars if given.
PDEStudioCore converts data of the other kind (particle data is interpolated onto a grid, grid data becomes
particles), so every style shows every dataset:

| | Grid styles | Particle styles (`particles_1d`, `particles_lines`, `particles_colors`, `particles_2d`, `particles_surface`, `particles_3d`) |
| :--- | :--- | :--- |
| **Shows** | fields on a grid | the particles; the page offers those of the particles' dimension |
| **Axes** | any variable, statistic or swept parameter | the particle positions |
| **Statistics** | over time, swept parameters and space | — (use a grid style) |

Switching between a grid and a particle style redraws right away (within a group *Apply Layout* as usual): the
window, the bound configuration, the look and the editors stay, the data is reloaded for the other kind (the results
are cached). Presets and CSV files store the style name, so they restore the particles; `@launch particles
test_particles_2d()` opens them directly, and `@launch` without a style picks a particle style for particle data.
With a particle style, *Files → Resolution ›* lists only the references (evaluated on a grid).

**References and the drawn time:** a reference solution (a method recognised as one, e.g. `analytical_solution`) is
evaluated for every sweep point on the domain of that point's numerical data (a sweep over the final time or the
domain size moves it) and at the times of that data, so at every position of the time slider the numerical curve and
the reference show the same time; *Files → Resolution ›* sets the reference's points in space (by default 1000 for
data with one space dimension, so shocks stay sharp, and 200 per axis otherwise). Statistics are evaluated on the
reference too: the registered ones that need no reference (fields such as a pressure; errors are left out) and the
fields the configuration's post-processor adds, so a derived field can be drawn against the reference (a
post-processor that fails on reference data is named in the log, once). With `set_error_field!(true)` the numerical
data also gets the field *u − u_ref* (`:reference_error`), the pointwise difference to the reference at the drawn
points. Data drawn with a
grid style (grid data, and particle data scattered to the grid) is not interpolated in time: it shows its stored
snapshots at their own times, all of them up to the time resolution of *Resolution ›* (default 50), otherwise that
many, evenly spread over the stored ones. A time resolution of 1 shows the last snapshot: curves over time are a
single point then (lines draw nothing), and animations are refused. (Data with more snapshots than the time
resolution is read in full on every reload; with `enable_cache!(true)` the cached conversion is used only up to the
time resolution, so raise it to the number of snapshots to reload large data from the cache.) The title shows the
time (and other grid values on sliders) of the drawn data, the snapshot nearest to the slider position, not the
slider position itself. Particle styles show every stored time. A reference is evaluated at up to the reference time
resolution (default 100) of the drawn times, so when the data shows more times than that (particle styles, or a
reference time resolution below the data's), the reference shows the nearest of those.

### 📐 Plot Options (Data Projection)

While Layout dictates *how* things are drawn, Plot Options dictate *what* is drawn. Changes made here are instantly resolved via the **Update Plot** button without needing to rebuild the layout.

#### 1. The X $\rightarrow$ Y $\rightarrow$ Z Hierarchy
The independent axes cascade strictly from top to bottom (X, then Y, then Z). This prevents mathematically impossible plots (like plotting X versus X).
*   When you select an **X-Axis**, that variable is removed from the available options for Y and Z.
*   Selecting a **Y-Axis** further restricts the available options for Z.
*   *Auto-Correction:* If you change your Plot Style from a 3D volume down to a 1D line plot, the studio will automatically detect the incompatibility, disable the Y and Z axis selectors, and reset the plot to prevent the engine from crashing.

#### 2. The Dependent Field (U-Axis)
The **U-Axis** selector is highly intelligent and reacts to your choices in the X/Y/Z dropdowns. It analyzes the backend statistical registry and automatically hides metrics that do not mathematically fit your chosen axes.
*   **Dimensional Filtering:** If you set your axes to `Position (X)` and `Position (Y)`, the U-Axis will only allow you to plot 2D spatial fields or profiles. It will automatically hide purely temporal statistics (like a time-series of Total Energy) because they lack the required spatial dimensions.
*   **The `Solution` Guarantee:** The raw, un-integrated physical state vector of your simulation is labeled `Solution`. Because it natively spans the entire mathematical domain (all space and time), it will *always* be available in the U-Axis dropdown, regardless of your axis configuration.

#### 3. Statistics as Axes
Statistics that keep a single dimension (e.g. an error per time step) or no dimension at all (e.g. a total error, plotted over a swept parameter such as `cfl`) also appear as **X-Axis** options, listed as `<Statistic> (<dimension>)`. Selecting one gives error-history and convergence plots without leaving the studio.

#### 4. Vector Components
If the variable selected in the U-Axis is a multi-dimensional state vector (e.g., a fluid momentum vector $[\ \rho u, \ \rho v]$), the **Component** dropdown will automatically activate, allowing you to quickly scrub through the individual scalar layers of that vector.

#### 5. Display Transforms of 1D Curves
A 1D grid plot (lines, scatter lines, …) can draw a transform of its curves instead of the values themselves, for
example the relative drift of a conserved mass, `|M(t) / M(t₀) − 1|`, from the stored statistic `mass`. It is an option of
the look, *UI → Y Axis (1D) → transform*: the button **›** of the row steps through the transforms, or type one
(`:abs_relative_change`); from a script `studio_option!(:y_axis_1d, :transform, :abs_relative_change)`.

| Transform | Drawn (`u₀`: the first finite value of the curve, at its smallest x) | Y label |
|:----------|:-------------------------------------------------------------------|:--------|
| `:none` | the values (default) | `Mass` |
| `:abs` | `abs(u)` | `\|Mass\|` |
| `:change` | `u − u₀` | `Mass − Mass₀` |
| `:relative_change` | `u / u₀ − 1` | `Mass / Mass₀ − 1` |
| `:abs_relative_change` | `abs(u / u₀ − 1)` | `\|Mass / Mass₀ − 1\|` |
| `:diff` | `u[i] − u[i−1]`, the change from the previous point (none at the first) | `ΔMass` |
| `:ratio_to` | `u / u_ref`: `u_ref` is the curve of the method `transform_reference` at the same x values | `Mass / Mass (upwind)` |

* **What is drawn is what is reported.** The transform acts on the curves before the axis limits, the log axis, the
  legend and the insets, so `studio_data`, `studio_rates`, `describe_studio` and the exported numbers
  (`studio_export_data`; the Markdown table names the transform) hold the transformed values. On a log axis, values
  that aren't positive are left out as always: the drift is 0 at the first point, and a curve that is exactly
  conserved draws nothing and has no legend entry.
* **Nothing is stored.** The data files are not changed and no statistic is computed: the transform is part of the look,
  saved in the state CSV of an export (`UI, y_axis_1d, transform`) and in look presets. Loading the export (with its
  blueprint folder, or dropping both into the studio) and running it draws the same figure. An export written before
  the option existed draws its curves untransformed, as it did then.
* **Limits.** Only 1D grid styles are transformed; 2D and 3D styles and particle styles draw the data as it is (the
  option stays set). A relative change of a curve whose first value is 0, or a ratio to a method that has no data at
  those x values, is not drawn; the status line and `describe_studio` say why. External Series are drawn as given.
* **Not a statistic.** The transform is a fixed list, not a formula, and the transformed curve can't be chosen as a
  dependent field elsewhere. A derived quantity that should be stored with the runs belongs into a post-processor.
  Statistics that compare with a reference (`mass_error`, `relative_mass`, the errors of the `hyperbolic` preset) need
  a configuration with a reference; without one they are never evaluated, and `describe_studio` and the error of
  `studio_set!(:u_axis => :mass_error)` say so.

#### 6. Log Axes with Zeros: Floor and Symlog
A log axis can't draw values that are zero or negative: by default, line and scatter plots leave them out and the
axis stays logarithmic, so the drift of a mass is missing at its first point and a quantity that is conserved exactly
draws nothing. The axes of 1D plots (*UI → X Axis (1D)* and *UI → Y Axis (1D)*, `:x_axis_1d`, `:y_axis_1d`) have two
ways to show them:

| Option | Values | Draws |
|:-------|:-------|:------|
| `log_floor` | a number > 0; `0.0` (default): none | on a log axis (`log_scale`), the values at or below the floor *at* the floor |
| `symlog` | `true` / `false` (default) | a symlog scale instead of `log_scale`: linear for `\|v\| ≤ linthresh`, logarithmic beyond |
| `linthresh` | a number > 0; `0.0` (default): automatic | the linear range of the symlog scale; automatic: the power of ten at or below the smallest magnitude drawn that isn't zero |

```julia
studio_option!(:y_axis_1d, :transform, :abs_relative_change)   # |M / M₀ − 1|: 0 at t = 0, 0 everywhere if conserved
studio_option!(:y_axis_1d, :log_scale, true)
studio_option!(:y_axis_1d, :log_floor, 1e-16)                    # zeros on the floor
studio_option!(:y_axis_1d, :symlog, true)                        # or: 0 on a linear part, decades above it
```

* **The floor is never taken for data.** It is drawn as a dotted line across the plot, its tick is labelled `≤ 10⁻¹⁶`,
  and no tick lies below it. `describe_studio` names it, `studio_state().plots[i].scales` reports
  it (`floor`), `studio_rates` and the slopes of `studio_export_data` give no slope at points on the floor, and the
  Markdown table of `studio_export_data` says that the values listed as the floor are at or below it. The numbers of
  `studio_data` and of the export are those drawn (the floor). A floor above some positive values draws them at the
  floor as well. The floor applies to log axes only; it stays set while the axis is linear or symlog.
* **Symlog.** Zero and negative values are drawn as they are, so signed quantities (a signed mass error) show both
  sides. The ticks are 0 and the decades (or every second, third, … decade) beyond the linear range, `−10⁻⁶` for
  negative values; a range on one side of the linear part gets the ticks of a log axis. `symlog` and `log_scale`
  exclude each other: switching one on (button or `studio_option!`) switches the other off; in a file with both,
  `symlog` wins. `studio_state().plots[i].scales` gives `kind = :symlog` and the `linthresh` in use.
* **Everywhere the axis is.** Both act after the display transforms (§5), on the curves, External Series (on the floor
  too), insets (the floor line, the symlog ticks), manual limits (`lims`), reversed axes, zoom and pan
  (`studio_zoom!`, `studio_pan!` move on the scale) and exports. Gridded and particle plots of 2D and 3D axes are not
  affected.
* **Stored in the look.** The options are saved in the state CSV of an export (`UI, y_axis_1d, log_floor`, `symlog`,
  `linthresh`, and the same for `x_axis_1d`) and in look presets, so loading the export draws the same figure. An
  export or look written before the options existed loads unchanged: no floor, no symlog.

#### 7. Equal Aspect of 2D Plots
By default a plot area fills its cell (*Plot Width × Plot Height*, or the export's `axis_size`), so a domain twice as
wide as high is drawn squeezed into the cell's ratio. With `aspect = :equal` (*UI → Axis General → aspect*: the
button **›** of the row steps through `:auto` and `:equal`, or type one; from a script
`studio_option!(:axis_general, :aspect, :equal)`) one unit of x is as long as one unit of y:

* **Exports and figure panels keep the axis width** (`axis_size`, else the window's *Plot Width*) and take the height
  from the limits as drawn, `width · Δy / Δx`; a height given in `axis_size` is not used then. A 2 × 1 domain at
  `axis_size = (8, 6, :cm)` is exported 8 cm × 4 cm, and `render_figure` lays such a panel out at its true height
  before the page is scaled (the report gives the panel `aspect = "equal"`; its `first_axis_box` has the ratio of
  its `first_axis_limits`). Manual limits (`lims`) set the ratio as well. In a comparison grid whose subplots have
  other limits each keeps the width and its own ratio, the row taking the tallest; the sizes the export reports (the
  status line, `manager.last_export_axes`) and the report's `first_axis_box` are each plot area as drawn, not the
  row's cell.
* **The window fits the plot area into its cell**, so the picture is the same up to its scale; the colourbar keeps
  the cell's height there.
* **Where it applies.** Only 2D plots with linear axes (heatmaps, contours, 2D particles and lines): 1D plots (x
  against the values have no common unit), 3D plots (their box has its own aspect) and log or symlog axes are drawn as
  with `:auto`; the option stays set, and `describe_studio` says why it isn't applied.
  `studio_state().plots[i].aspect` says what is drawn (`:equal` or `:auto`).
* **Stored in the look.** The state file of an export (`UI, axis_general, aspect`; in TOML `aspect = "equal"` under
  `[ui.axis_general]`) and look presets keep it. An export written before the option existed is drawn without it, as
  it was then.

#### 8. Ticks of One's Own
Every axis page (*UI → X Axis (1D)*, …, `:x_axis_1d`, `:y_axis_1d`, `:x_axis_nd`, `:y_axis_nd`, `:z_axis_3d`) takes
two more options:

| Option | Values | Draws |
|:-------|:-------|:------|
| `ticks` | a list of numbers; `[]` (default): automatic | ticks at exactly these values (those inside the limits) |
| `tick_labels` | `Dict(value => "text")`; empty (default): none | the text at the tick of that value (`"∞"`); math in dollar signs (`"\$\\pi/2\$"`) |

The typical use is a value that has no place on the axis, e.g. a Knudsen number ∞ in a sweep over `Kn`: run it at a
finite stand-in value (1000) and relabel its tick. The data is drawn where it is; nothing is broken or stored:

```julia
studio_option!(:x_axis_1d, :log_scale, true)
studio_option!(:x_axis_1d, :ticks, [0.01, 0.1, 1, 10, 1000])
studio_option!(:x_axis_1d, :tick_labels, Dict(1000 => "∞"))
```

* **Use the plain character "∞", not math.** A math label (`raw"$\infty$"`) sits a few pixels higher than the other
  tick labels of the axis (Makie aligns a math text by its own glyph box, plain text by the font's line), and it is
  drawn in the math font. The plain character `"∞"` (and `"−∞"`) lines up with the other ticks and uses their font.
  Keep math for labels that need it (`raw"$\pi/2$"`, fractions, sub- and superscripts).

* **The other ticks keep their labels**: the axis's format (Makie's, the powers of ten of a log axis, `≤` at a log
  floor, the symlog labels, a `tick_format` or `scale_offset`; on 3D axes too). `tick_labels` alone relabels the
  automatic ticks where one meets a value: each value labels its nearest tick if it is equal to it up to round-off
  (within 1e-9 of the value or of the spacing of the ticks around it, but never more than a millionth of that
  spacing, so neighbouring ticks of a wide log or symlog range, or close ticks at a large offset such as times in
  milliseconds, never take each other's texts), every value its own tick; a value exactly between two ticks labels
  neither. `ticks` alone sets the values with the usual labels. Tick values must be finite as 64-bit floats. A log
  axis leaves out ticks that aren't positive; a 3D axis draws those inside its current limits (up to the rounding of
  the limits). Insets take the texts of the main axis where they have that tick and keep their own labels otherwise
  (a log inset Makie's powers of ten; a text for a value the inset has no tick at changes none of its labels).
  `tick_format` is checked when it is set: a format Makie can't label numbers with (`"{"`, or `"{:d}"`, which fails
  on fractional ticks) is refused with a message, and one kept by an older look or state file draws the automatic
  labels. `describe_studio` lists both.
* **In the UI tab** type a list (`[0.01, 1000]`) or a dictionary (`Dict(1000 => "∞")`; for math escape the dollar
  signs as the row shows them, `Dict(1.5708 => "\$\\pi/2\$")`). `[]` and `Dict()` go back to automatic.
* **Stored in the look**, in state CSV and TOML files (`UI, x_axis_1d, ticks` and `tick_labels`; in TOML a list and
  `[value, text]` pairs, with a `[types]` entry when the keys aren't floats, e.g. `Dict(1000 => …)` gives
  `"Dict{Int64, String}"`) and in look presets. An export written before the options existed draws automatic ticks.
