## Publication Figures

A figure for a paper often puts several plots side by side: a convergence plot next to a heatmap, two snapshots above
a comparison. PDEStudio composes such a page from **panels**, each one an ordinary state file (TOML or CSV) exported by the studio,
with `render_figure`. The page itself is described by a small text file, the **figure manifest**
(`<name>.figure.toml`), which says where each panel goes and how wide the page is. Nothing else.

The composed figure exists only in the files `render_figure` writes: the interactive studio always shows one
configuration (one panel), and you edit a panel there.

### Workflow

1. **Make each panel in the studio.** Set it up as usual (configuration, style, look, axis size, labels, font) and
   export it (*Export*, or `studio_export(abspath("paper/panels/heat"); formats = [:png])`). The export writes the
   state file (`paper/panels/heat.toml`, or `paper/panels/heat.csv` with CSV as the default format) and, for a
   configuration built by a Julia file, its blueprint folder next to it.
   A relative path in `studio_export` is relative to the figure path (by default `<save path>/figures/`), not to
   Julia's working directory: give an absolute path, or use the path it returns.
2. **List the panels in a manifest** next to them (`paper/fig3.figure.toml`, see below).
3. **Close the studio and render:** `reset_plotter!()` (the renderer refuses to run while a studio is open, also a
   headless one; it only closes the window, see below), then `render_figure("paper/fig3.figure.toml")` writes
   `fig3.png`, `fig3.pdf` and the render report `fig3.render.toml` next to the manifest.
4. **Edit a panel** by opening its CSV in the studio (*Load*, or `set_sim_config!(abspath("paper/panels/heat.csv"))` and *Run
   Simulation*), changing what you want and exporting it again under the same name. The next `render_figure` uses it;
   the other panels stay exactly as they were.

Between two panels of one script, start the next one with `reset_manager!()`, not only `reset_plotter!()`:
`reset_plotter!` closes the window but keeps the look options (axis limits, styles, ...), labels and External Series
for the next `launch_plotter`, so the second panel would inherit the limits and series of the first. `reset_manager!`
clears them (the save and figure paths and the mode stay).

```julia
using PDEStudio
render_figure("paper/fig3.figure.toml")                                  # the configured save path as the store
render_figure("paper/fig3.figure.toml"; save_path = "/data/heat-runs",  # another store
              out = "paper/build/fig3", formats = [:pdf])
```

### The manifest

A complete example with every key of `[figure]` and `[[panel]]` (TOML syntax; lengths in the page unit; shared guides
are added as `[[guide]]` tables, see *Shared legends and colourbars*):

```toml
[figure]
version = 1             # the manifest format (required; 1 is the only version so far)
unit = "cm"             # unit of width, gaps and margins: "cm" (default), "mm", "in" or "pt"
width = 17              # the page width (required, > 0)
colgap = 0.5            # space between columns (default 0)
rowgap = 0.3            # space between rows (default 0)
margin = 0.2            # around the page: one number or [left, right, bottom, top] (default 0)
dpi = 300               # resolution of the PNG (default 300)
background = "white"    # page colour (optional)
tag_fontsize = 9        # the tags' size in pt on the page (default 10)
tag_font = "bold"       # "regular", "bold" (default), "italic" or "bold_italic"
tag_color = "black"     # the tags' colour (default black)
min_scale = 0.5         # the smallest page scale accepted, in (0, 1] (optional; see "Page width and scale")
                        # (panels at the studio's default axis size need a page scale of about 0.4 here: export
                        # them with a smaller axis size, e.g. axis_size = (5, :cm), or lower min_scale)

[[panel]]
id = "a"                # a name for the panel, unique (used in messages and in the report)  [required]
csv = "panels/convergence.csv"   # its state file (CSV or TOML), relative to the manifest's folder [required]
row = 1                 # its cell (rows and columns start at 1)                            [required]
col = 1                 #                                                                   [required]
tag = "(a)"             # text in the cell's top left corner (optional; see "Tags")

[[panel]]
id = "b"
csv = "panels/heat.toml"   # (a state TOML works the same; the key stays `csv`)
row = 1
col = 2
tag = "(b)"

[[panel]]
id = "c"
csv = "panels/snapshots.csv"
row = 2
col = 1
colspan = 2             # spans both columns (optional, default 1)
rowspan = 1             # rows it spans (optional, default 1)
tag = "(c)"
save_path = "../runs-2d"   # the store of this panel's runs, relative to the manifest's folder (optional; default:
                           # render_figure's save_path; see "Where the data comes from")
```

**What a manifest may contain, and why not more.** A plot is reproducible from its state CSV alone: drag the CSV (with
its blueprint folder) into the studio and it draws the same plot from the same runs. The figure keeps this: the
manifest only points to panels and owns what belongs to the page (width, cells, gaps, margins, tags). It holds no plot
settings: no axis labels, limits, scales, colour maps, fonts of the plots, transforms or simulation parameters, and
no list of run files. If a plot in the paper needs another label or font, change it in the studio and export the
panel; when the paper needs two looks of the same plot, export two CSVs. So every panel can be opened, checked and
edited on its own, and the manifest never drifts from the plots.

