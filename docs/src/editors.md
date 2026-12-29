## Deep Dive: The Editors

The editor tabs (*Methods*, *Shared*, *UI*, *Advanced*) sit at the heart of the interface. They expose the backend's data structures, so you can change solver settings, sweeps and styles without touching the REPL.

### 🎛️ The Editor Pages

The editor shows the **Shared** tab (one page: the shared parameters), the **UI** tab (an **overview** with one
button per page), the **Methods** and **Advanced** tabs (see below) and the pages of the **Files** tab (export
settings, resolution, presets). A page lists every entry as a row: the name, the value and a button. **◀ Back**
returns to the overview; pages with more entries than rows are split into pages that **◀ ▶** turn. Each tab
remembers its page while you switch tabs.

The editor is built from a fixed set of rows and buttons that are bound to the page you open, so pages appear without
rebuilding the window. From code, `PDEStudio.show_editor_page!(:ui, :hud)` opens a page (`show_editor_page!(:ui)` the
overview, `show_editor_page!(:shared)` the shared parameters).

#### Setting Values
Type a new value into a row and press Enter. Input is parsed with the safe literal parser `str2val`: numbers, symbols (`:upwind`), strings, tuples (`(64, 64)`), vectors (`[0.1, 0.2]`, `Float64[0.1, 0.2]`), dictionaries and ranges (`0.1:0.1:0.5`). **Nothing you type is ever evaluated as code.**

*   **Text stays text:** if a parameter currently holds text, whatever you type is stored as text, even if it looks like a number or a name (`1e3`, `Float64`, `sin`). Quotes are optional. `<empty>` stands for the empty string, on every page (also for a display name) and inside vectors and tuples (`String[<empty>, "a"]`).
*   **The row button:** **on / off** toggles a Boolean; **↺** restores the default (like typing `default`, below).
*   **`default`:** typing `default` (or clicking ↺) restores the built-in value of a UI option, the value of the bound configuration for a shared or method parameter (the one *Files → Simulation → Reset* returns to), or the built-in display name of a label.
*   **Invalid input is refused:** text that is no literal (e.g. `[1, 2` or `abc` for a number) is not stored for a parameter that isn't text, and the status line says why. To make a parameter text, quote it (`"abc"`). Colours (`#1f77b4`, `red`) may be typed without quotes. Style values the plot can't be drawn with are refused as well: an invalid colour or colormap, an empty list of `colors`, `markers` or `line_styles`, a `color_range` other than `[]` (automatic) or `[lo, hi]`, fewer than 2 contour `levels`.
    Two details of this check: a parameter whose current value is `nothing` takes input that is no literal as text (there is no type to check it against); and refused input stays in the value box of the Shared, Methods and UI rows, so it can be corrected, while the Advanced page shows the stored value again.
*   **Types matter for the cache:** simulation results are stored under a hash of the parameters, and the hash includes the value's type. `Any[:a, :b]` and `[:a, :b]` (a `Vector{Symbol}`) are different values, so changing one into the other computes the simulation again. Keep the displayed format if you only want to change entries.

### 📂 The Shared Tab

`config.shared`, the parameters every run uses, with the conveniences above (text stays text, ↺ restores the bound
configuration). Everything else of the configuration is edited elsewhere: the methods and their order in the
**Methods** tab, the sweep and the fields (`defaults`, `reference`, `postprocess`, `sources`) in the **Advanced**
tab, the presets in the **Files** tab.
*   **Trigger Behavior:** physics changes alter the data, so any edit here turns `Run Simulation` yellow and locks the plot until you re-run. Edits are only blocked while a simulation is running.

### 🎨 The UI Tab

