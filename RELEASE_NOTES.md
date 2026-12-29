# Release notes

Short notes for each release: what to check before upgrading and what is new. The [changelog](CHANGELOG.md) has the
full list. PDEStudio reexports [PDEStudioCore.jl](https://github.com/industrial-math/PDEStudioCore.jl), which runs and
stores the simulations; each note says when a release needs a newer one. Before 1.0 a minor release may break.

## Unreleased

## 0.9.9 - 2026-12-29

- Changed pictures: markers in particle spacings (`marker_unit = :spacing`) use the nearest-neighbour distance of the
  drawn particles; squares of size 1 now tile without seams, and the axis limits include the half square at the
  border. Pictures made with `:spacing` since 0.9.7 get markers a few per cent larger and slightly wider limits; one
  that needed a size such as 1.05 or 1.3 to close the seams can go back to 1. A cloud that doesn't fill its box gets
  its real spacing (before possibly much larger or smaller markers).
- New: switching to `:spacing` with a `marker_size` above 3 (the pixel default 8) warns; the size isn't changed.
- Changed pictures: the default colours are `[(:black, 0.8), :blue, :teal, :darkgoldenrod, :deeppink, :saddlebrown]`
  (no yellow, legible on white, apart for colour-blind readers). New sessions with three or more curves look
  different; state files and presets keep their stored colours.
- New: `studio_data(p).series`, and External Series in `studio_rates` and `studio_export_data` (a paper's errors get
  their observed orders like the study's).
- Stricter: `render_figure` refuses a panel in which a plot's lines, bands, heatmaps or particles all lie outside the
  axis limits, and says so with the limits; `studio_export` writes such a plot with a warning. Check limits kept from
  an earlier plot.
- `reset_plotter!()` only closes the window (options, limits, labels and External Series stay, as before; its info
  line said otherwise). Use `reset_manager!()` between two panels of a script.

## 0.9.8 - 2026-12-28

- New: `studio_option!(:axis_general, :aspect, :equal)` (or *UI → Axis General → aspect*) draws 2D plots with equal
  units on x and y; exports keep the axis width and take the height from the limits. Old state files draw as before.
- New: the axis options `ticks` and `tick_labels` set tick values and relabel some of them (e.g. `Dict(1000 => "∞")`
  for Kn = ∞ run at a stand-in value). Old state files draw automatic ticks as before.
- New: `render_figure` draws panels in the 1D scatter, 2D scatter and scatter lines styles (particles and tables);
  clouds can share a colourbar. The render report gains `rasterize` (and `raster_dpi`) per panel.
- Changed pictures: titles, labels and legend entries composed of names that are math as a whole (`$t$ = 0.25`) are
  drawn as mixed text and math where that is safe (set in the math font), else as text.
- Changed: External Series are drawn in the order added (legend, colours, markers), kept in the new look key
  `series_order`; files written before it draw their series alphabetically, as before.
- Changed pictures: 3D axes take the `tick_format` and `scale_offset` of their axis scope (before, they drew Makie's
  labels) and draw ticks of one's own only inside their limits; log insets keep their own powers-of-ten labels when
  the main axis has `tick_labels`. A state file with a 3D `tick_format` or with insets and `tick_labels` can draw
  other labels than before.
- Changed: with `axis_general.aspect = :equal` in a comparison grid, `last_export_axes`, the status line and the
  render report's `first_axis_box` give each plot's drawn area instead of the row's cell; a figure rerendered from
  such a state reports other dimensions (the picture is the same).
- Changed: `tick_format` is checked when set; an invalid one (`"{"`, `"{:d}"`) is refused, and one kept by an older
  file draws the automatic labels.
- New: figure panels can name their own store (`[[panel]] save_path`, relative to the manifest); reports of such
  figures are `report_version = 4`, which older versions don't read.
- Changed: `render_figure` now fails a panel whose blueprint points the save path at another store, and pages whose
  panels' texts touch (their glyphs, also rotated y labels: e.g. facing tick labels after `collapse = true`; the
  error suggests a `colgap`), and panels whose particles all lie outside the axis limits; computing
  and the conversion cache stay off for the whole load of a panel, also when its blueprint switches them on.

## 0.9.7 - 2026-12-27

- Fixed: a long legend at the top or bottom is wrapped into rows instead of being cut off (window and exports);
  exports with such a legend get taller (or wider), the axes keep their size.

- Changed: with `marker_unit = :spacing` a `marker_size` of 1 is now a marker one spacing across (circles about 1.42
  times larger than in 0.9.5–0.9.6); use about 0.7 to keep an old picture.
- Changed pictures: grid data with fewer points than the display resolution (100 per space axis) is drawn at its own
  points instead of interpolated to 100 (coarse heatmaps show their cells, tables keep their points). State files
  written before keep their resolutions exactly and draw as before; set the resolution with `set_resolution!` to get
  the old interpolation in a new session. Finer grids on uneven axes warn that they are resampled.
- Changed pictures: a name given with `set_label!` or an External Series label that is math as a whole (`$\xi$`) is
  drawn as math in the default axis and colourbar labels and the legend, as the `labels` options are; composed texts
  stay text.
- Fixed: `launch_plotter(files)` and `set_sim_config!(files)` take any vector of paths (e.g.
  `filter(!isnothing, s.files)`); a `nothing` entry is refused with a clear message.
- Changed pictures: after `set_plot_preset!(:publication)` the labels of 3D axes keep their default distance (they sat
  on the tick labels); `:compact3d` pulls them in when wanted.
- Figures with `margin = 0` (the default) change slightly: text that reached over the page's edge (typically the last
  x tick label at the right) is no longer cut; the margin on that side is widened by as much, so the panels come out a
  little smaller on a page of the same width. The report lists it under `operations`. Set `margin` to keep a fixed
  layout.
