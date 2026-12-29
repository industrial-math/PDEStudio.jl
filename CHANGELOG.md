# Changelog

All notable changes to PDEStudio.jl are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the package uses [semantic versioning](https://semver.org/); before 1.0, a minor release may break. Changes to the CSV config format and other breaking changes are listed under *Breaking*. PDEStudio builds on [PDEStudioCore.jl](https://github.com/industrial-math/PDEStudioCore.jl), which it reexports. Short notes on what to check before upgrading are in the [release notes](RELEASE_NOTES.md).

## [Unreleased]

## 0.9.9 - 2026-12-29

### Changed

- **Markers in particle spacings tile.** `marker_unit = :spacing` measures the spacing of particles as the median
  nearest-neighbour distance of the drawn particles (the step drawn) instead of PDEStudioCore's `domain.spacing`
  (`(V/N)^(1/DS)` of the box of the positions: a fence-post short for a lattice, 2.5 % for 40 × 40, and far off for a
  cloud that doesn't fill its box); grids keep their node distance. Squares (`:rect`) overlap their neighbours by
  `RECT_OVERLAP` (3 %) of a spacing plus half a figure unit on 2D axes, so size 1 tiles a lattice without seams in PNG
  and PDF (before: thin lines of the background, closed only at about 1.05). On 2D axes the automatic limits include
  the half marker at the border (before: the outer squares were cut in half), and changing `marker_size` in spacings
  redraws the limits. Pictures with markers in spacings change: markers a few per cent larger on a lattice, other
  limits.
- **Default colours legible on white.** The default `colors` of the methods and External Series are
  `[(:black, 0.8), :blue, :teal, :darkgoldenrod, :deeppink, :saddlebrown]` instead of `[(:black, 0.8), :blue, :green,
  :orange, :purple, :yellow]`: `:yellow` (contrast 1.07 : 1 on white) and `:orange` (1.97 : 1) are gone, every colour
  has a contrast of at least 3 : 1 on white, and any two stay apart with simulated red-green and blue-yellow colour
  blindness (CIEDE2000 ≥ 15; the old list: 10 for orange and yellow). Default pictures with three or more curves
  change colour; state files and look presets keep the colours they store (exports write `colors`). The `:darkmode`
  preset is unchanged.
- **Documentation.** `line_styles` and `dashed_lines` (the list is used only with `dashed_lines = true`) and the
  default colours; ticks: use the plain character "∞" in `tick_labels` (a math `$\infty$` sits a few pixels higher than
  the other tick labels; the examples use it); a component's name labels the y axis only for data with several
  components (one component: `set_label!(:Solution, …)`); recipes in *Publication Figures*: aligning the plot areas
  of a row (a shared `[[guide]]` or legends inside the plot), `colorbar_gap` (wide by default on 3D plots), a look
  preset per journal, a figure of tables only (the one-line configuration `create_sim_data(xs, ys, params)`).

### Added

- **Warning for a pixel size kept in spacings.** Switching `marker_unit` to `:spacing` while `marker_size` is above 3
  (the default is 8 pixels) warns in the status line and the log that the markers are now that many spacings wide;
  the size isn't changed (state files draw as stored).
- **External Series in the plotted numbers.** `studio_data(p)` has a new entry `series` (`label => (x, y, errors)`,
  the External Series the subplot draws); `studio_rates(p)` includes their log-log slopes under `Symbol(label)`
  (`Symbol("label (series)")` if a method or line has that key), so `describe_studio` lists them too, and
  `studio_export_data` writes them after the methods under their labels (1D plots). Additive: the method entries are
  unchanged.
- **`describe_studio` notes inactive line styles.** For the 1D line styles it prints "line_styles inactive:
  dashed_lines = false" while `dashed_lines` is off (the `line_styles` list is drawn only with it).
- **`render_figure` refuses panels whose data all lies outside the axis limits.** The view test that clouds had
  (0.9.8) now covers every data plot of a 2D axis: lines, scatter lines, stairs and bands need a segment in the view
  (a segment crossing the view between two points outside it counts), heatmaps, images, surfaces and contours a finite
  cell in it. A panel where only some curves lie outside (a zoom) is drawn as before; whatever can't be read (3D axes
  other than clouds, a value a log scale can't show) counts as shown. A single export (*Export*, `studio_export`) of
  such a plot is still written, with a warning naming the plot and the reason.
- **`reset_plotter!` says what it does.** Its info line was "Plotter state completely cleared!", but it only closes the
  window and keeps the configuration, the look options (axis limits, ...), labels and External Series on purpose. The
  line and the docstring now say so and point to `reset_manager!()`, the full reset; the figure and agent docs say to
  use it between two panels of a script. No change in behaviour.

### Fixed

- **The refusal of an empty panel names the true reason.** A panel whose particles (or other values) all lie outside
  the axis limits was refused with the studio's status line ("only axes: no value that can be drawn; the studio says:
  …"), which said nothing about the cause; it now says "all particles lie outside the axis limits (x: a…b, y: c…d)"
  (or "all values lie …"). Plots without any value that can be drawn keep the old message.
- **`render_figure` draws panels with a zoom inset.** The inset's axis was counted as a plot of its own whose curves
  (copies of its subplot's) were no data, so every panel with an inset was refused ("nothing is plotted in plot 2 of
  2"). Insets are now left out of the check.

## 0.9.8 - 2026-12-28

### Added

- **Equal aspect of 2D plots.** The look option `axis_general.aspect` (`:auto`, the default, or `:equal`; a row with
  a **›** button on *UI → Axis General*, `studio_option!(:axis_general, :aspect, :equal)`) draws one unit of x as long
  as one unit of y in heatmaps, contours and 2D particle plots. Exports and `render_figure` panels keep the axis
  width (`axis_size`, else the window's Plot Width) and take the height from the drawn limits (a height in
  `axis_size` is not used then); in a comparison grid with other limits per subplot each keeps its own ratio. The
  window fits the plot area into its cell. 1D and 3D plots and log or symlog axes are drawn as with `:auto`
  (`describe_studio` says why). `studio_state().plots[i].aspect` reports what is drawn, the render report gives such a
  panel `aspect = "equal"` (additive). The option is stored in state files and looks (additive key); an export written
  before it is drawn without it.
- **Ticks of one's own.** Every axis scope (`x_axis_1d`, `y_axis_1d`, `x_axis_nd`, `y_axis_nd`, `z_axis_3d`) takes
  `ticks` (tick values, `[]`: automatic) and `tick_labels` (`Dict(value => "text")`, math in dollar signs), as rows of
  the axis pages and through `studio_option!`. The other ticks keep the axis's labels (log, floor, symlog, a tick format),
  so a value with no place on the axis, such as Kn = ∞ run at a finite stand-in value, gets its own label
  (`Dict(1000 => "∞")`) while the data is drawn where it is. Insets take the texts; `describe_studio` lists them. Both
  are stored in state files and looks (additive keys; TOML writes `tick_labels` as `[value, text]` pairs, `[]` when
  empty, and adds a `[types]` entry for dictionaries with integer keys);
  an export written before them draws automatic ticks.
- **Particle and table styles in `render_figure`.** Figure panels may now be drawn in the 1D scatter (`:scatter_1d`),
  2D scatter (`:scatter_2d`, also with markers in particle spacings or categorical colours) and scatter lines
  (`:scatter_lines`: particles, or a table of points, joined by lines) styles, exactly as the studio's export draws
  them (byte for byte alone, frozen, read-only store; tested like the line and heatmap panels). A cloud coloured by
  its values carries the colour map: its panel reports `color_range`, and clouds with the same quantity, range and
  map can share a colourbar (`[[guide]] kind = "colorbar"`); a categorical legend is still not shared. A cloud whose
  particles show no value (no particle, or every value missing) fails like a plot with only axes. The render report
  records per panel `rasterize` (the export's resolution factor of rasterised plots in the PDF and SVG, 0 for vectors)
  and, when it is on, `raster_dpi`, the resolution of those images on the page (additive keys). 3D clouds and the
  other styles are still refused. A cloud whose markers have size 0, whose colours are all transparent (also
  through the colour map) or whose particles all lie outside the axis limits (a marker crossing the edge counts) fails
  the same way, and a panel whose CSV asks for a particle style the data doesn't offer
  (`:particles_3d` for 2D particles) fails instead of falling back to another style.
- **A store per figure panel.** `[[panel]] save_path = "…"` in a figure manifest takes that panel's runs from its own
  store instead of `render_figure`'s `save_path`, relative to the manifest's folder like `csv` (absolute paths, a
  missing folder and a folder without `data/` are refused when the manifest is read). A figure can so combine runs of
  several stores, one store per panel. The render report records each panel's `store` (and `save_path_in_manifest`);
  with `digests = true` the run files of such a panel are fingerprinted relative to the manifest's folder (`base =
  "manifest"`), so `verify_figure` finds them in a moved tree. Such reports have `report_version = 4` (older PDEStudio
  versions refuse them as newer); reports of figures without the key are unchanged (version 3). `render_figure`'s
  `save_path` needn't be a store when every panel has its own. Verification looks up such a panel's run files where
  its `save_path` leads from the manifest's folder now (a recorded path that now leads elsewhere is drift), and a
  version 4 report must agree with the manifest's stores: each panel's `store` recorded, a `save_path` of the manifest
  only where the report has `save_path_in_manifest` (the same folder), each run file once, and its copies the same
  (`render.store` and `digests.store`, `render.manifest` and the manifest folder, each run file's `sha256` and `bytes`
  with its digest entry). A `save_path` holding a NUL character, or one going up (`..`) through a link to another
  folder than the path says, is refused with the manifest's other problems; verification judges the link on the
  path as the manifest spells it. Stores given with a trailing separator (also Windows' `\`) are recorded without it.

### Changed

- **Composed texts with math names are drawn as mixed text and math** (maintainer decision 8). Titles
  (`$t$ = 0.25`), default axis and colourbar labels (`|$\rho$|` of a transform) and legend entries (`$\rho$ (paper)`)
  that the studio composes of names that are math as a whole (`set_label!`, `set_value_label!`, External Series
  labels) were drawn with their dollar signs. They are drawn as a `LaTeXString` now, only when that is safe: every
  part in dollar signs is such a name, the text around them has no `\ { } _ ^ ~` (TeX would read them as commands,
  e.g. `mood_u2`), no escaped `\$` and no line break, and the math engine lays the text out; otherwise the text is
  drawn as before. The text parts are set in the math font. The `labels` options keep the whole-text rule.

### Fixed

- **Figure panels stay bound to their store and read-only for the whole load.** A panel's blueprint could point the
  save path at another folder (`set_save_path!`) while it was loaded: the panel showed runs of that folder, and the
  report fingerprinted the files of the same name in the panel's store. Such a panel now fails, naming both folders,
  and the run files a panel resolved are checked to lie in its store before the report, the digests and the checks
  after drawing use them. A blueprint that called `set_compute!(true)` or `enable_cache!(true)` let the render compute
  missing runs or append conversions to run files; both stay off now for the whole load (a dry run, no conversion
  cached), and the caller's settings come back afterwards as before.
- **Figure pages refuse panels whose texts overlap.** Panels brought closer (a colourbar collapsed with `collapse =
  true`, a small `colgap`) could draw a long tick label of one panel over the first tick label of the next; the page
  passed because both lay inside it. Texts (tick labels, titles, also rotated y labels) of two panels whose glyphs
  touch now fail the render with a `colgap` or `rowgap` that separates them; the check measures the glyphs' ink, so
  a label padded with spaces or boxes overlapping only in the font's line height pass.
- **A digested figure reads only the stores its panels use.** `render_figure(...; digests = true)` took the time
  stamps of every run file of its `save_path` even when every panel has a store of its own, so an unreadable unused
  store failed the render; it now reads each store the panels use once. A run file listed under two bases (a panel's
  own store that is also the render's store) is read once before and once after drawing; the documentation names this
  exception to "one entry per file".
- **A whole-math label the math engine can't lay out no longer fails the plot.** A name given with `set_label!` or an
  External Series label such as `$\frac{1$` is drawn as text instead.
- **External Series in the order added.** Legend entries, colours and markers of the External Series followed the
  alphabetical order of their labels, since the series were kept in a dictionary. They follow the order added now
  (`studio_add_series!`, Load, a drop; the same label again keeps its place), kept in the new look key
  `series_order` of the UI scope `series` (a list of labels, editable on the page *UI → External Series*, written to
  state CSV and TOML files). Series it doesn't list follow alphabetically: a look or state file written before it has
  no `series_order` and draws its series alphabetically, as before. Sessions that add series in another order than
  the alphabetical one get other colours and legend orders than before.
- **Tick labels of one's own land on their own ticks.** `tick_labels` with several values set only the first one
  (`Dict(1 => "first", 2 => "second", 3 => "third")` drew `first, 2, 3`), and in a wide log or symlog range a value
  could label a neighbouring tick (a text for 0 on `-1e-6`, one for 0.1 on 0.01), since the tolerance grew with the
  largest tick. Each value now goes to its nearest tick, found by a sorted search (10,000 ticks and texts take a few
  milliseconds), within round-off of the value and of the tick spacing but at most a millionth of the spacing: close
  ticks at a large offset (`1e12 + 15` between `1e12 + 10` and `1e12 + 20`, times in milliseconds) don't take a text
  of a value between them, a value exactly between two ticks labels neither, and ticks such as `[-1e308, 1e308]`
  don't overflow the spacing.
- **3D axes draw only the ticks of one's own inside their limits** (also after the limits change, and up to the
  rounding of the limits only, also at a large offset); before, ticks outside the box were drawn beyond it. The `tick_format` and `scale_offset` of the axis scopes now apply to 3D axes
  as well (before, 3D axes always drew Makie's own labels, also with `tick_labels`).
- **A text of one tick no longer changes the other labels of a log inset** (they were written as decimals such as
  `0.31622777`); the inset keeps its own log labels (Makie's powers of ten) and only the ticks the texts name change.
  A text for a value the inset has no tick at leaves its labels as they are, and a `tick_format` of the main axis
  doesn't reach the inset, with or without texts (before this fix round's follow-up the inset took the main axis's
  format while it had texts).
- **An invalid `tick_format` is refused** (`studio_option!`, the UI tab, state files and looks): a format Makie can't
  label numbers with, such as `"{"` or `"{:d}"`, failed every drawing of a 2D axis and, since 3D axes take the format,
  of a 3D axis too. A state or look file that holds one draws the automatic labels (reading a state file warns).
- **Tick values are checked as the axis draws them**: a finite number beyond Float64 (`big"1e500"`) is refused like
  `Inf` instead of drawing a tick at infinity.
- **Equal-aspect export sizes**: with `axis_general.aspect = :equal` in a comparison grid, `last_export_axes`, the
  axis size in the status line and the render report's `first_axis_box` gave the size of the row's cell (as high as
  the tallest plot) for every plot; they give the plot area as drawn now. Plots without an aspect are as before.
- **An explicit `LaTeXString` the math engine can't lay out** (`studio_option!(:labels, :title, L"…")` with a malformed
  formula) is drawn as text instead of failing the redraw, as a plain text already was.
- **Grids at their own points, also for runs over other axes than the configuration's** (a method on `r` next to one
  on `x`): a resolution set with `set_resolution!` is used exactly and the warning about uneven points resampled
  appears, as for the other runs. The time axis comes from the run itself, so static x–y data next to a template whose
  y is time keeps its own points instead of growing to the display resolution. A cold load of a grid that shows fewer
  snapshots than it stores reads its stored data once for the warning and the picked snapshots (it read it up to
  three times); a static grid, or one whose stored snapshots are all shown, still reads it once for the warning and
  once more through PDEStudioCore's conversion (which keeps its conversion cache).

## 0.9.7 - 2026-12-27

### Fixed

- **Legends above or below the plots wrap instead of running off the figure.** A detached legend at the top or bottom
  was one row of entries whose cell (the plots' columns) doesn't make room for it, so a long legend (long series
  labels, a narrow axis as in the `:publication` preset) was cut off on both sides in the window and the export. It
  is wrapped into the fewest rows that fit the plots' width, once the figure is sized and whenever the plot width
  changes; one too wide even with one entry per row widens the figure on the side where it reaches past the axis
  labels. The axes keep their size, and a legend that fits in one row is drawn as before. Figure pages are
  unchanged (their shared legends wrap as before, through the same helper).

### Changed

- **Markers in particle spacings: size 1 is the marker's drawn extent.** With `marker_unit = :spacing`, `marker_size`
  was passed to Makie as `size · spacing`, but Makie draws `:circle` only 0.705 of `markersize` across (`:rect` 0.63),
  so circles of size 1 covered about half of a lattice. The size is now divided by the width of the marker's own
  bounding box (every built-in marker; a character marker is drawn as given): at `1` a circle is one spacing in
  diameter and squares tile the lattice, as the docs say. Pictures made with `:spacing` since 0.9.5 get markers
  1/0.705 ≈ 1.42 times larger (circles); set `marker_size` to about 0.7 for the old picture. Pixel markers are unchanged.
### Changed

- **Grid data at its own points.** The display resolution of a space axis (100 by default) is now a limit unless it
  was set: grid data with at most that many points on the axis is drawn at its own points instead of being
  interpolated onto 100 even points, so a table on an uneven axis keeps its points and bends, and a coarse field shows
  its cells (heatmaps of such data change; 1D curves of coarse data change where the interpolation cut corners; the
  run files are not touched). Finer grids are still resampled to even points; if their stored points are uneven, one
  warning per load names the axes and the fix. A resolution set with `set_resolution!` or on the *Resolution* page
  (which says "data, at most" for a limit) is used exactly, also above the stored points; ↺ makes it a limit again.
  State files record the set resolutions in the new row `Config, Dimensions, resolution_set` (additive); a file
  without it, i.e. every file written before, uses all its `Resolution_Base` rows exactly and draws as before.
### Fixed

- **Names that are math as a whole are drawn as math.** A name given with `set_label!` (a dimension, field, component
  or method, e.g. `set_label!(:x, raw"$\xi$")`) or an External Series label whose whole text is enclosed in dollar
  signs was drawn with its dollar signs in the default axis and colourbar labels and in the legend; only the `labels`
  options were drawn as math. They follow the same rule now (`_math_label`). Texts composed of a name and more
  (`$\rho$ (Euler)`, titles `name = value`) stay text, and so do texts with dollar signs inside (`cost in $`).
- **The message for a font that isn't found says where it was searched.** `axis_general.font` with a name Makie
  doesn't find now names the folders searched (the system's font folders and Makie's own fonts) and says that a font
  other programs find through fontconfig (e.g. TeX Live's) can be elsewhere: give the path of its file (`fc-list`
  prints it).
- **Opening stored runs from a list of any type.** `launch_plotter(files)` and `set_sim_config!(files)` took only a
  `Vector` of strings, so `launch_plotter(filter(!isnothing, s.files))` of a `run_all_simulations` result (a
  `Vector{Union{Nothing, String}}`, which `filter` keeps) threw a `MethodError`. Any vector of paths is taken now; a
  `nothing` entry (a run that isn't stored) is refused with an `ArgumentError` that says to leave it out or compute it.
- **External Series in a studio without data.** `studio_add_series!` in a studio with no configuration bound said "a
  3D plot has no plane for the series" (with a 1D style chosen); it now says that no data is plotted yet and to bind a
  configuration first.
- **The `:publication` preset no longer moves the labels of 3D axes onto their tick labels.** It set the label offset
  5 for every axis scope, `:z_axis_3d` and the 3D offsets `label_offset_3d` included, so in 3D plots the axis labels
  overlapped the tick labels. It sets the 2D axes only now (offset 5, padding 0, as before); 3D axes keep their
  default offsets. `:compact3d` still pulls the 3D labels in.
### Added

- **Shared guides: `collapse = true` gives the hidden guides' space back.** An optional key of a `[[guide]]` table
  of a figure manifest: the members' own legends or colourbars are taken out of their panels' layouts, and a row or
  column they had to themselves (a detached legend's, a colourbar's) is removed with its gap, so no empty band is left
  above, below or beside the plot areas. Plot areas keep their size and limits but move. The default (`false`, or no
  key) keeps the space as before; the render report's guide entry gets `collapse = true` and no `removed_boxes`.

### Fixed

- **Text cut at the page edge in `render_figure`.** With the manifest's default `margin = 0`, the half of the last x
  tick label that overhangs the plot area (Makie's layout doesn't count it), or the glyphs of an outer axis label,
  reached over the page's edge and were cut ("45" drawn as "4"). Text over an edge now widens the page margin on that
  side by as much; the page keeps its width and the panels are scaled to fit, and the report's operations list it.
  Pages whose texts lie inside the page are unchanged; most pages with `margin = 0` change slightly (a few points of
  margin, a slightly smaller page scale).

- **Shared guides of panels with a font file.** A `[[guide]]` of panels whose font is given by a file
  (`axis_general.font` = a path) was always refused ("disagree in glyph of entry 1"): the file is read again for each
  panel and a loaded font (`FTFont`) only equalled itself. Fonts are now compared by family, style and the SHA-256 of
  the file's bytes (a copy of the file elsewhere agrees). A refusal of legends that differ in a glyph names the
  element and attribute (e.g. "attribute `labelfont` of its LineElement") with both values, fonts with their files,
  instead of both glyphs cut after 100 characters.

## 0.9.6 - 2026-12-26

### Added

- **Publication figures: `render_figure` and figure manifests.** A small TOML file (`<name>.figure.toml`, version 1)
  lists panels, each an exported state CSV of the studio, with their cells (row, column, spans) and tags, and owns only
  the page: width and unit (cm, mm, in, pt), gaps, margins, background, PNG resolution and the tags' text style.
  `render_figure(path; out, save_path, formats)` draws every panel as the export draws it, in a headless studio of its
  own, read-only (nothing computed, the panels write nothing into the store), scales the whole page uniformly to its
  exact width (PNG in whole pixels, PDF page in whole points) and writes the images and a render report
  (`<out>.render.toml`: resolved CSVs, blueprints, run files with sizes, warnings, page scale and sizes, versions of the
  loaded modules). Manifests with unknown keys (plot settings belong in the panel CSVs), overlapping cells, look-only
  CSVs and similar mistakes are refused; a failing panel (runs missing from the store, an unsupported plot style) names
  its id and leaves earlier output untouched. New docs page *Publication Figures*. TOML (a standard library) is a new
  dependency.
- **Figure manifests: a minimum page scale, tags in the cell's corner.** The optional `[figure]` key `min_scale` (a
  number in (0, 1]) makes a page whose uniform scale falls below it fail ("page scale X is below min_scale Y: widen
  the page or shrink the panels' window size", with a repair hint) instead of rendering shrunken text; the report
  records it. Without the key a scale below 0.5 is only warned about, as before. Page tags sit at the cell's outer
  top-left corner, over the y labels and beside the title, instead of in a row above the plot area: the corner grows
  where a tag needs more room than the labels and titles, so a tag never covers them, and the plot areas of a row stay
  aligned whether all, some or no cells have tags. The report gives each tag's box (`tag_box`).
- **Figure manifests: shared legends and colourbars (`[[guide]]`).** An optional `[[guide]]` table (`id`, `kind =
  "legend"` or `"colorbar"`, `members` = panel ids, and `edge = "right" | "left" | "top" | "bottom"` or a cell
  `row`/`col`) draws one legend or colourbar for several panels: a copy of the first member's, at that edge (spanning
  the members' rows or columns) or cell; the members' own guides are hidden and their space in the panel kept, so
  every panel is laid out as before and its plot area keeps its size. Allowed only if the members' guides agree as
  drawn: legends in their entries (the methods and series they stand for), title, labels and glyphs; colourbars in
  the shown field and component, colour range, colour map, norm, clipping, label and every other drawing attribute,
  each panel with one subplot (no comparison grid) and no categories. A guide that can't be shared fails the render
  before anything is written, naming the guide, the panels and the property that disagrees, with a repair hint; it is
  never silently unshared, and nothing about the panels' ranges, colours or scales changes. Without `[[guide]]` the
  page is drawn exactly as before. The render report lists each shared guide (members, source panel, hidden guides,
  placement and boxes), and every panel's first axis limits and colour range.
- **Publication figures: digests, verification, batches.** `render_figure(...; digests = true)` records in the report
  the SHA-256 and size of the figure's input files (manifest, panel CSVs, the blueprint bundles' files and the run files
  the panels resolved; one entry per file, paths relative to the manifest's folder or the store; not the drawing code,
  installed fonts or files a blueprint reads by other means), described as file-change fingerprints (a CSV exported
  again or a run file with a cached conversion differs too); the inputs are read again after drawing and a change seen
  between the reads fails the render (a change reverted in between can't be seen). `verify_figure(path; report,
  save_path)` checks a manifest against such a report without rendering and returns a `FigureVerification` listing each
  differing file with its expected and observed fingerprint (a moved tree is compared by content); `render_figure(...;
  verify = report)` (or `verify = true`) fails on drift before drawing. `render_figures(folder_or_paths; ...,
  only_stale)` renders several manifests one after the other, keeps going after a failure and prints and returns a
  summary (`outcome` 1 if any failed); `only_stale = true` skips manifests whose report lists the requested outputs with
  the size and SHA-256 they have now and whose inputs verify. Reports carry `report_version = 3` (each image with its
  format, name, size and SHA-256; font files named by `axis_general.font` fingerprinted with role `font`). SHA (a
  standard library) is a new dependency.
- **Publication figures: safe publishing and checked reports.** A folder, symbolic link, special file or input file
  at an output name (and an output folder that is a file) is refused before drawing and again before publishing;
  files are renamed into place (never removed recursively) and a failing move puts back the files already moved. The
  default output name removes only `.figure.toml` (`fig.png.figure.toml` gives `fig.png.png`; non-ASCII names work;
  an empty name is refused), and `render_figures` fails manifests whose outputs collide before writing anything. The
  manifest is read once (the bytes drawn are the bytes fingerprinted) and a verification report once; reports are
  checked before any file they name is opened (whole-number `report_version`, roles, bases, path syntax, no
  duplicates, complete coverage of the panels' files, the manifest's panels), a malformed one is an `ArgumentError`.
  Run files replaced during a render are also found by their inode. Manifests: `version = true` is refused, rows,
  columns and spans are 1 to 100, errors list the first 20 problems, the page width is 1 to 14400 pt and `dpi` 10 to
  10000, and a page whose PNG or page size can't be written fails before an image is.
- **Publication figures: correctness gates and state isolation.** A panel shows what its CSV chose or fails: a field,
  component, axis, comparison or line target the data doesn't offer (an unregistered statistic, a field that is gone)
  is an error naming the choice instead of the menu's next entry, and a CSV that shows `:reference_error` gets
  `set_error_field!` for its own load. A stored run that is gone, a run file that can't be read and a run file that
  vanishes after drawing fail the panel (never a run left out of the figure); the report lists the run files of the
  panel's actual run. A verified render also requires the input files it used to be exactly the report's. A plot
  showing only axes (all values NaN, a missing axis choice, a comparison subplot without data) and an error logged
  while a panel is drawn fail it; so does a page whose margins, gaps or tags leave no room for the panels (it raised
  `InexactError` or rendered at a scale near 0 before). Each panel starts from the caller's window settings (mode,
  dimensions, parameter sliders), and PDEStudioCore's target module, statistic registry, conversion cache, the error
  field, computing and the confirmed blueprints are put back after every panel and at the end, also after an error or
  an `InterruptException` (which now reaches the caller, also from a drawing step or a blueprint); the look presets
  after a render are those of the caller's save path.
- **Publication figures: shared legends and tags fit the page.** A shared legend at an edge of the page that is
  longer than the columns (or rows) it spans is wrapped into more rows (or columns) of entries, instead of running
  off both page edges and losing entries; one that doesn't fit even with one entry per row fails the render before
  anything is written. A tag that a title wider than its plot area reaches is lifted above the title instead of being
  drawn on it; a tag still lying on text fails the render. Both are listed in the report's operations. The docs page
  now states the trust scope (the whole input tree, store and reports; reports hold absolute paths), what the
  digests cover, the SVG's size in CSS pixels, the identity of External Series in shared legends (their label), and
  a release script that verifies the kept reports before rebuilding.

- **Publication figures: comparisons, references and reports checked further.** A compared field list shows the
  fields the CSV names (u − u_ref included: each panel gets `set_error_field!` from its CSV, on where it shows or
  compares the field, off otherwise, whatever the session has) or the panel fails, also for an entry of *Compare
  Values* that matches nothing. Exports record what a comparison resolved to (`Metadata, General, compare_resolved`,
  and the setting `error_field`: new rows, ignored by a load), so `all` fields must be the same again; reports record
  each panel's comparison (`compare_target`, `compare`) and a verified render must show it. A reference solution that
  can't be evaluated fails the panel, and an interrupt while it is evaluated (or a legend or colourbar is built) stops
  the render instead of being logged. A reference slope no longer counts as data of a panel whose curves are all NaN.
  A font file a panel names that is gone fails the panel (it was drawn from the session's cache before), and font
  files are fingerprinted before their panel is drawn. When putting back the previous files after a failed move fails
  as well, they are kept in the temporary folder and named in the error (they were deleted and the error claimed
  success); only files the render installed are removed. Reports are checked for consistent roles, panels and repeated
  digests, at least one run file per panel, `render.digests = true`, no version 1 with digests and a version 3 report
  with outputs, and the manifest's entry first; a panel CSV given through `..` in the manifest verifies. A batch with
  an output folder that can't be read fails that manifest only. The statistic registry is restored with its values
  (a list changed in place leaked before). A shared legend that still doesn't fit after the last fitting step fails.
- **State files as TOML.** Exports, look presets and simulation presets can be TOML files (`.toml`): a `[meta]` table
  (`format = "pdestudio-state"`, `version = 1`) and one table per category and scope (`[metadata.General]`,
  `[provenance.git.<repo>]`, `[provenance.julia.<scope>]`, `[scene.Layout]`, `[ui.y_axis_1d]`, `[simulation.Shared]`,
  `[config.Dimensions]`, …) with the parameters as keys and TOML's own values. Where TOML's type isn't the Julia type,
  the option's default gives it (`color_map = "viridis"` is a Symbol), else a `[types.<table>.<scope>]` table under the
  same key (`cfl = "Float32"`, `limiter = "Symbol"`, `stencil = "Tuple{Int64, Float64}"`; dictionaries with keys that
  aren't text as `[key, value]` pairs); labels and other text rows are always strings; values without a TOML form are
  their literal (`{ julia = "1//2" }`, also a dictionary of the one key `julia`). Hand edits are checked strictly: a
  `[types]` entry without its value or that isn't a type name, an unknown type name, a value that doesn't fit its type,
  a non-Boolean value of an option whose default is a Bool, the same row in two tables spelled differently and a key
  twice in `[key, value]` pairs are errors naming table and key. Both formats are read through the same entry points (`set_sim_config!`, *Load*, drag and
  drop, *Browse…*, browser uploads, `set_plot_preset!`, `set_sim_preset!`, the preset editor, figure-manifest panels),
  and load exactly alike: the studio checks every value it writes, with the types of its elements. Exports and the
  preset editor write values with the types the CSV cell would lose (`Float32` options, `UInt64` parameters). The
  preset lists show presets of both formats, described by the file that applying the preset reads.
  New `convert_state_file(src; dest, force)` converts a state file between CSV and TOML; it reads the new file back
  first and refuses (naming the row, writing nothing) a missing or extra row or a value that would read back
  differently, also in the type of an element. No state writer replaces a folder, a link or a TOML file that isn't a
  state file, or writes a file named `<name>.figure.toml` (an export of such a name is refused before it writes
  anything); the converter replaces an existing file only with `force = true`. A figure
  manifest given to the studio (*Load*, a drop) is refused with a message that points to `render_figure`. Docs:
  *File Operations*, section *State files: TOML and CSV*.

### Changed

- **New state files are TOML by default.** The state file of an export (`profile.png` + `profile.toml`), and new look
  and simulation presets (`Presets/<name>.toml`) are written as TOML; `PDEStudio.DEFAULT_STATE_FORMAT[] = :csv`
  writes CSV as before. A preset that exists as a CSV stays a CSV when saved again; a name without extension
  (`set_sim_config!("profile")`, *Load*) finds `<name>.toml` or `<name>.csv`, the default format first. Every CSV file
  written before loads unchanged. Data tables stay CSV (`table.csv` still exports the plotted numbers to
  `table_data.csv`). `save_params_to_csv` and `save_preset_to_csv` take a `format` keyword. The figure manifest's
  `csv` key accepts state TOML files. The browser's file picker and the system file dialogs offer `.toml` files.

### Fixed

- `launch_plotter(config)` (also with a function or run files) no longer fails with "the sources of a loaded export
  are the files of its blueprint ..." after an export with its own sources (a blueprint export) was loaded: the new
  configuration runs on its own sources instead of being checked against the loaded export's blueprint, which is
  dropped when the new configuration is bound. A launch that fails leaves the loaded export and its blueprint bound.

## 0.9.5 - 2026-12-25

### Added

- **Component names on the colourbar and the y label:** a name given with `set_label!(:component_i, name)` (or on the
  *Labels* → *Components* page) replaces "Solution" on the colourbar and on the y axis of 1D plots while that
  component is shown, in each subplot of *Compare: component* as well. `set_label!(:Solution, …)` and explicit
  `colorbar_label` / `y_label` options still win; saved looks and state CSV files load unchanged.
- **Display transforms of 1D curves:** `studio_option!(:y_axis_1d, :transform, kind)` and *UI → Y Axis (1D) →
  transform* (the button › steps through them) draw the curves of 1D grid plots as `:abs`, `:change` (`u − u₀`),
  `:relative_change` (`u / u₀ − 1`), `:abs_relative_change` (e.g. the drift of a conserved mass), `:diff`
  (`u[i] − u[i−1]`) or `:ratio_to` a method (`transform_reference`). Limits, log axes (zeros left out), legend, insets,
  `studio_data`, `studio_rates` and `studio_export_data` use the transformed values; the y label, `describe_studio` and
  `studio_state().transform` name the transform. Nothing is written into the data: the transform is a look option,
  stored in the state CSV (`UI, y_axis_1d, transform` and `transform_reference`, new optional keys) and in look
  presets, so an export loaded again draws the same figure. Exports written before load unchanged (untransformed).
- **Log axes with zeros: floor and symlog scale.** The axes of 1D plots take `log_floor` (on a log axis the values at
  or below the floor are drawn at it, e.g. an exactly conserved mass drift, marked by a dotted line and a tick label
  `≤ floor`; `studio_rates` and the export's slopes leave those points out) and `symlog` with `linthresh` (a scale linear
  for `|v| ≤ linthresh`, automatic by default, and logarithmic beyond, with ticks at 0 and the decades; `symlog` and
  `log_scale` switch each other off). Set with `studio_option!(:y_axis_1d, :log_floor, 1e-16)` /
  `studio_option!(:y_axis_1d, :symlog, true)` or on *UI → X/Y Axis (1D)*; they work with display transforms, External
  Series, insets, manual and reversed limits, zoom and pan. `studio_state().plots[i].scales` and `describe_studio`
  report the scale, linear range and floor. Stored in the state CSV and looks (`UI, x_axis_1d / y_axis_1d, log_floor`,
  `symlog`, `linthresh`, new optional keys); exports and looks written before load unchanged.
- **Why a registered statistic is not offered:** `describe_studio`, `studio_controls` and the error of
  `studio_set!(:u_axis => :mass_error)` say that statistics comparing with a reference (`mass_error`, `relative_mass`,
  the errors) need a configuration with a reference, and that statistics of the data alone are computed by a run.
- **Particle pictures** (options of the 2D and 3D scatter styles in `plot_style`, on the style's page of the UI tab and
  saved with the look; a look written before them loads with their defaults):
  - `marker_unit = :spacing` draws `marker_size` in units of the particle spacing of the drawn run (`domain.spacing`)
    in data space, so a cloud covers the same part of the plot at every export size (`:px`, pixels, stays the default).
  - `categorical = true` gives each distinct value of the shown field (e.g. `tags`) its own colour and a legend entry,
    named by `set_value_label!(field, value => name)`, in place of the colorbar; at most `MAX_CATEGORIES` (20) values,
    more are drawn with the colormap and `studio_option!` refuses the option. `studio_categories(plot)` lists them.
  - The clip of 3D particle plots: `studio_clip!(axis, value; side = :below | :above, thickness)` draws the particles
    on one side of a plane or within a slab, `studio_clear_clip!()` removes it (options `clip_axis`, `clip_value`,
    `clip_side`, `clip_thickness`). The axis box keeps the extent of all particles; `studio_data` returns the particles
    drawn. `describe_studio` names the categories and the clip.
- **Colourbar gap:** the option `axis_general.colorbar_gap` (UI tab *Axis General*, `studio_option!`, stored in the
  state CSV) sets the space between a plot and its colourbar in px (default 16; negative values move the colourbar
  closer). For 3D plots it is measured from the box the axis is fitted into: Makie's empty 30 px label margin on the
  right is no longer added, so the colourbar of a 3D plot sits 30 px closer by default.

### Changed

- **3D axis labels clear the tick labels:** the default distances of the 3D axis labels are 60 px for x and y
  (`label_offset_3d` of `x_axis_nd`, `y_axis_nd`, was 40) and 65 px for z (`z_axis_3d.label_offset`, was 50); with
  the old ones the x and y labels lay on tick labels like `−0.1`. Looks saved before keep their distances.
- **External Series: a look and error bars per series, CSV columns by name.** `studio_add_series!` takes `style`
  (`:lines`, `:markers`, `:markers_lines`), `marker`, `marker_size`, `line_style`, `line_width` and `errors` (a
  vector for `y ± e`, or `(down, up)`), and reads a CSV table with `studio_add_series!([label,] path; x = :t,
  y = :CD_cv, errors = :err | (:lo, :hi), group = :case)` (one series per group value). Legend entries follow the
  look (markers only: a marker). On a log axis the points it can't show are left out, with their error bars. In the
  window the page *UI → External Series* has the same: the new rows `series_styles`, `series_errors`, and `csv_x`,
  `csv_y`, `csv_errors`, `csv_group`, the columns **Load** or a drop reads from a CSV with a header. All of it is
  saved in the look (new keys of the UI scope `series`; files written before load unchanged), so an exported state
  CSV dropped into the studio draws the series again, error bars included.
- **Font of the plots:** the look option `axis_general.font` (`"default"`, the exact name of an installed font such as
  `"Liberation Serif"`, or the path of a font file) sets the font of all text of the plots (labels, ticks, title,
  legend, colourbar, insets) in the window and in exports, and is stored in exports and look presets. A font that is
  not installed is refused with a message naming the closest one, also from a CSV (a warning); it is never replaced
  by another font.
- **Axis size in cm for exports:** the export option `axis_size` and `studio_export(name; axis_size = (8.5, 6.0, :cm))`
  draw each axis (the plot area) of the export at a physical size (`:cm`, `:mm`, `:in`, `:pt`, `:px`; `(width, unit)`
  keeps the window's ratio). The units are documented: 1 unit = 1/96 inch, 0.75 pt in PDF/SVG/EPS, `dpi / 96` pixels
  in PNG/JPEG. *Plot Width* and *Plot Height* of the window are unchanged.
- **Open stored runs** (needs the PDEStudioCore release with `config_from_files`, after 0.12.3):
  `launch_plotter(files; labels, style)` and `set_sim_config!(files; labels)` bind one configuration built from run
  files of the store, one method per file (`labels`, default `run_1`, `run_2`, …), with computing off while they are
  shown (nothing is written into the run files; the compute setting from before comes back with the next
  configuration). In the window: **Load** of `.jld2` files (paths or names in the store, several separated by `;`),
  *Browse…*, drag and drop, and browser uploads of runs the store holds. Files outside the data folder of the save path
  are refused with PDEStudioCore's remedy in the status line, never copied. `set_sim_config!("x.jld2")` opens one run.
  Exports of such a studio record the files and labels (new rows `Metadata, General, opened_files` and
  `opened_labels`): the CSV, alone or dropped together with the run files, rebuilds the configuration from the files
  in the store with the exported view. `studio_state()` has the field `opened_files`, `describe_studio` lists them.
  With an older PDEStudioCore PDEStudio still loads, and these functions say that a newer one is needed.

### Fixed

- A line width of 0 together with a dashed line style no longer breaks the drawing (the export lost the series, the
  legend texts and the axis frame): an External Series of width 0 draws its markers only, whatever its line style,
  and has no line in the legend; dashed method lines of width 0 are drawn solid (invisible), also when the width is
  changed live.
- **3D axis labels are no longer cut off or drawn over the colourbar:** labels moved further out than Makie's
  distances get that much more margin outside the plot area, on the side where they are (x and y below the box, or
  above for a camera from below; z on the left); when the camera turns the z axis to the right of the box, the margin
  there holds the whole z label and the window grows, so the label no longer runs into the colourbar.
- **LaTeX labels through the CSV:** a label of *Labels → Plot* enclosed in dollar signs (`$\delta$`, as an export CSV or
  look preset stores `L"\delta"`, or typed into the text box) is drawn as math; after loading a CSV it was drawn as
  text with its dollar signs. Labels with dollar signs inside a text stay text.

## 0.9.4 - 2026-12-09

### Added

- **Scripting API:** the slider entries of `studio_state()` have the field `drawn` (the time or coordinate of the
  data drawn; `value` stays the slider position), and `studio_data(p)` and the plots of `studio_state()` have `labels`
  (curve key => legend label), so the curves of *Lines* (`Symbol("explicit##2")`) can be told apart;
  `describe_studio` prints the label next to the key.

### Changed

- **An export while *Run Simulation* is pending is refused** (nothing is written, the status line says so,
  `studio_export` throws): the figure would show the data of the previous configuration next to the CSV of the new
  one. Run (or *Reset Simulation*) first.
- **Exporting a name ending in `.csv`** writes the plotted numbers to `<name>_data.csv`, as the format list does, no
  longer over the state CSV `<name>.csv` of the export `<name>`.

### Fixed

- **Bug hunt of 2026-12-08** (and the open findings of the review of 2026-12-06):
  - **Loading and binding:** an export loaded into a studio that shows another configuration keeps its axes, field,
    compare and line targets and slider values (they wait for the data of its run; before, a heatmap over x–y came
    back over x–t). Binding a configuration with another setup into an open window gives its default view (it showed a
    swept parameter on the x axis). The note of a loaded export no longer sticks to, and piles up in, later CSV loads.
    Labels and text options the writer quotes (`"<empty>"`, text with `, name => `) load back without the quotes.
    Exports no longer write slider rows of a configuration shown before.
  - **Exports:** an export whose CSV can't be written (a missing source file, a blueprint folder conflict) is reported
    as failed: the status line is an error naming the files written and the reason, and `studio_export` throws. A
    configuration PDEStudioCore refuses no longer makes layout rebuilds throw out of their callbacks; the status line
    reports it. `studio_export(; rasterize = 2.5)` is an `ArgumentError` (integer factors only). `create_savefolder`
    with a name that contains folders no longer nests the path twice. Exports record the Git repository around the
    working folder, and `.git` files (worktrees, submodules). `set_compute!`, `set_error_field!` and their Files-tab
    buttons show their status message; *Reset Simulation* without a bound configuration says so.
  - **Scripting API:** for dimension sliders, `studio_state`, `studio_controls`, `describe_studio` and the values
    `studio_set!` returns report the time or coordinate of the data drawn (the stored snapshot nearest to the slider,
    as the title prints it), not the slider position. A `studio_set!` call that throws leaves the controls as they
    were before it, and returns a value for every name given (also `:param_1` and the first parameter of a joint
    sweep). `studio_add_series!` and `studio_inset!` throw without an open studio. The statistics examples name
    `set_stat_preset!`, and the dependent field's hint and error say when no statistics are registered.
  - **Plots:** a 2D plot over a swept parameter and a data axis draws every run at its own coordinates (the axis of
    the widest run, gaps beyond a run's own extent) instead of laying all runs out, index by index, on the axis of
    one run. *Compare: fields* with colour-mapped styles gives every subplot its own colour range and labelled
    colorbar, whatever the coupling. With *Lines* over a swept parameter the title shows the time of the drawn runs.
    Markers and dashed line styles of the 1D styles match the legend when an earlier method has no data. A log y
    axis on a 2D particle plot masks particles by their position, not by their value. A series without any finite
    point (the reference method of an error statistic) gets no legend entry and is left out of `studio_export_data`.
  - **Options and editors:** axis `lims` must be `[]` or two different finite numbers; resetting them restores
    automatic limits at once, and manual limits keep a reversed axis reversed. Unknown line styles and invalid line
    widths or marker sizes are refused with a reason instead of breaking every snapshot and export. `markers` and the
    contour `labels` take effect without *Update Plot*. The UI tab refuses values of the wrong type for an option, as
    `studio_option!` does. *Labels → Swept Values* of a joint sweep shows, names and removes the name under the
    sweep's tuple. Texts with surrounding quotes or spaces keep their value when their shown text is applied again.
  - **Decided after the hunt:** *Compare: time* and *Lines over time* take their times from the run the sliders
    select, not from the first run of the sweep; with a sweep that changes the time axis (e.g. over the end time) they
    are rebuilt automatically when the slider moves to a run with other times, and each title or label names the time
    it draws. The 3D Contour page lists what the style draws (colour map and range instead of colours and line
    width), and a colormap change reaches the drawn contour at once; the Contour Surface page no longer lists the
    labels it never drew, and the Contour Lines page lists the colour range that sets its levels.
  - **`studio_export(...; rasterize = 3)`** draws its plots (an integer factor stored `true` as 1, and the export wrote
    an almost empty figure); `studio_export` throws when drawing fails during an export.

### Removed

- **Options that did nothing:** `bottom_margin`, `show_lines`, `show_scatter` (plot style) and `sort_legend`
  (general), and the `legend_pos` entry of the `compact3d` preset (no such option existed). CSV files and look presets
  that still name them load as before, with the keys ignored; `studio_option!` on one is an `ArgumentError` that says
  it was removed.

## 0.9.3 - 2026-12-02

### Added

- **Colours of External Series:** `studio_add_series!(label, x, y; color = …)` and the option `series_colors` of *UI →
  External Series* (`label => colour or method name`) give a series its own colour, or the colour of a method (e.g.
  the Euler limit in the colour of the kinetic method it belongs to). Series without one continue the methods' colours
  as before.

### Fixed

- **Axis labels of 2D heatmaps and contours** sit as close to the tick labels as those of the 1D plots (a gap of 15
  instead of 40): the 2D/3D axis pages (`x_axis_nd`, `y_axis_nd`) used the distance of the 3D axes for both. Their
  `label_offset` is now the gap of the 2D axes, the new `label_offset_3d` (default 40) the distance of the labels from
  the axes in 3D plots; `compact3d` and `publication` set the latter. Looks saved before keep their stored
  `label_offset` (40) for the 2D axes; set it to 15 (or reapply a preset) for the compact gap.
- A **label of spaces** (`" "`, to hide a label but keep its room) keeps its spaces when a CSV is loaded; it was
  read back as the empty label.
- **Exports copy files that are included only in some sessions:** a source that includes a helper only if it isn't
  loaded yet (`isdefined(@__MODULE__, :f) || include("helpers.jl")`) didn't include it at the export, so the blueprint
  missed it and a new session couldn't load the export. Besides the includes that ran, the export now finds the
  includes with a literal path in the source files' text (recursively, without running code) and copies those files.
- **Reversed axes stay reversed:** Makie's `limits!` takes the direction from the order of the limits, so every time
  the studio set the limits (always on a log axis) a reversed axis was drawn unreversed again, although the option
  was set and saved. The studio now sets limits in the axis's direction.

## 0.9.2 - 2026-11-30

### Added

- **Log axes over a swept parameter** (a convergence plot over `N`) have their ticks at the swept values (all of them,
  or every k-th that fits), instead of at decades.

### Fixed

- **Runs that can't be shown are reported:** a display resolution above the limit (x × y × t points over 5 × 10⁷)
  left the plots empty while the status line said "finished"; now the status line shows the error with its reason,
  and an export is refused instead of writing a blank figure.
- **Lines over the variable of a plot axis** (`:line_target` equal to the x axis, e.g. kept from another
  configuration) are off with a status message, instead of drawing the same curve once per value.
- **The file that defines a bound builder is the last source** (`set_sim_config!(f)`, `launch_plotter(f)`), as for
  a loaded configuration file: runs include it after the helpers, and its blueprint folder is named after it (before:
  after whichever source was listed last).

## 0.9.1 - 2026-11-28

### Breaking

- **Blueprints and realizations.** An export is a *realization* (the CSV: values, sweep, active methods) of a
  *blueprint* (the code that builds the configuration), which several CSV files can share:
  - the code is copied into a folder named after the configuration file and its content, `<config>-<8 digits of
    its SHA-256 digest>/`, next to the CSV (before: `<name>_sources/` per export). It holds the configuration's
    sources and the files they include themselves (recorded when a configuration file is loaded and at every *Run
    Simulation*), with their folders, and a `blueprint.csv` that says what it holds. Exports with the same code
    share the folder. The CSV names it (`Metadata, General, blueprint`, `blueprint_digest`; the rows
    `bundled_sources` and `source_origins` are gone, and files that have them are refused: export them again);
  - loading a CSV that names a blueprint checks the folder against its digest (it covers the files with their paths
    and what builds the configuration; a file edited, missing or renamed, or a changed `blueprint.csv` is an error:
    it runs as it was exported, or not at all), runs it on its own (its sources are the copies, the originals are
    neither run nor compared, an `include` of any file the blueprint doesn't list is refused before it runs, and the
    sources of a loaded export can't be changed) and applies the CSV to the configuration it builds. The blueprint **always runs when the file loads**
    (before: only for files with objects, otherwise at *Run Simulation*), and *Run Simulation* checks the folder
    again. So files included by an absolute path and data files read next to the original no longer work from a
    loaded export; load the `.jl` file to develop;
  - an export (`Metadata, General, mode, replace`) is the whole realization, and the blueprint's other methods stay
    available as inactive methods (before: only the exported methods existed after a reload). A CSV written by
    hand (no `mode`) is a patch of the blueprint's configuration: it names the blueprint and lists what differs.
    Simulation presets in `replace` mode keep the bound configuration's other methods in the same way;
  - a configuration that a function builds: `launch_plotter(f)` / `set_sim_config!(f)` (the function, not its
    result) remember the function as the blueprint (`Metadata, General, blueprint_function`), and loading such an
    export calls it again, so configurations of packages get their objects back. With source files, the folder holds
    the code (`builds, code`) and the CSV names the builder, so several builders of the same code (variants) share
    one folder. Folders of PDEStudio 0.9.0 that name their function (`builds, function`) are refused: export again;
  - a CSV without a blueprint holds values for solvers of packages and runs no code (as before); it can't hold
    objects;
  - in the window, the question before code runs is asked once per blueprint and session.

### Fixed

- **Stat presets in a blueprint:** `set_stat_preset!` in a source included a file of PDEStudioCore, which an export
  recorded (the blueprint folder got machine paths) and a load refused. Files a package includes into itself are
  no longer recorded nor refused (PDEStudioCore).
- **A blueprint that loads a package that sets the target module** (`using HyperCloud`) in a session without it: the
  builder it defines is looked up where the blueprint's files ran, then in the target module (before: "isn't a
  function that the target module HyperCloud defines").
- **`launch_plotter()` with computing off** after a CSV was loaded shows what is stored and lists the missing runs, as
  *Run Simulation* does (before: "Ready.", nothing listed).

## 0.9.0 - 2026-11-27

### Breaking

- **An export fails if one of the configuration's `sources` is missing** (before: it was skipped with a warning, and
  the CSV couldn't run).
- **Needs PDEStudioCore with configuration files and source bundles** (`load_config_file`, `load_config_function`,
  `include_sources`, `bundle_sources`, `bundle_digest`, `param_literal`, `is_param_object`): the literal writer,
  the object test, the configuration-file rule and the bundling moved there.
- **CSV format: objects are `Object` rows** with the scopes of the `Simulation` rows (`Object, Shared, bc,
  Wall(id=1)`, `Object, upwind, flux, …`, `Object, Sweep, ic, …`) instead of `Simulation` rows. Files of PDEStudio
  0.8.0 (which listed them in a row `Simulation, Objects, entries`) are refused with an error: export them again.
  Files of earlier versions read struct text as text.
- **Loading a CSV is all or nothing:** a blueprint that is missing, incomplete or fails is an error, instead of
  loading the values with a warning.
- **A CSV can't replace an object:** a `Simulation` row for a parameter that is an object of the sources'
  configuration (or, for simulation presets, of the bound configuration) is an error. A struct and its text have
  the same identity, so the text would silently replace the struct.
- **No more support for PDEStudioCore without `load_sources`** (the compat is 0.12) and for exports that bundled
  their sources as `<export>_source_<i>.jl`.

### Changed

- **Reloading an export applies the CSV to the blueprint's configuration, objects from the blueprint:** the shared
  parameters, the sweep, the active methods, their parameters, the reference and the post-processor are the CSV's
  (see *Blueprints and realizations* under Breaking). Parameters the CSV can only hold as text (*objects*: structs,
  enums, containers holding one; `Object` rows) are taken from the blueprint's configuration, at the same parameter
  and with that text; a missing or different one is an error naming the parameter. Simulation presets take their
  objects from the bound configuration in the same way, and the editors (Shared, Methods, Advanced) refuse to
  overwrite an object: change it in the configuration file.
- **Exports of configurations PDEStudioCore can't run** (e.g. a function as a parameter) warn that the CSV can't run
  either.

### Fixed

- **CSV files: pairs, and `Dict`s of `Float32`, `SVector`s etc.** (`:a => 1`, `Dict(:a => 1.5f0)`) are written as
  literals that read back with value and type (before, a pair as `Pair(first=…, second=…)`, which read back as text,
  and such `Dict`s with other value types). The data hash is unchanged. `nothing` and `missing` inside a container
  read back as they are, too (PDEStudioCore refuses them as parameter values and says why when they run).

## 0.8.0 - 2026-11-26

### Breaking

- **A configuration file ends with a `SimulationConfig` or a function without arguments** that returns one
  (`load_config_file!`, `set_sim_config!("file.jl")`, the bundled sources of a CSV). A function with arguments,
  also optional (`get_config(N = 12)`) or keyword ones, is refused with an error instead of being called with its
  defaults.

### Added

- `studio_export(...; rasterize = true)` (or a resolution factor, `rasterize = 3`) draws the plots as images inside
  PDF/SVG for one export (Files → Settings → Rasterization): a heatmap of a fine grid becomes a small file.

### Changed

- **Log axes keep their scale:** values of a line or scatter plot that aren't positive are left out (a gap, no
  marker) instead of switching the axis to a linear scale; gridded plots still fall back when their data leaves the
  positive range.

### Fixed

- A label equal to its key (e.g. `set_label!(:t, "t")`) is exported and reloaded (it was dropped and came back as
  the default "Time (T)").

## 0.7.6 - 2026-11-26

### Changed

- **The configuration's own file is the last source:** loading a `.jl` configuration moves the file to the end of
  `sources` if the configuration lists it elsewhere (before, it stayed in place, and was only appended when missing),
  and reloading an export keeps the file that returned the configuration last. Runs include it after the helper
  files, so it may use and override what they define (PDEStudioCore's sources contract).

## 0.7.5 - 2026-11-24

### Added

- **Zoom insets:** `studio_inset!(xlims, ylims; plot, position, size)` shows a region of a 1D subplot in a corner
  axis (with a box marking it), also in exports; `studio_clear_insets!()` removes them. The insets are the UI option
  page *UI → Zoom Inset*, saved with the look: the first has `x_lims`, `y_lims`, `visible`, `position`, `size`,
  `plot`; `more_insets` lists further ones as `(x_lo, x_hi, y_lo, y_hi)`, optionally with corner, size and subplot.
- **External Series:** data from outside (a paper's table, a curve `y(x)` over a heatmap) drawn in the 1D and 2D
  plots like the HUD, in the plot's coordinates: the UI scope *External Series* holds the points per label (`data`),
  the x variable and the vertical one they belong to (the dependent field of a 1D plot, the y variable of a 2D plot;
  they are hidden while the plot shows others), line style, width and marker size; colours and markers continue
  the methods' lists. They get legend entries, count for the limits, are drawn by exports and saved with
  the look. `studio_add_series!(label, x, y)` adds one for the plotted axes, `studio_clear_series!()` removes them;
  in the window, *Load* (or a drop) of a plain CSV file with two numeric columns adds one named after the file.
- **Compare: fields:** one subplot per dependent field (`studio_set!(:compare_target => :fields, :compare_values =>
  [:l1error, :l2error])`), each with its own y label and range.
- **Error view:** `set_error_field!(true)` (Files tab, Data: *u − u_ref: on/off*) adds the field *u − u_ref*
  (`:reference_error`), the pointwise difference of the data to the reference at the drawn points, selectable like a
  statistic.
- **No marker for a method or line:** `:none` in the markers list (also `nothing` or a blank character).
- **Reversed axes:** the axis option `reversed` (`studio_option!(:x_axis_1d, :reversed, true)`, e.g. ε → 0 to the right).
- **Names for swept values:** `set_value_label!(param, value => "name", …)` (also the tuples of a joint sweep);
  titles, compared subplots, lines and the slider label show the name. Exports keep them (`Scene, Value_Labels`).
  In the window: *UI → Labels → Swept Values*, one row per swept value.
- **Convergence rates and number tables:** `studio_rates(plot)` (local log-log slopes per method or line, also in
  `describe_studio` over a swept parameter) and `studio_export_data(path)` (the plotted numbers with the slopes, as
  Markdown or CSV). The Export button writes them for a name ending in `.md` (Markdown) or `.txt` (CSV text), or
  with `md` / `txt` among the export formats next to the figure.
- **No-compute mode:** `set_compute!(false)`, `launch_plotter(config; compute = false)` or the Files tab's *Compute:
  on/off* button: nothing is computed or written (a dry run); missing runs stay gaps and are listed (status line, `studio_state().missing_runs`,
  `describe_studio`). Exports record the save path and the run files (`save_path`, `run_files`); loading one where
  files are missing names them.
- **Lines over a swept parameter or time** (Plot tab, *Lines* and *Line Values*; `studio_set!(:line_target => …,
  :line_values => …)`): 1D plots draw one line per method and value, labelled in the legend, e.g. the initial
  conditions of a study in one panel or profiles at several times. With the methods compared (one subplot each) the
  lines are named and coloured by their value, the same in every subplot, and the legend lists the values. The Plot
  tab shows its legend and lines rows for the 1D line and scatter styles only.

### Changed

- **One configuration per studio is a documented design contract:** the studio binds exactly one `SimulationConfig`
  (sliders, caches, comparisons, lines, CSV state and the agent API assume one sweep and one method list); this will
  not change. Results of other configurations are combined into one, brought in as External Series or plotted
  separately (see the README and the docs home page).

## 0.7.4 - 2026-11-23

### Added

- **Joint sweeps** (`joint_sweep` of PDEStudioCore 0.6.2: several parameters changing together, e.g. `N` and a cell
  width `6/N`) are shown over their first parameter: one numeric slider named by it, usable as a plot axis. Scripts
  name it by its first parameter (sliders, axis and compare menus); titles name all of its parameters
  (`N = 80, IC Cell = 0.075`).
- **Statistics on references:** a reference evaluates the registered statistics that need no reference and runs the
  configuration's post-processor, so derived fields (primitive variables, …) can be drawn against it. A
  post-processor that fails on reference data is reported once; the reference is then drawn without its fields.
- **Compare Values** (Plot tab, `studio_set!(:compare_values => …)`): a comparison shows the values listed, e.g.
  `1e-5, 1e-3` (the nearest swept values or times), `1, 4` (components) or method names; `all` as before. It is a
  layout option, so presets and exported CSV files keep it.
- **Reference slopes** (`:reference`) are labelled (`slope −2`) and run just below the curve whose log-log slope is
  closest to them, instead of from an axis corner across the whole plot.
- **`studio_export(name; formats, dpi, fps, duration)`:** the *Export* button for scripts and agents. It writes the
  figure (or an animation for a name ending in `.mp4`, `.gif`, …) and the CSV state, and returns the paths.

### Fixed

- **Labels of reference slopes keep apart**, also for several slopes next to one curve: each goes to the first of a few
  places along its line (and on either side of it) that is clear of the other labels, slopes and curves.
- **Compare Values goes back to `all`** when a configuration with other swept values is bound or launched (a relaunch
  of the same sweep keeps it); the values it named may not exist there.
- **Titles:** a tuple value shows its elements (`jitter = 0.200`, was `(0.2,)`), and the values of one parameter or
  comparison use one notation (`1e-5, 1e-4, 1e-3`, was `1e-5, 0.0001, 0.001`).
- **A grid of subplots shows the axis labels once** per row and column (they repeated on every subplot).
- **References of 1-D data are drawn at 1000 points** in space by default (were 200), so shocks stay sharp; a
  resolution set with `set_resolution!(…; is_ref = true)` or on the Resolution page is kept.
- **Log-axis ticks fit the panel:** narrow panels get decades or every k-th decade instead of overlapping 1-2-5
  labels such as `2×10⁻⁵` (the label sizes are estimated from the axis size and the tick label size), and the
  axis option `tick_count` limits the number of log ticks (it was ignored on log axes).
- **Exports in a headless studio no longer hang:** the export ended with `display` of the window, which with
  CairoMakie opened the image in a viewer (`xdg-open`) that never returned. `studio_headless!` also turns that
  viewer off (`CairoMakie.activate!(visible = false)`).
- **An animation export leaves the view as it was:** the animated slider is put back after recording (it stayed at
  its last value), and a locked camera's view is no longer skipped once after an export without a lock.

## 0.7.3 - 2026-11-23

### Fixed

- **Log-axis labels** are plain numbers if all ticks lie in [0.001, 10⁵) and powers of ten (10⁻⁶, 2×10⁻⁶) otherwise,
  instead of decimals such as `0.000001`. A custom tick format or scale offset is kept.
- **Small and large values in titles** are written as `1e-5` and `2.5e6`, in compare titles (were `1.0e-5`) and in
  the other titles (were `1e-05`, `2.5e+06`).
- **Lines with markers:** the docs of the lines styles and of `studio_set!` point to *Scatter Lines*
  (`:scatter_lines`), and the scatter page lists its marker options.

## 0.7.2 - 2026-11-20

### Added

- **Exports name the code they can't run again:** solvers, reference, post-processor and statistics (`calc_stat`
  methods) defined neither in a file of the configuration's `sources` nor in a package are named in the status line
  and the log, and recorded in the CSV (`Metadata, General, code_outside_sources`). The CSV also lists the registered
  statistics (`statistics`), and loading it warns about those the session doesn't register.

### Changed

- **`set_label!` is exported:** give parameters, methods, statistics and dimensions display names, e.g.
  `set_label!(:Grid_Ns__1, "N")` instead of the automatic "Grid Ns[1]".

### Fixed

- **Titles of statistics** no longer show the slider value of a dimension the statistic doesn't keep (an error over
  `N` showed "Position (X) = −0.0101").
- **Log axes** have ticks at 1, 2, 3, 5 × 10ᵏ (as the range allows), written as numbers, instead of ticks like
  `10^2.5`.
- **Smaller default markers** (8 px, were 15 px) in the 1-D and particle styles.
- **Loading the package prints nothing** (the reset of the look at start-up logged an Info line).
- **Results of earlier source code** (kept after editing a configuration) are still counted in the status line, but no
  longer turn it orange.

## 0.7.1 - 2026-11-20

### Added

- **`set_figure_path!` / `get_figure_path`:** the folder for exports (`figures/`, `animations/`) and
  `studio_snapshot` (`snapshots/`), so figures can be saved on your own computer while the data stays on a server
  (`set_save_path!`). The default is still the save path; configuration files are also searched for in the figure
  path's export folders.

## 0.7.0 - 2026-11-16

### Changed

- The `:publication` look preset no longer sets the plot size (it set 500×400); it only places the legend.

### Fixed

- **A reference method first in the plot data hid every statistic** (e.g. methods `(:analytic, :godunov)`: the
  axis menus lost the errors and `studio_set!(:u_axis => :l2error)` threw). The menus and the agent API now take a
  non-reference method's data as the template.
- **Configurations without `methods`** (the shared parameters alone, supported by PDEStudioCore) ran and were drawn
  as the single method `:default` instead of "No methods selected".
- **The studio works on a copy of the bound `SimulationConfig`**: edits in the window (methods, parameters, the
  sweep) no longer change the configuration passed to `set_sim_config!` / `launch_plotter`.
- `reset_manager!()` with an open window closes it first (it was left without widgets and with its animation running).
- An animation export stops a playing animation first (its timer moved the slider while the frames were recorded).
- Display resolutions are limited in total (50 million points of one dataset), not only per axis.
- Relaunching the window after Run (more dimensions, a structural CSV) no longer calls `display` in a browser session.
- Uploads over the size limit are refused by the server as well, not only by the page.
- The load confirmation of an export covers every file it may run (the bundled copies wherever they are found and
  their originals).
- `studio_set!(:plot_style => :particles)` picks the particle style of the data's dimension (it chose the 1D style).
- CSV files keep small integer types (`Int32(5)`), `missing` and empty strings inside containers; `_needs_type`
  writes integers other than `Int` with their type.
- Preset names cannot contain path separators or `..` (a preset file is only looked up inside the preset folder).
- Colour ranges must be finite and ordered (`[hi, lo]`, `[a, a]` and `NaN` were accepted).
- The docstring of `save_params_to_csv` described the old `<name>_source_<i>.jl` layout; a `:None` typo in the
  title helper.

### Removed

- The `:convergence` look preset: it was listed in the menu but changed nothing.

## 0.6.1 - 2026-11-10

### Changed

- **Statistics for agents:** the `:u_axis` entry of `studio_controls` / `describe_studio` and the error of an
  unavailable `:u_axis` value name the statistics the current axes don't offer and the call that plots them (e.g.
  `studio_set!(:x_axis => :t, :u_axis => :l1error)`, with `:plot_style => :lines` in 2D/3D and particle styles).
  `studio_state` reports titles as one line of text.

### Fixed

- **`particles_lines` joins the particles along the axis**, not in storage order: particle management stores inserted
  particles last, so the lines ran back and forth across the plot.
- **`studio_set!` makes the changes of one call in the order the controls depend on each other** (style, methods,
  layout and comparison, axes, dependent field, then the sliders after the rest is applied): ending a comparison and
  setting the slider it held, or setting the x axis and a statistic it offers, works in one call. Every name is
  checked before anything is set (and so are the values of the sliders that are usable), and a slider the same call
  puts on an axis or into the comparison is left as it is.
- **Small and large values in titles, slider labels and descriptions** have 3 significant digits (`τ = 1e-05`, was
  `0.000`; `0.0125`, was `0.013`); values from 0.1 to 10⁵ keep 3 decimals.
- **Names of parameters without a label:** an entry of a tuple parameter is shown in brackets (`Grid_Ns__1` is
  "Grid Ns[1]", was "Grid Ns  1"; `__all` is "(all)"), and words written with capitals keep them (`PDE_tau` is
  "PDE Tau", was "Pde Tau").
- **Long method names in the titles of compared methods** are broken into lines at spaces or underscores (a word
  wider than the plot is shortened in its middle with "…", and the start compared names share is left out, so they
  stay distinct; at most two lines, one line on 3D axes) instead of running into the next plot.

## 0.6.0 - 2026-11-10

### Added

- **`@launch [style] [config]`**: runs a configuration and opens the studio with it, optionally in a plot style:
  `@launch heatmap test_heat_2d()`. A style is a group (`lines`, `scatter`, `contour`, `heatmap`, `volume`,
  `particles`: its first style) or a style (`heatmap_surface`, `contour_3d`, `particles_2d`, …); the axes follow
  from the data (x–y for 2D data, x–t for 1D data). `launch_plotter(config; style)` is the same without showing
  the window.
- **Axes of the data:** `@launch` / `launch_plotter(config)` set up the window for the data: without a style,
  particle data opens in a particle style, and axes outside `(:x, :y, :z, :t)`, e.g. `time_dim = :iteration`, are
  added to the allowed dimensions (a time axis gets the time resolution).
- **Particle styles instead of a mode:** the style page has a *Particles* group (`particles_1d`, `particles_lines`,
  `particles_colors`, `particles_2d`, `particles_surface`, `particles_3d`; those of the particles' dimension). They
  draw the data as particles (Lagrangian), every other style on a grid (Eulerian); data of the other kind is
  converted. Switching between both is live: the window, the bound configuration, the look and the editors are
  kept, the data is reloaded (cached) and redrawn. Presets and CSV files store the style name, so they restore the
  particles. `set_mode!` still exists (it no longer closes the window or resets the manager) but is set by the style.
- **Resolution page with particle styles:** only the references (particles are shown as computed).
- **Scripting and AI agents** (docs: *Scripting & AI Agents*): the studio as functions, also without any display
  (`studio_headless!()`): `describe_studio` / `studio_state` (what is shown, as text or data), `studio_data` (the
  plotted numbers), `studio_snapshot` (a PNG of the plots, one subplot or the whole window; rendered by a GLMakie
  window itself, otherwise by CairoMakie),
  `studio_controls` / `studio_set!` / `studio_press!` (the controls by name; changes are applied), `studio_options` /
  `studio_option!` (the look), and the camera: `studio_view!` (limits, 3D angles), `studio_zoom!`, `studio_pan!`,
  `studio_rotate!`, `studio_reset_view!`. The view they set stays while the data updates (camera lock).
- **The status line after a run** counts the runs that ran, were cached or failed (with the first error message),
  and stored results made with other source code (from the `RunSummary` the next PDEStudioCore release returns; with
  older versions it shows the time only). After `launch_plotter(config)` it reports the run made before the window
  opened.

### Changed

- **Shorter plot titles:** a title lists only the variables that are not on an axis (`R = 0.100 | Time (T) = 0.000`;
  the `Position (X) = [Axis]` parts are gone, the axis labels name them), broken into lines where it would be wider
  than the plot. The breaks are chosen for the widest value of each part, so they stay while the sliders move.
  `studio_state` / `describe_studio` report a title in one line.
- **Default display resolutions in space: 100 points for the data, 200 for references** (were 200 and 400; time
  stays at 50 and 100): 3-D data with time was infeasible with the old defaults. Raise them in *Files → Resolution ›*
  or with `set_resolution!` where needed.
- **Time axis of data drawn with a grid style** (grid data, particle data scattered to the grid): the display
  resolution of a time axis (*Files → Resolution ›*, `set_resolution!`) is the most stored snapshots shown; the data is
  no longer interpolated in time. All snapshots are shown up to it, otherwise that many, evenly spread. Cost: the
  first display of a data file reads its stored data once to count the snapshots (twice when PDEStudioCore's
  conversion cache, `enable_cache!(true)`, writes to the file then). Data with more snapshots than the time resolution
  is read in full and converted on every reload (each *Run*, each sweep point) instead of coming from the cached
  conversion, so with the cache on, large data with many snapshots reloads slower (for a 256² × 401 grid: 266 MiB and
  ~50 ms per dataset instead of 16 MiB and 2 ms); raising the time resolution to the number of snapshots uses the
  cache again. With the cache off (the default) loading costs less than before.
- **Reference resolution in time:** references are evaluated at the time values of the numerical data they are drawn
  with, at most the time entry of the reference resolution (*Files → Resolution ›*) of them; in space the reference
  resolution is used as before.
- **Lagrangian layout presets and CSV files** store the particle style names (`particles_2d`). Files with the
  `Config, Dimensions, mode` row open their particles as before; older files with a scatter style saved in a
  Lagrangian session open it on a grid (choose the particle style again).
- **Quick start with the built-in examples of PDEStudioCore:** `set_sim_config!(test_advection_1d())` (or
  `test_burgers_1d`, `test_heat_1d`, `test_heat_2d`, `test_poisson_2d`, `test_particles_2d`) shows a ready example;
  README and docs start with them. `examples/advection_1d.jl` is removed: the example solvers are maintained in one
  place, PDEStudioCore's `src/Examples/` (needs a PDEStudioCore release that has them).

### Fixed

- **`launch_plotter(config)` after another configuration** started with the view of the old one: its plotted axes,
  slider positions and methods (e.g. the heat equation in 2D opened with `y = t`). A configuration with other swept
  parameters or solvers now starts with its default view (also while an animation plays); launching the same setup
  again keeps the plotted axes, slider positions and comparison. Binding such a configuration into an open window
  (`set_sim_config!`, loading a `.jl` file, a simulation preset) resets the view the same way (it also stops a running
  animation, ends the comparison and unlocks the camera); a CSV file applies its own. A slider that shows another parameter
  after an edit of the sweep starts at its first value.
- **A loaded export runs as it was exported**, at the load and at *Run Simulation*: the bundled copies run in place of
  their originals (files that aren't bundled, such as unlisted helpers and data files, are found next to them), and
  an `include` of a bundled file runs its copy (`include(path)`, `include(f, path)`, `Base.include`, `include` as a
  value). Copies of edited originals are the configuration's sources, so a new export reproduces the old one;
  before, an edited helper included by relative path ran in place of its copy, and the edited originals were bundled
  again. The status line names originals edited or gone since the export, also when a load changes the window. A
  missing copy whose original ran is a source now too (the next export bundles it). *Run Simulation* needs
  PDEStudioCore's `run_all_simulations(...; load_sources = false)` for this; with older versions all copies are the
  sources once an original was edited or is gone, and Run includes them from the bundle folder (only bundled files
  are found).
- **Run Simulation** shows an error in the status line (e.g. a source file that fails) instead of failing silently.
- **A plot that can't be drawn** (e.g. options the style can't use) says so in the status line; before, only the log
  showed it.
- **Symlinked sources** are bundled as files: before, the bundle held the link, so it followed later edits.
- **Time resolution 1** (`set_resolution!(:t, 1)`, a CSV row) made all data with time fail to load; it shows the last
  snapshot now. Resolutions are whole numbers from 1 to 100000 everywhere: `set_resolution!` throws otherwise, CSV
  rows outside that range (also huge ones) are ignored with a warning, the Resolution page accepts 1 (e.g. for
  particles without extent along an axis, as PDEStudioCore advises).
- **Nearly constant data on an axis with offset tick labels** (`scale_offset`): variations below 1e-6 relative are
  drawn instead of flattened (the offset labels show them); with other labels they stay flat.
- **Advanced tab:** a Char literal `'"'` before `<empty>` in a vector no longer breaks applying the shown value.
- **Data with axes the window doesn't have** (e.g. a time axis `:iteration` without `set_allowed_dims!`) was dropped
  silently: an empty plot, "Simulation finished" and the sliders of the previous configuration. Now the status line
  names the missing axes, the old data is cleared and *Run Simulation* rebuilds the window with them.
- **Export message:** an image exported to a path typed into *Name / path* was reported as saved to the default
  `figures` folder; the status line now names the folder it went to.
- **References in sweeps that change the domain** (final time, domain length, grid): every sweep point's reference
  was laid out on the domain of the first one, so it was drawn at the wrong times or places. Each reference now
  covers the domain of the numerical data of its own sweep point.
- **Numerical curve, reference and title at the same time:** at one time slider position the numerical data, the
  reference (on a finer time grid) and the title (the slider value) showed up to one display step apart. The
  reference is now evaluated at the times of the numerical data, and the title shows the time of the drawn data.
- **Slider positions of a CSV loaded while other data is shown** were lost (the slider came back at the value
  clamped into the old range); they are applied once the new data is there. A saved position outside the range of the file's own data
  doesn't stay pending: moving the slider drops it, otherwise the next run applies it (clamped).
- **Reference lines** (`reference` exponents) added a listener to the axis limits on every UI update (every slider
  drag frame, every animation frame); they are removed with the lines now.
- **Float32, Float16 and `SVector` parameters** came back from a CSV (exports, presets) as `Float64` / `Vector`; they
  keep their type now (`1.5f0`, `Float16(0.1)`, `SA{Float64}[1.0, 2.0]`). The data hash is unchanged and files
  written before read as they did. Other integer types, `MVector`/`SMatrix`, ranges, `NamedTuple`s and `missing` still
  come back changed; the docs (*Presets*, "Which values keep their type") list them.
- **Hand-written CSVs with spaces after the commas** (`Category, Scope, Parameter, Value`) failed or put the rows
  into a wrong scope; header and key cells are stripped (and unquoted values, e.g. labels), and unknown categories and
  scopes are warned about.
- **A bundled `.jl` configuration that ends with a function** (as `load_config_file!` accepts) wasn't called when the
  export was loaded again, so function parameters came back as the text `"Closure"`.
- **1-D axis limits of a constant field** (e.g. Float32 noise around a constant state) showed the round-off noise
  with repeated tick labels; they get the relative range of the colour ranges. Variations within the round-off of
  the data's type (100 `eps`) or below what tick labels can show (1e-6 relative) count as constant; larger small
  variations of Float64 data stay visible (they were drawn flat below 1e-5).
- **Style values that can't be drawn** (`colors = []`, empty `markers` / `line_styles`, a `color_range` of one value,
  `levels` below 2) were accepted by the editor and broke every plot update; they are refused now, and filled
  contours draw with at least 2 levels.
- **Style values from files:** the same values in a CSV or a look preset were stored and broke the plot (a one-value
  `color_range` even threw out of the update). They are ignored with a warning now, a `color_range` that isn't
  `[lo, hi]` is automatic, and an error in the style step is logged instead of escaping.
- **Provenance of exports:** the dependencies of local packages (repository `<Name>.jl` of the package `<Name>`) were
  never recorded in the `Julia` category; they are now. The `Git` rows also record whether a repository had uncommitted changes to tracked files (`git_dirty`; new,
  untracked files don't count).
- **◀ ▶ in the Files tab:** the pages of a preset file and of a long preset list couldn't be turned (rows after the
  first page of a look preset were out of reach).
- **The built-in `heatmap` and `compact3d` look presets** wrote their axis options into the axes of the style shown
  (e.g. the 1-D lines); they set the axes of the heatmap / of the 3D styles now, and `publication` sets every axis
  variant.
- **Fewer active methods with Compare = methods:** binding a configuration with fewer methods than subplots broke
  every plot update until the next run.
- **"Click Load again"** confirmed a file by its path only: a second upload with the same name, or a file changed on
  disk in between, ran without the warning. The confirmation is for the content now: of the file and the bundled
  copies a CSV names, not of files the code includes (see *File Operations*).
- **Play Anim with `animation_FPS` or `animation_time` ≤ 0** threw and left the button on *Stop Anim*; it warns
  instead.
- **Exports:** a failed export left the render listeners of its export figure attached (every later update also
  redrew the hidden figure, one more set per failure); they are released now. `animation_FPS`, `animation_time` and
  `dpi` must be positive numbers: the editor refuses others (e.g. `NaN`), and an export reports them instead of
  failing.
- **Deleted preset files** stayed in the preset lists (and *Edit ›* called them built in); the lists follow the files.
- **Preset files written by hand:** *Edit ›* failed on a header with spaces after the commas, and a file that isn't a
  studio CSV threw out of *Apply* / *Edit ›* (in GLMakie that stops the window from updating). Such files open like
  the others or the status line says what is wrong.
- **Status line:** messages with multibyte characters (`→`, `ü`, …) were wrapped inside a word and could exceed the
  line.
- **Menus with a meaningful order** (components, compare targets) were sorted by label (`Component 1, 10, 11, 2, …`);
  they keep their order.
- **Renaming a variable** (UI → Labels → Variables) now relabels the axis, animation and compare menus right away,
  without flagging *Apply Layout* / *Update Plot* (renaming a component doesn't flag *Update Plot* either).
- **A method named `#order` or `#methods`** opened the editor's drawing-order or method-list page instead of its own;
  names starting with `#` are refused when adding a method (and warned about in a bound configuration).
- **Empty texts in the editors:** the Advanced tab showed an empty text as `<empty>`, which it refused as input; it shows
  `""` and accepts `<empty>`. Empty texts inside vectors and tuples (`String[<empty>, "a"]`) can be applied again on
  every page, and `<empty>` on the Labels pages is the empty name (it was stored as the text "<empty>"). A menu shows
  the key of an entry with an empty name (Makie's menus overflow the stack on an empty option).
- **Numerical curve and reference at the same time (round 2):** grid data was resampled in time (the nearest stored
  snapshot relabelled with a display time), so the drawn data could be up to half the interval between stored
  snapshots away from the reference and the title, e.g. for output stored every few steps. Data drawn with a grid
  style (grid data, and particle data scattered to the grid) now shows its stored snapshots at their own times (see
  *Changed*).
- **References of particle data** were evaluated at evenly spaced times even when the data was stored at other times,
  and their cost grew with the number of stored times. They are evaluated at the data's times, at most the reference
  time resolution (default 100) of them.
- **Exports of a reloaded export** didn't bundle the configuration file again (a file returning the configuration
  doesn't list itself), so function parameters came back as the text `"Closure"` from the second export on; the
  bundled files are now sources of the loaded configuration.