The look of the renderer and the display names. The overview is fixed and lists every page:
*   **General:** *Axis General* (font sizes and font; *Colorbar Gap*, the space in px between a plot and its colourbar, default 16, measured from the box a 3D plot is fitted into, negative values move the colourbar closer), *HUD*, *Outliers & Extrema*.
*   **Labels:** *Plot* (the title and the axis, colorbar and legend labels of the plot; a label enclosed in dollar
    signs is math, see below), the display names of
    *Components* (`component_1`, …), *Variables* (dimensions and swept parameters) and *Methods*, and *Swept Values*:
    one row per value of every swept parameter (`Cfl = 0.250`, the tuples of a joint sweep); a name typed there
    (`set_value_label!`) replaces `parameter = value` in titles, compared subplots, lines and the slider label.
    The name of a component (`set_label!(:component_2, "momentum")`, or typed into the *Components* page) also
    replaces "Solution" on the colourbar and on the y axis of 1D plots while that component is shown (several
    components only; each subplot of *Compare: component* uses its own name). `set_label!(:Solution, "u")` and an
    explicit *Plot* label (`studio_option!(:labels, :colorbar_label, "density ρ")`, `:y_label`) win over it; a
    component still called `Component i` is unnamed. Data with a single component (a scalar field, e.g. a 1D heat
    equation) has no *Component* choice, so its name isn't used: name the field itself with
    `set_label!(:Solution, "temperature T")` (or the *Variables* page), which labels the y axis, the colourbar and
    the menus.
    *Example:* if your
    solver names a swept parameter `:rho`, the UI shows "Rho"; open *Variables* and type `Density` into the `rho`
    row: every dropdown, legend and slider label now says "Density". Display names are text; `default` restores the
    built-in name. They are stored in exports and look presets.
*   **Axes:** one page per axis variant: *X/Y Axis (1D)* for 1D plots, *X/Y Axis (2D/3D)* for 2D and 3D plots, *Z Axis (3D)*. Each variant keeps its own settings, so switching between a 1D and a 2D plot doesn't lose them. *Label Offset* is the gap between the tick labels and the axis label of a 1D or 2D axis (heatmaps, contours); the 3D plots use *Label Offset 3D* of the 2D/3D pages (the distance of the label from the axis line) and *Label Offset* of the Z axis (defaults 60, 60 and 65 px, room for tick labels like `−0.15` at the default sizes; looks saved before 0.9.5 keep Makie's 40, 40 and 50). Labels moved out further than Makie's distances get that much more margin, so they are not cut off; when the camera turns the z axis to the right of the box, the margin there makes room for the whole z label, clear of the colourbar (the window grows).

**Math labels.** A label of *Labels → Plot* whose whole text is enclosed in dollar signs, e.g. `$\delta$` or
`$T / T_\mathrm{fm}$`, is drawn as LaTeX math (Makie's `LaTeXString`), whether it is typed into the text box, given
to `studio_option!(:labels, :x_label, L"\delta")` or read from an export's state file or a look preset (which store the text
`$\delta$`). Any other text is drawn as it is, also one with dollar signs inside it (`cost in $`). To show a text that
begins and ends with a dollar sign as text, add a space at one end. A `LaTeXString` that mixes text and math
(`L"error $\epsilon$"`) is drawn as math in the window but read back from a CSV as text: write the whole label as
math instead (`L"$\mathrm{error}\ \epsilon$"`). The same rule holds for the names the plot shows by default: a
name given with `set_label!` (a dimension, field, component or method: `set_label!(:x, raw"$\xi$")`) or the label of
an External Series is math in the default axis and colourbar labels and in the legend when it is math as a whole.
Texts the studio composes of such names and more (the titles `$t$ = 0.25`, a transformed label `|$\rho$|`, a legend
entry `$\rho$ (paper)`) are drawn as mixed text and math, but only when nothing can go wrong: every part in dollar
signs must be a name that is math as a whole (given with `set_label!`, `set_value_label!` or an External Series
label), the text around them must not contain the characters TeX reads as commands (`\ { } _ ^ ~`, e.g. a method
`mood_u2`), and the math engine must lay the text out; otherwise the text is drawn as it is, dollar signs included.
The text parts of a mixed text are set in the math font (Computer Modern, not bold in titles), as Makie draws any
`LaTeXString`. The options above keep the whole-text rule: `$5 to $10` typed as a label is text. A name the math
engine can't lay out (`$\frac{1$`) is drawn as text instead of failing the plot.