- New: `collapse = true` in a `[[guide]]` removes the empty band that the members' hidden legends or colourbars left
  in their panels.

- Fixed: a shared legend or colourbar (`[[guide]]`) of panels whose font is a font file is no longer refused;
  legends that really differ are refused with a message naming the attribute and both values (fonts with their files).

## 0.9.6 - 2026-12-26

- New: `render_figure("fig.figure.toml")` composes a page of exported panel CSVs (a small TOML manifest gives the
  page width, cells and tags) into a PNG/PDF of exact width, with a render report; see *Publication Figures* in the
  docs. Lines and heatmaps (flat and surface) are supported so far. Set `min_scale` in the manifest to make a page
  that would shrink the panels too far an error; tags sit at each cell's top-left corner. Panels whose legends or
  colourbars agree can share one (`[[guide]]` in the manifest); a requested sharing that doesn't fit is an error.
  For release builds, `render_figure(...; digests = true)` fingerprints the inputs in the report,
  `verify_figure` / `render_figure(...; verify = true)` check them against it, and `render_figures` renders a folder of
  manifests in one go (`only_stale = true` skips the up-to-date ones). A figure panel never silently differs from its
  CSV: a field the data doesn't offer in the rendering session (e.g. a statistic not registered there), a run that is
  missing or unreadable, or a plot with only axes is an error, where the studio would warn and show something else.
  A shared legend at a page edge that is too long is wrapped into rows (or columns) of entries, and a tag beside a
  wide title is lifted above it; the report lists both. Exported state CSVs get two new metadata rows
  (`error_field`, `compare_resolved`) that figures use to check comparisons; older versions ignore them. A figure
  panel gets the error field setting from its CSV, not from your session.