A manifest is checked before anything is drawn, and refused (an `ArgumentError` listing every problem) for:

- unknown tables or keys (e.g. `colormap` in a panel or a guide),
- a missing or unsupported `version` (a whole number: `version = true` is refused), a missing `width`, non-positive
  `width`, `dpi` or `tag_fontsize`, negative gaps or margins, a `min_scale` that isn't a number in (0, 1], an unknown
  unit, tag font or colour, invalid TOML (also a key given twice),
- a page width outside 1 pt to 14400 pt (200 inch), a `dpi` outside 10 to 10000,
- no panels, duplicate panel ids, positions and spans that aren't whole numbers from 1 to 100 (a cell ends at row or
  column 100 at most), cells that overlap, a row or column without any panel or guide cell (a `[[guide]]` in a cell
  counts like a panel; one at an edge adds its own row or column),
- absolute CSV paths (relative paths keep the folder movable; `../` is fine), missing CSV files, and CSV files that hold
  no configuration (a look only: the studio's *Load* accepts these, but a panel names its own configuration),
- a panel `save_path` that is empty, not a text, holds a NUL character, is absolute, missing, or no store (a folder
  without `data/`), or goes up (`..`) through a link to another folder than the path says (`sym/../runs` with `sym` a
  link: the file system would read `runs` beside the link's target, the path names `runs` beside `sym`; give the
  path without going up through the link),
- a file name without the suffix `.figure.toml`,
- the problems of `[[guide]]` tables listed under *Shared legends and colourbars*.

The error lists the first 20 problems and counts the rest.

### Where the data comes from

- **Panel CSVs** are found relative to the manifest, wherever Julia runs; a CSV's blueprint is found relative to the
  CSV. Move or copy the whole folder (manifest, CSVs, blueprint folders) together and it renders the same.
- **Run files** come from the **store**, the folder the studio's save path points to (holding `data/`), given at
  render time: `save_path` of `render_figure`, by default the configured save path (`set_save_path!`). The save path
  recorded in a CSV is only informative. Point the studio and `render_figure` at the same store, so the figure shows
  what the studio shows.
- **A store per panel** (optional): a panel with `save_path = "…"` in the manifest takes its runs from that store
  instead, relative to the manifest's folder like `csv` (a figure that combines runs of several stores, one store per
  panel; one panel still draws one configuration from one store). The store is checked when the manifest is read;
  `render_figure`'s `save_path` then only serves the panels without one (and needn't be a store if every panel has
  its own). Move such stores together with the manifest, or keep the relative path valid; the report records each
  panel's `store` and, for these panels, `save_path_in_manifest`.