**Font.** `font` on *Axis General* is the font of all text of the plots: axis and tick labels, title, legend,
colourbar and insets, in the window and in exports. `default` is Makie's TeX Gyre Heros; otherwise give the exact
name of an installed font (`Liberation Serif`, `Noto Sans`; case and spaces don't matter) or the path of a font file
(`.ttf`, `.otf`). Titles use the bold variant (`<name> Bold`) when it is installed. Makie looks for fonts in the
system's font folders (`/usr/share/fonts`, `~/.local/share/fonts`, …) and its own fonts, which is not always what
`fc-list` lists (e.g. TeX Live's fonts). A name that is not installed is refused with a message naming the closest
installed font and the folders it searched, and says to give the path of the font file (`fc-list` prints the paths of
the fonts fontconfig knows), also when a CSV or look preset names it (a warning; the font stays as it was): it is never replaced
by another font. So the font must be installed on the machine that draws and exports the figure; a font file in the
project folder, given by its path, travels with the project. Math labels keep the math font (New Computer Modern).
*   **Plot styles:** one page per plot type with the options that type uses (colours, colormap, line width, markers, levels, …). The options are shared between the plot types that use them (e.g. one colormap for all colormap plots).
*   The pages of the active plot (its plot type and axis variants) are highlighted. The look presets, the export settings and the resolution are in the **Files** tab.
*   **Trigger Behavior:** changes trigger a visual update; options that change the drawn data (e.g. the method index of a comparison) redraw the plot.

### ⚙️ The Methods Tab

The **Methods** tab lists every method of the configuration (numerical methods and analytical references) in the
automatic order: references first, then alphabetical.
*   **active / off** activates or deactivates a method. This changes `config.defaults` (an activated method is
    appended to the drawing order), so the `Run Simulation` lock is set to compute it.
*   **Show: active / disabled / all** filters the list (click to cycle).
*   **Edit ›** opens the parameter overrides of the method (`config.methods[m]`) as an editor page, for inactive
    methods too; **◀ Back** returns to the list.
*   **Order ▲▼** shows the active methods in drawing order (`defaults`: legends, colours and the *Methods*
    comparison follow it), numbered from the top. **▲ / ▼** move a method; the new order is drawn after the next
    *Run Simulation* (cached results are reused). **◀ Method list** returns to the list.
*   The title shows how many methods are active; long lists get ◀ ▶ pages.

### 🧰 The Advanced Tab

The **Advanced** tab edits the `SimulationConfig` directly, bypassing every convenience of the other tabs. Its
overview has four pages: `Shared` (`config.shared`), `Sweep` (`config.varied`), `Config` (the fields `defaults`,
`reference`, `postprocess`, `sources`) and *Methods ›*, the list of every method of `config.methods`, active or not,
on full-width rows (long names fit; long lists get ◀ ▶ pages).
*   **Values are Julia literals with their type**, shown exactly as stored: `20`, `0.5`, `"upwind"` (text is
    quoted, the empty text is `""`; `<empty>` is accepted too), `:symbol`, `Float64[0.2, 0.5]`, `(500,)`, `nothing`. What you type is parsed the same way and stored
    as it is: no text fallback (unquoted text is refused), no single-value sweeps (a sweep must be a vector).
*   **✕ deletes a key** from `shared`, `varied` or a method (the fields of `Config` can't be deleted).
*   **Adding a key:** the row below the entries takes the name, the **type** (`auto` reads the literal as typed;
    `Int`, `Float64`, `Bool`, `String`, `Symbol`, `Tuple` and vectors of `Float64`, `Int`, `Symbol` or `String`
    convert the text, so `[a, b]` with `Vector{Symbol}` gives `[:a, :b]`) and the value.
*   **Methods:** in the method list, **Edit ›** opens a method's parameters (◀ Back returns to the list) and **✕**
    deletes it from the configuration and from the active methods; *Add method* below the list creates an (inactive)
    method without overrides and opens it.
*   Every change sets the `Run Simulation` lock: the configuration changed, so everything is computed again (results
    with unchanged parameters are reused from the cache).