- Changed: exports and new presets write their state as **TOML** (`profile.toml` next to `profile.png`,
  `Presets/<name>.toml`) instead of CSV. CSV files keep loading unchanged; to write CSV as before set
  `PDEStudio.DEFAULT_STATE_FORMAT[] = :csv` (e.g. in `startup.jl`). `convert_state_file` converts between the two
  formats without loss; scripts that expect `<name>.csv` after an export need that setting or the new name. When you
  edit a TOML state file by hand, keep the `[types]` entries with their values (copy and rename them together): a
  Symbol or `Float32` parameter without its entry reads as text or `Float64`. A file a CSV can't hold with its types
  (a `UInt64` parameter, a `Float32` look option) isn't converted to CSV. An export named `<name>.figure.png` is
  refused (`<name>.figure.toml` is a figure manifest's name), and no export or preset overwrites a TOML file that isn't
  a state file. See *File Operations → State files* in the docs.

## 0.9.5 - 2026-12-25

- New: 1D curves can be drawn transformed (relative change, its absolute value, difference, ratio to a method, …)
  with `studio_option!(:y_axis_1d, :transform, …)` or *UI → Y Axis (1D)*; the runs are not changed. State CSV files
  get two new rows (`UI, y_axis_1d, transform` and `transform_reference`); older PDEStudio versions ignore them and
  draw the curves untransformed.
- Particle pictures: markers in particle spacings (`marker_unit = :spacing`), categorical colours with a legend
  (`categorical = true`, names by `set_value_label!`) and a clip of 3D particle plots (`studio_clip!`). New look keys
  in `UI, plot_style`; files written before load as they were drawn.
- 3D plots: the axis labels sit further from their axes (60 px for x and y, 65 for z) so they no longer cover the
  tick labels, and the colourbar is 30 px closer to the plot. The new option `axis_general.colorbar_gap` sets that
  space (also negative). Looks saved before keep their label distances; set `label_offset_3d` (and the z axis'
  `label_offset`) to the new values to get them.
- New: zeros on log axes of 1D plots can be shown with a floor (`studio_option!(:y_axis_1d, :log_floor, 1e-16)`) or
  a symlog scale (`:symlog => true`, `:linthresh`), also on *UI → X/Y Axis (1D)*. State CSV files get three new rows
  per 1D axis (`log_floor`, `symlog`, `linthresh`); files without them draw as before.
- External Series can have their own look (markers only, line only, marker, sizes, line style) and error bars, and
  a CSV table's columns can be chosen by name (`studio_add_series!(path; x = :t, y = :CD_cv, errors = :err)`, or the
  `csv_*` rows of *UI → External Series* before **Load**). The look stores them in new keys of the UI scope `series`;
  older PDEStudio versions ignore these keys (they draw the series with the common look, without error bars).
- Labels enclosed in dollar signs (`$\delta$`) are drawn as math, also when read from an export CSV or a look preset
  (they showed the dollar signs). A plain-text label that begins and ends with `$` now needs a space at one end.
- New for publication figures: the font of the plots (`studio_option!(:axis_general, :font, "Liberation Serif")`,
  installed fonts only) and the axis size of an export in cm (`studio_export(name; axis_size = (8.5, 6.0, :cm))`).
- **New:** open stored runs (`.jld2`) in the studio as one configuration, one method per file, with computing off:
  `launch_plotter(files)`, `set_sim_config!(files)`, or Load / drop of the files. Needs the PDEStudioCore release that
  has `config_from_files` (after 0.12.3); with an older one PDEStudio says that a newer PDEStudioCore is needed.

## 0.9.4 - 2026-12-09

- An export while *Run Simulation* is pending is refused, and an export whose CSV can't be written or whose plots
  can't be drawn fails: `studio_export` throws instead of writing an incomplete export.
- Exporting a name ending in `.csv` writes the plotted numbers to `<name>_data.csv`; it no longer overwrites the
  state CSV of the export `<name>`.
- Scripts: for dimension sliders, `studio_state`, `studio_controls`, `describe_studio` and `studio_set!` report the
  time or coordinate of the drawn snapshot (new field `drawn`); `value` stays the slider position. Plots report the
  legend `labels` of their curves.
- The options `bottom_margin`, `show_lines`, `show_scatter` and `sort_legend` are removed (they did nothing); files
  that name them still load, `studio_option!` on them is an error.