- **Read-only:** `render_figure` computes nothing (computing is off: a missing run is an error) and its panels write
  nothing into the store (PDEStudioCore's conversion cache is off while the panels are drawn). This holds for the
  whole load of a panel: a blueprint that calls `set_compute!(true)` or `enable_cache!(true)` still gets a dry run and
  no conversion appended to a run file (both are switched off again before the run and before each load of run data).
  The page's own files go where `out` (or the manifest) says, also into the store if you put them there: keep them
  out of stores and source folders. The renderer can't keep a blueprint's Julia code from writing files itself.
- **The store is bound.** Every run of a panel is looked up in its store (its own `save_path`, or `render_figure`'s),
  for the whole load: a blueprint whose code points the save path at another folder (`set_save_path!`) fails the
  panel, naming both folders, before anything is read from the other one. The run files a panel resolved are checked
  to lie in its store's `data/` folder; the report, the digests and the checks after drawing use exactly these files.
- **All of a panel's runs, or none.** A run missing from the store, a run file that can't be read (a failed task of
  the run) or a stored run the CSV opened that isn't there fails the panel; in the studio these are left out with a
  warning, in a figure they never are. The report's run files are those the panel's run actually used.
- **What the CSV chose, or an error.** The panel shows the field, component, axes, comparison and line target its
  CSV names. A choice the data doesn't offer in the rendering session (a statistic that isn't registered, a
  comparison field that is gone) fails the panel instead of showing the menu's next entry. A comparison must be laid
  out as the CSV asks: every entry of *Compare Values* matched, and since this release the export records what it
  compared (`Metadata, General, compare_resolved`, with the error field setting `error_field`), so `all` fields must
  be the same fields again. The field u − u_ref (`:reference_error`) needs the session setting `set_error_field!`: each
  panel gets it from its CSV (on when the CSV shows the field, names it among the compared fields, or compares all
  fields and was exported with the setting on; off otherwise, whatever your session has), and your setting is back
  afterwards. A CSV exported before this release that compares `all` fields gets them without u − u_ref; a verified
  render (`verify`) then also requires the comparison its report recorded (the report's `compare`).
- **References are required.** A reference solution that can't be evaluated fails the panel (the studio leaves it
  out with a warning), and an interrupt while it is evaluated stops the render.
- **No empty panels.** Every plot of a panel must show at least one value that can be drawn: a plot with only axes
  (e.g. a transform whose values are all NaN, a missing axis choice, a comparison subplot that can't be drawn) fails
  the panel with the studio's reason; only the studio's data plots and External Series count, not reference slopes or
  other lines of the look, and so does an error logged while the panel is drawn (a legend or colourbar
  that can't be built). A particle cloud counts only with a marker that can be seen: a finite position, a marker size
  above 0, a colour that isn't transparent (also through the colour map: a map of transparent colours shows
  nothing) and a place in the view: the marker, with its size around its position, must reach into the axis' visible
  area (a marker crossing the edge counts). A cloud whose markers have size 0, whose colours are all transparent, or
  whose particles all lie outside the axis limits, is a plot with only axes. Every other data plot of a 2D axis must
  also show something inside the axis limits: a line or band with a segment in the view (a segment crossing the view
  between two points outside it counts), a heatmap or surface with a finite cell in it. Values outside the limits
  fail the panel with that reason and the limits ("all values lie outside the axis limits (x: 5.0…6.0, y: …)", for a
  cloud "all particles lie …"); a plot where only some curves are outside (a zoom) is drawn. Whatever can't be read
  (3D axes other than clouds, a value a log scale can't show) counts as shown. A single export (*Export*,
  `studio_export`) of such a plot is written, with the same reason as a warning.
- **The plot style the CSV names.** The studio falls back to the first style the data offers when a CSV asks for
  another (e.g. `:particles_3d` for 2D particles); a panel fails instead, naming both styles. A CSV without the
  `plot_style` row is drawn with the style the data gives, as before.
- **Each panel starts from your settings.** The window's mode, dimensions and number of parameter sliders, PDEStudio-
  Core's target module, statistic registry and conversion cache, the error field, computing and the blueprints
  confirmed in this session are taken when `render_figure` starts; every panel starts from them, and whatever its CSV
  or blueprint code changed among them is put back right after the panel (also after an error or an interrupt, which
  reaches the caller). After the render they are as they were, and the look presets are those of your save path.
  Other effects of a blueprint's Julia code (globals, method definitions, files it writes) are not undone: render
  figures whose blueprints you don't control in a separate Julia process.
- **Trust.** Loading a blueprint runs its Julia code, as *Load* does in the studio. Render only figures whose whole
  input tree you trust: the manifest, the panel CSVs, their blueprint folders and the files that code reads, the store
  and the render reports you verify against (a report is local provenance: it is checked for consistency, not
  authenticated). Paths may lead out of the manifest's folder (`../`, symbolic links): the tree is movable, not
  confined. Reports, warnings and error messages contain absolute paths (project, store, panels, modules); they are
  not sanitized for publication.

### Page width and scale

Each panel keeps the size it has in the studio: its axis size (*Plot Width/Height* or the export setting `axis_size`),
fonts and layout, so a panel is never reflowed and its text is never shrunk separately. `render_figure` lays the panels
out at that size and then scales the **whole page uniformly** to the manifest's width:

- Makie's unit is 1/96 inch (a 96-dpi pixel); the scale is the page width divided by the laid-out width. Gaps,
  margins and tags are page lengths, so they come out at their size on the page.
- The PNG is the page width at `dpi`, rounded to whole pixels; the PDF page is rounded to whole points (1/72 inch),
  e.g. 17 cm = 481.9 pt gives a page of 482 pt (`pdf_page_pt` in the report). The SVG gives its size as unitless CSS
  pixels (1/96 inch, 4/3 per point), rounded to whole pixels: 300.6 pt gives `width="401"`, not the report's 301 pt.
  The laid-out page has a whole number of units, so up to 1/96 inch (before scaling) of extra space can appear at the
  right and bottom edges.
- The report records the scale, the page size in cm and pt and the rounded PDF and PNG sizes.
- **Markers** of the particle and table styles scale with the page like fonts and line widths: a marker of 8 pixels
  in the studio is 8 units of the panel, so `8 · scale` units on the page. Markers in particle spacings
  (`marker_unit = :spacing`) are lengths of the data and keep their size relative to the axis.
- **Rasterised plots.** With the export's `rasterize` (Files → Settings, or `studio_export(...; rasterize = 3)`) a
  panel's plots are images in the PDF and SVG, drawn at `rasterize` pixels per panel unit; on the page that is
  `96 · rasterize / scale` dpi. The report records `rasterize` per panel (0: drawn as vectors) and, when it is on,
  that resolution as `raster_dpi`, so a cloud of many particles has a known resolution in the PDF. The PNG is drawn at
  `dpi` either way.
- **Text at the page edge.** Makie's layout doesn't count the half of an end tick label that overhangs the plot area
  sideways, so with the default `margin = 0` the last x tick label of the rightmost panel (or a label's glyphs) could
  reach over the page's edge and be cut. After the page is fitted, every visible text of the page is checked against
  its edges; where one reaches over, the margin on that side is widened by as much (the page keeps its width, the
  panels get a little smaller) and the page is laid out again. The report's operations list it ("page margin widened
  for text reaching over the page edge: right +2.76 pt"). A page whose texts lie inside (e.g. with a `margin` that
  holds them) is drawn exactly as before. Text still over the edge after the last fitting step fails the render
  ("reaches over its edge", repair: set `margin`).
- **Minimum scale.** Without `min_scale`, a scale below 0.5 (the panels' text at less than half its size) is warned
  about, in the log and in the report, and the page is rendered. With `min_scale = Y` in `[figure]` (a number in
  (0, 1]) a scale below `Y` is an error instead: "page scale X is below min_scale Y: widen the page or shrink the
  panels' window size", with a repair hint, and nothing is written; at or above `Y` the page renders without the
  warning and the report records `min_scale`. To repair, give the panels a smaller axis size (e.g.
  `axis_size = (7, :cm)` for a two-column page) and export them again, or widen the page.
- **No room.** If the margins and gaps across the page already take its width, or the tags (their font size is a page
  length) leave no room for the panels, the render fails before drawing the page ("leaves no room for the panels",
  with a repair hint) instead of shrinking the panels towards nothing; so does a layout that doesn't settle on the
  width.
- **Blank images.** A PNG of a single colour fails the render; a PDF- or SVG-only render isn't checked that way. Each
  plot of a panel must show a value (see *No empty panels* above), but a panel's pixels aren't inspected one by one.

### Tags

A panel's `tag` is drawn at the **outer top-left corner of its cell**: left of the plot area, over the region of the y
labels and tick labels, and above the plot area, beside the title (the region Makie calls the cell's `TopLeft()`
corner). It starts at the left edge of the panel's labels; the plot areas of the page are aligned, so in a column where
another panel has wider labels it starts a little to the right of the page margin. A panel narrower than its (spanned)
cell is centred, and its tag stays in the panel's own corner.

The corner grows where the tag needs more room than the labels and the title: a wide tag widens the space left of the
plot area, a panel without a title gets room above it. A title wider than its plot area reaches into the corner: the
tag is then lifted above the title (the corner gets the title's height more; listed in the report's operations). A
tag that still lies on text (e.g. a title of a neighbouring panel) fails the render with a repair hint. So a tag never
covers a title, an axis label or the plot, and
the plot areas of a row stay aligned whether all, some or none of its cells have a tag. The tags are page lengths
(`tag_fontsize` in pt on the page), so the scale doesn't shrink them, and they are part of the laid-out width: the page
width stays exact. The report gives each tag's box (`tag_box`, in units of the page figure from the bottom left, like
`first_axis_box`).

### Shared legends and colourbars

By default every panel keeps its own legend and colourbar. When several panels show the same legend (the same methods
in the same styles) or the same colourbar (the same quantity, colour map and range), the manifest can share it: one
copy is drawn for all of them, at an edge of the page or in a cell of its own. Sharing is a page operation: it never
changes a panel's scales, limits, colour ranges or styles (no common range is computed, nothing is recoloured), and it
is allowed only if the members' guides already agree.

For a page with four panels `a` to `d` (two columns), e.g.:

```toml
[[guide]]
id = "methods"          # a name for the guide, unique (used in messages and in the report)
kind = "legend"         # "legend" or "colorbar"
members = ["a", "b"]    # panel ids, at least two; the first one is the source of the drawn copy
edge = "bottom"         # "right", "left", "top" or "bottom" of the page ...

[[guide]]
id = "u"
kind = "colorbar"
members = ["c", "d"]
row = 2                 # ... or a cell of its own (row, col, optionally rowspan, colspan), like a panel's
col = 3
collapse = true         # optional: give the space of the members' hidden colourbars back (default false)
```

- **Placement.** At the right or left edge the guide gets a column of its own outside the panel grid, spanning the rows
  of its members (a colourbar is as tall as their plot areas); at the top or bottom a row, spanning their columns. There
  it is drawn vertically (right, left) or horizontally (top, bottom); in a cell it keeps the source's orientation. A
  legend at an edge must fit the columns (top, bottom) or rows (right, left) it spans: one that is longer is wrapped
  into more rows (or columns) of entries until it fits (listed in the report's operations), and one that doesn't fit
  even with one entry per row fails the render before anything is written. A cell must be free (no panel, no other
  guide) and counts like a panel's cell (no empty rows or columns). Two guides at the same edge must not span the same
  rows (or columns).
- **The drawn copy** is the first member's guide with all its attributes (fonts, sizes, ticks, title, entries, colour
  map, range, label), placed as above. The members' own guides are hidden.
- **Plot areas stay as they were.** A hidden guide keeps its space in its panel: every panel is laid out exactly as
  it is without sharing, so its plot area has the same size and the same place within the panel, and the panel's
  pixels outside the hidden guides are the same. The page gains the row or column of the shared guide, like a tag, and
  the uniform scale accounts for it: the page width stays exact. Space where a panel's own colourbar or detached
  legend was stays empty: that is the price of drawing every panel unchanged (a legend inside the plot area takes no
  space). At scale 1 the plot areas keep their size exactly; since the
  page is a whole number of units, they can move by less than a unit (1/96 inch before scaling) when the shared guide
  changes the page's rounding.
- **`collapse = true` gives the space back.** The members' hidden guides are taken out of their panels' layouts, and
  the row or column a detached legend or a colourbar had to itself goes with the gap beside it: no empty band is left
  where the own guide was. The plot areas keep their size (in the panels' units) and limits but move (a legend row
  above them: they start higher; a colourbar column beside them: the panels come closer, and with the same page width
  the page scale grows). The drawn copy at an edge keeps the gap the members' guides had to their plot areas (so a
  colourbar doesn't touch the plots, also with `colgap = 0`). A legend inside the plot area took no space, so collapsing it changes nothing. Without the
  key (or with `false`) the space is kept, as described above. If only some panels of a row are members, their plot
  areas may no longer line up with those of the others. Panels that come closer may bring facing texts together (a
  long last x tick label reaching under the next panel's first one, a long y label of the right panel crossing the left
  panel's tick labels): texts of two panels whose glyphs touch on the page fail the render (with any guides, not only
  collapsed ones), with a `colgap` (or `rowgap`) that separates them in the repair hint. The check measures the ink of
  each glyph (rotated texts such as y labels included), not the text's box: the font's line height and blanks (a
  label padded with spaces) don't count, and glyphs closer than half a unit count as touching. Lines of LaTeX labels
  (fraction bars) aren't measured, and texts of one panel aren't compared with each other.

**When guides agree.** The checks read the guides as the panels drew them, not the options in the CSVs:

- *Legends:* the same ordered entries: what each stands for, the labels, the title, and the glyph of every entry
  (line colour, width and style, marker, size), plus the legend's text style. A method entry stands for its method;
  an External Series entry is identified by its label alone (its data is embedded in the CSV and not compared), so
  two panels whose series of the same label and glyph show different samples share one entry. Label equality alone
  is not enough for methods.
- *Fonts* (of entries, titles, tick labels) are compared by family, style and the bytes of their file, not as loaded
  objects: panels with the same font file (`axis_general.font` = a path; it is read again for each panel), or copies
  of one file in different places, agree; different files of one family (e.g. Latin Modern Roman 10 and 12) don't.
  A legend refused for a glyph names the element and attribute that differ ("glyph of entry 1 (\"Euler\"): attribute
  `labelfont` of its LineElement: font … (file …) vs font … (file …)").
- *Colourbars:* each member draws exactly one continuous colourbar, and they agree on the shown field and component,
  the effective colour range (a fixed `color_range` or, if automatic, the range of the data, which must then be equal),
  the norm (colour scale) and its parameters, the colour map (compared as colours, so `:viridis` matches its colour
  list), clipping, the label (with its unit: different labels are different quantities) and every other drawing
  attribute; the drawn plot's colour range, map and scale are compared as well (for a cloud of the 1D or 2D scatter
  style: its scatter's).
- A panel that is a comparison grid (several subplots: its guides belong to its subplots) or shows categories (a
  categorical legend) can't be a member; a member without a legend (or colourbar) is refused.

**Errors, never a silent fallback.** Unknown member ids, a member listed twice, a single member, a panel in two guides
of the same kind (a panel has one legend and one colourbar; it may share its legend and its colourbar in two different
guides), an unknown kind or edge, no placement or both, a cell on a panel or overlapping guides refuse the manifest
before anything is drawn. Guides that disagree are found after the panels are drawn and fail the render before
anything is written: "figure fig.figure.toml: shared guides refused (nothing was written): guide "u": the colourbars
of panels "c" and "d" disagree in colour range: [0.0, 1.0] vs [0.0, 2.0]", with a repair hint (make them agree in the
studio and export the panels again, e.g. set the same `color_range`, or remove the `[[guide]]`). An edit of one panel
that breaks the agreement makes the next render fail in the same way; earlier output stays as it was.

### Errors and the render report

The files are written into a temporary folder and moved into place only after every panel was drawn: when anything
fails, earlier output stays as it was. Each file is renamed into place, the report last; if a move fails, the files
already moved are put back as they were (only files this render put there: one another writer put at a name in the
meantime is left alone). If putting back fails as well, the previous files are kept in the temporary folder
(`.render_figure_*` beside the output), which is then not removed, and the error names them and both errors: copy them
back by hand. (This is per file: a process killed in between can leave a mixed set.)
The destinations (`<out>.png`, …, `<out>.render.toml`) are checked before anything is drawn and again before the
move: a folder, a symbolic link, a special file (a pipe, a device) or one of the figure's input files at a
destination is refused, as is an output folder that is a file; nothing is removed or written then. The output name is
the manifest's path without `.figure.toml` (`fig.png.figure.toml` gives `fig.png.png`), or `out` without a `.png`,
`.pdf` or `.svg` ending; an empty name is refused. A page whose PNG would be less than 1 or more than 32767 pixels
wide or high, or whose page is less than 1 pt or more than 14400 pt on a side, fails before an image is written. A failing panel gives an error with its id, its CSV and a repair hint, for
example runs missing from the store or that can't be read (pass the right `save_path`), a plot style the renderer
doesn't support yet, changes pending in the CSV, a choice of the CSV the data doesn't offer, a plot with only axes, or
a blank image. A page scale below the manifest's `min_scale` fails as well, with a
message about the page (no panel is at fault) and a repair hint.

The report `<out>.render.toml` describes the render: the manifest, store, outputs (each image's `format`, file name
`path`, `bytes` and `sha256`) and the applied page operations; per
panel its resolved CSV, cell, tag (and the box it landed in), plot style, the blueprint (folder and digest of its code), the run files resolved in
the store (names and sizes), the warnings logged while it loaded and where its first axis landed on the page; and the
versions (and paths) of the PDEStudio, PDEStudioCore, Makie and CairoMakie modules that drew it, not those listed in
an environment's manifest. Rendering in the project environment you check with gives the same result. Each panel also
records its first axis's limits (`first_axis_limits`, `[x_lo, y_lo, x_hi, y_hi]`) and its colour range
(`color_range`, if it has a colour plot: a heatmap, surface or a scatter coloured by its values; a categorical cloud
has none), and its rasterisation (`rasterize`, and `raster_dpi` when it is on; see *Page width and scale*). A panel
drawn with an equal aspect (`axis_general.aspect = :equal`, see the rendering guide) has `aspect = "equal"`: its
height follows its limits, so the panels of a row can differ in height (each is centred in its cell). Each shared
guide gets a `[[guide]]` entry: its id, kind, members, the
source panel, the placement (edge or cell, with rows and columns), the hidden guides (`removed`, with their boxes
`removed_boxes`; with `collapse = true` the entry has `collapse = true` and no boxes, the hidden guides have no place
any more) and the box of the drawn copy (`box`, with its tick labels and label); the applied operations list
it too. `first_axis_limits` has six values (`[x_lo, y_lo, z_lo, x_hi, y_hi, z_hi]`) for a 3D axis.

### Digests and verification (release builds)

While you work on a paper, paths stay live: edit a panel, export it, render again; nothing needs rehashing. For a
release build (the figures you submit), the render report can also fingerprint the inputs, and a later build can be
checked against it.

- **`render_figure(path; digests = true)`** adds a `[digests]` table to the report: the SHA-256 and size of every input
  file, each listed once with its `role` (`manifest`, `csv`, `blueprint`, `run`, `font`), the panels that use it and its
  `path`, relative to the manifest's folder (`base = "manifest"`: the manifest, the panel CSVs, the files of their
  blueprint bundles: `blueprint.csv`, the configuration's source and the files it includes as PDEStudioCore records
  them; a file the code reads otherwise (`read`, a data file, package code) is not an input of the figure) or to the
  store's `data/` folder (`base = "store"`: the run files the panels actually resolved; those of a panel with its
  own `save_path` are relative to the manifest's folder, `base = "manifest"`), or absolute (`base = "file"`: a
  font file a panel names in `axis_general.font`, fingerprinted before the panel is drawn; installed fonts by name and
  Makie's theme are not files of the figure and not fingerprinted). A font file a panel CSV names that is gone fails the
  panel (the studio would draw the default font), also when an earlier render of the session cached it. Every panel also gets `csv_sha256`, a `sha256` per run file, its blueprint's `files` and its
  `font_files`. The report says `report_version = 3` (4 when a panel has its own `save_path`; older PDEStudio
  versions refuse such a report as newer) and `digests = true` in `[render]`. The manifest is read once: the
  bytes drawn are the bytes fingerprinted.
- **What the digests cover.** One entry per file (by its normalized path; a file several panels use is listed once,
  read once before and once after drawing). The one exception: a run file that one panel takes from its own
  `save_path` and another from `render_figure`'s store (the same folder) has one entry per base (`manifest` and
  `store`), each panel's under its own; the file is still read once before and once after drawing, and verification
  checks both entries. A run file is hashed right after the first panel using it was drawn;
  until then only its time stamp, size and inode from the start of the render are compared, so a change undone in
  between, or a change in place that keeps size, inode and time stamp, can't be seen. Not covered: the Julia code and
  packages that draw (the report lists their versions), installed fonts and Makie's theme, and files a blueprint reads
  by other means.