- Stricter options: axis `lims`, line styles, line widths and marker sizes are checked when set.
- Many fixes of loading, exports, plots and editors; see the changelog.

## 0.9.3 - 2026-12-02

- The labels of 2D heatmap and contour axes sit closer to the ticks (gap 15, was 40); the new option
  `label_offset_3d` sets the distance on 3D axes. Looks saved before keep the gap 40 on 2D axes until you set
  `label_offset` to 15 or reapply a preset.
- External Series take their own colour or that of a method (`studio_add_series!(…; color)`, `series_colors`).

## 0.9.2 - 2026-11-30

- Log axes over a swept parameter put their ticks at the swept values.
- A run above the display resolution limit is reported as an error, and its export is refused (before: empty plots).

## 0.9.1 - 2026-11-28

- **Breaking, file format:** an export is a CSV (the realization) next to a blueprint folder
  `<config>-<8 digits of its digest>/` that holds the code and is shared by exports of the same code. CSV files with
  the rows `bundled_sources` or `source_origins`, and blueprint folders of 0.9.0 that name their function, are
  refused: export them again.
- Loading a CSV that names a blueprint checks the folder and always runs its code; files included by an absolute
  path or data read next to the original no longer work from a loaded export.
- A reloaded export keeps the blueprint's other methods as inactive methods.

## 0.9.0 - 2026-11-27

- Needs PDEStudioCore 0.12.
- **Breaking, file format:** objects (structs, enums) are written as `Object` rows. Files of PDEStudio 0.8.0 with a
  row `Simulation, Objects, entries` are refused: export them again.
- Loading a CSV is all or nothing, an export fails if a configuration source is missing, and a CSV can't replace an
  object of the configuration; objects come from the configuration's code.
- Pairs and typed `Dict`s in CSV files read back with their type; the data hash is unchanged.

## 0.8.0 - 2026-11-26

- Needs PDEStudioCore 0.11.
- **Breaking:** a configuration file must end with a `SimulationConfig` or a function without arguments that
  returns one; a function with arguments, also optional ones, is refused.
- Log axes of line and scatter plots keep their log scale; values that aren't positive are left out.
- New: `studio_export(…; rasterize = true)` draws the plots as images inside PDF/SVG.

## 0.7.6 - 2026-11-26

- Works with PDEStudioCore 0.6.2 to 0.10.
- A `.jl` configuration's own file is the last of its `sources`, so runs include it after the helper files.

## 0.7.5 - 2026-11-24

- New: zoom insets (`studio_inset!`), External Series, *Compare: fields*, the error field *u − u_ref*
  (`set_error_field!`), reversed axes, names for swept values (`set_value_label!`), convergence rates and number
  tables (`studio_rates`, `studio_export_data`), a no-compute mode (`set_compute!(false)`) and lines over a swept
  parameter or time.
- Works with PDEStudioCore 0.6.2 to 0.8.

## 0.7.4 - 2026-11-23

- Needs PDEStudioCore 0.6.2; joint sweeps are shown over their first parameter.
- New: `studio_export` for scripts, *Compare Values*, statistics on references, labelled reference slopes.
- References of 1-D data are drawn at 1000 points by default (were 200).

## 0.7.2 - 2026-11-20

- `set_label!` is exported; exports name the code outside the configuration's sources that they can't run again.
- Smaller default markers (8 px, were 15 px) and log ticks at 1, 2, 3, 5 × 10ᵏ.

## 0.7.1 - 2026-11-20

- New: `set_figure_path!` / `get_figure_path` to save exports and snapshots apart from the data.

## 0.7.0 - 2026-11-16

- Needs PDEStudioCore 0.6.
- The studio works on a copy of the bound `SimulationConfig`: edits in the window no longer change the object passed
  to `set_sim_config!` / `launch_plotter`.
- The `:publication` look preset no longer sets the plot size; the `:convergence` preset is removed.
- Stricter inputs: preset names without path separators, finite and ordered colour ranges.