- **These are file-change fingerprints**, not fingerprints of what is plotted. Any byte counts: a panel CSV exported
  again with the same settings differs (its time stamp row), and a whole run file is hashed, so a conversion that
  PDEStudioCore cached into it (`enable_cache!`) changes its digest although its values are the same. A digest says
  *that* a file changed, not what. Hashing reads every run file of the figure, which takes time for large stores.
- **A file changing during the render** fails it (with `digests = true`): the inputs are read before drawing (run files
  right after their panel is drawn, with their time stamps, sizes and inodes from the start of the render) and again
  after drawing; a difference lists the files with their digests before and after, and nothing is written. This
  catches changes, it doesn't freeze the inputs: for a strict release, render from a store and tree nobody writes to.
- **`verify_figure(path; report, save_path)`** checks a manifest against a report **without rendering** (a missing
  manifest is an `ArgumentError`, any other missing file is drift): it reads the files the report lists, resolved
  relative to the manifest as it is now and to the store `save_path`, and compares digests and sizes. Nothing is drawn
  or written, and an open studio is left alone. It returns a `FigureVerification` (`ok`, `drift`, `notes`); printing it
  lists each differing file:

  ```text
  figure f3.figure.toml differs from its render report paper/figs/f3.render.toml in 1 of 36 files:
    - csv ../heat.csv (/home/me/paper/heat.csv):
        expected sha256 e2a14cb8… (6905 bytes)
        observed sha256 f941ce42… (6906 bytes)
    repair: if the changes are intended, render again with `digests = true` (without `verify`); …
  ```

  A missing file is `observed missing`. A tree moved to another folder (manifest, CSVs and blueprints together, and
  the panels' own stores if their `save_path` points into it) is compared by content and passes; the move, another store and other package versions are listed as `notes`, which
  don't fail the check (the versions of PDEStudio, PDEStudioCore, Makie and CairoMakie are information: the digests
  check the files, not the code that draws them). A report without digests, or of a newer report version, is refused
  with an `ArgumentError`, and so is a malformed one, before any file it names is opened: a `report_version` that
  isn't a whole number, entries of unknown roles or with the wrong base, absolute paths (but for font files), paths
  leaving the store's data folder, a file listed twice, a panel's file without an entry, an entry of no panel, an entry
  whose role or panels differ from the panels' use of it, a panel's `csv_sha256` or run file `sha256` that isn't its
  entry's, a panel without run files, `render.digests` not `true`, a version 1 report with digests, a version 3 report
  without outputs, or panels other than those of the manifest it fingerprints (checked first, before any other file
  the report names is read). A CSV path written with `..` in the manifest (`../paper/heat.csv` beside it) is resolved
  against the folder the report recorded. Reports of version 2 (without output digests) are still verified.
  In version 4 reports each panel's `store` must be recorded and be the folder its `save_path_in_manifest` names from
  the recorded manifest folder (or the render's store for a panel without one), a panel lists each run file once, and
  the manifest's `save_path` of every panel must be the report's `save_path_in_manifest` (both present or both
  absent, the same folder): a report whose stores were redirected doesn't describe the manifest. The copies a version
  4 report holds must agree as well: `render.store` and `digests.store` (the render's store), `render.manifest` and
  the recorded manifest folder, and each run file's `sha256` and `bytes` in its panel with its digest entry. A link
  before `..` is judged on the path as the manifest spells it (`via/../runs`), not on the report's spelling. The run files of a
  panel's own store are looked up where its `save_path` leads from the manifest's folder now, as a render would read
  them: a recorded path that now leads elsewhere (a tree moved away from a store named as `../old/runs`) is drift
  ("not the file the panels read now"), also when the files there are unchanged.
- **`render_figure(path; verify = report)`** (or `verify = true` for `<out>.render.toml`) runs that check first and
  fails before drawing on any drift; after drawing it checks once more against the same report (read once), and the
  input files the render used must be exactly those the report lists (a run file the report lists that the panels no
  longer use, or a new one, fails it). It also writes a report with digests.
- **Accepting an edit** is a render with `digests = true` and without `verify`: its report replaces the old one only
  once the render succeeded (a failing render leaves the old report and images as they were).

### Several figures: `render_figures`

`render_figures(folder; save_path, formats, digests, only_stale)` renders every `*.figure.toml` below a folder (hidden
folders skipped; or a list of manifests) one after the other in the current Julia process, each next to its manifest. A
failing manifest doesn't stop the others; its earlier output stays as it was. It prints a table and returns it, with the
number of failures and an `outcome` (0 if none failed, 1 otherwise) for a build script's exit code; it never exits
itself.

```text
manifest        status    seconds  error
f1.figure.toml  rendered      2.7
f2.figure.toml  skipped       0.0  (up to date)
f3.figure.toml  failed        3.1  figure f3.figure.toml: page scale 0.406 is below min_scale 1.0: …
3 manifests: 1 rendered, 1 skipped, 1 failed
```

With `only_stale = true` (it needs `digests = true`) a manifest is skipped when its report lists every output in
`formats` with the size and SHA-256 the file has now (an image overwritten, emptied or never published by that report is
stale) and the report's input digests still match its files (as `verify_figure` checks); everything else is rendered,
also when the report is of version 2 or can't be read. A rerender accepts the inputs as they are now and replaces the
report: `only_stale` is for rebuilding, not for checking that nothing changed. Manifests of a batch whose outputs would
land on the same files (the same manifest reached through a linked folder) all fail before anything is written; a
manifest whose output folder can't be checked (no permission to read it) fails alone, the others are still checked
and rendered; a manifest given twice is rendered once.

**A release build**, for example:

```julia
using PDEStudio
r = render_figures("paper/figures"; save_path = "/data/runs", digests = true)   # once: images and reports
# … later, before submitting: first check the kept reports without rendering (a rebuild would accept changes) …
v = verify_figure("paper/figures/fig3.figure.toml"; save_path = "/data/runs")
v.ok || (show(stdout, MIME"text/plain"(), v); exit(1))
# … or rebuild what changed, accepting the changes (then exit with the batch's outcome)
r = render_figures("paper/figures"; save_path = "/data/runs", digests = true, only_stale = true)
exit(r.outcome)
```

Render in the same project environment you check with; the report records the versions that drew each figure. A
changed package version is a note, not drift: after changing the environment, rebuild without `only_stale`.

### Recipes

**Aligning the plot areas of a row.** A panel's own legend (or colourbar) takes room in its cell, so in a row whose
panels have legends of different widths the plot areas don't line up. Either share the legend: a `[[guide]]` of kind
`"legend"` at an edge of the page or in a cell of its own (*Shared legends and colourbars*; with `collapse = true`
the members give the room of their hidden legends back), or put each legend inside its plot before exporting the
panel (*Legend* `top` with *Legend Placement* `right`: `studio_set!(:legend_base => :top, :legend_add => :right)`).
Anything else (a legend of one panel placed beside another) needs a script of its own.

**Colourbar gap.** The space between a plot and its colourbar is the look option `colorbar_gap` (*Axis General*,
in px, default 16). On 3D plots it is measured from the box the axis is fitted into, so the default gap looks wide
there; set a smaller one, or a negative one to move the colourbar closer, before exporting the panel:
`studio_option!(:axis_general, :colorbar_gap, 4)`. It is stored in the panel's state file like any look option.

**A preset per journal.** PDEStudio ships no journal styles; keep one look preset per journal in the project instead.
A look preset is a state file, and a hand-written one may hold only the rows it sets, so applying it changes
nothing else (not the plot style, the labels or the camera). Put it into the presets folder of the save path,
`<save path>/Presets/jcp.toml`:

```toml
[meta]
format = "pdestudio-state"
version = 1

[metadata.Preset]
description = "J. Comput. Phys.: 7 cm × 5 cm axes, 8 pt text, PDF"
type = "visual"

[ui.axis_general]
font_size = 10.7        # 8 pt in the PDF (a unit is 0.75 pt)
title_size = 10.7
label_size = 10.7
ticklabel_size = 9.3    # 7 pt
font = "default"

[ui.plot_style]
line_width = 1.33       # 1 pt

[ui.export]
axis_size = [7.0, 5.0, "cm"]
save_formats = ["pdf", "png"]
```

Apply it to each panel before exporting it: `set_plot_preset!(:jcp)` (or *Files → Look → Presets ›*), then
`studio_export("panel_a")`. Built-in presets and hand-written ones are incremental; start from the default look
(`set_plot_preset!()`) if an earlier preset set other options. Keep the file under version control with the paper.

**A figure of tables only** (values from a paper or a measurement, no simulation): the studio plots a configuration,
so make the table one. A one-line solver returns the table as 1D grid data, one method per table:

```julia
table_data(p) = create_sim_data(collect(Float64, p[:xs]), collect(Float64, p[:ys]), p)
cfg = SimulationConfig(create_param_dict(:xs => [16, 32, 64, 128], :ys => zeros(4), :sim_func_name => :table_data),
                       create_method_dict(:SL7  => create_param_dict(:ys => [2e-2, 5.1e-3, 1.3e-3, 3.2e-4]),
                                          :MOOD => create_param_dict(:ys => [3e-2, 4e-3, 5e-4, 6.5e-5])), [:SL7, :MOOD])
launch_plotter(cfg; style = :scatter_lines)
set_label!(:x, "N"); set_label!(:Solution, "L¹ error")
studio_option!(:x_axis_1d, :log_scale, true); studio_option!(:y_axis_1d, :log_scale, true)
studio_rates()                        # the observed orders, as for computed errors
studio_export("table_panel")          # a panel state file for render_figure
```

As for any solver, define `table_data` in a file of the configuration's sources, so the panel's state file can run it
again elsewhere (see *Blueprints and Realizations* in [File Operations](file_ops.md)). Tables of more than 100 points need
`set_resolution!(:x, length(xs))`. To draw a few published values next to computed ones instead, use External Series
(`studio_add_series!`).

### Limits (version 1)

- **Plot styles:** lines (1D, also comparison grids, blueprints and stored runs), flat heatmaps and heatmap
  surfaces, and the particle and table styles 1D scatter (`:scatter_1d`), 2D scatter (`:scatter_2d`, also with
  markers in spacings or categorical colours) and scatter lines (`:scatter_lines`, particles or a table of points
  joined by lines); other styles (3D clouds, contours, volumes, …) are refused with a message until their fidelity
  is tested.
- **Shared guides** only as described above: no common colour range, no shared axes or limits across panels, no
  sharing of comparison grids or categorical legends; the members' own guide space stays empty unless the guide
  has `collapse = true`.
- `render_figure` uses a studio of its own and refuses to run while a studio window is open (close it with
  `reset_plotter!()`, or render from another Julia process). Panels are drawn one after the other, and so are the
  manifests of `render_figures`. The settings the renderer changes are process-wide while it runs: don't use the
  studio or PDEStudioCore from another task meanwhile, and don't render to the same output name from two processes
  at once (files are published one by one, so two renders can leave images and report of different runs).
- **Resources.** Manifests, CSVs and reports are read whole and every run file of a digested figure is hashed: very
  large inputs take time and memory before a batch can report a per-figure error.

```@docs
render_figure
verify_figure
render_figures
PDEStudio.FigureVerification
```
