# ==============================================================================
# --- SCRIPTING AND AGENT API ---
# ==============================================================================
# Everything a person does in the studio window, as functions: read what is shown (`describe_studio`,
# `studio_state`, `studio_data`), look at it (`studio_snapshot`, rendered by CairoMakie, so it works without any
# display), operate the controls (`studio_controls`, `studio_set!`, `studio_press!`, `studio_option!`) and move the
# camera (`studio_view!`, `studio_zoom!`, `studio_pan!`, `studio_rotate!`, `studio_reset_view!`). The functions work
# on the open window (`launch_plotter`) through the same widgets and observables as a mouse, so the window shows
# what an agent does, and every cascade has finished when a function returns.

"""
    studio_headless!()

Makes CairoMakie the active Makie backend, so the studio runs without any display (no window, no X server, no
browser): `launch_plotter` then builds the studio in memory, and an agent or script works with it through the
`studio_*` functions (see [`describe_studio`](@ref)), looks at it with [`studio_snapshot`](@ref) and exports figures
with [`studio_export`](@ref). Figures are never opened in an image viewer then (`visible = false`). Not needed for
snapshots of a visible window (they are always rendered by CairoMakie).

```julia
using PDEStudio
studio_headless!()
launch_plotter(test_heat_2d(); style = :heatmap)
describe_studio()
studio_snapshot("heat.png")
```
"""
function studio_headless!()
    CairoMakie.activate!(visible = false)   # (`display` of a figure would open an image viewer, which may never return)
    return nothing
end

# --- the window, its plots and their axes ---------------------------------------------------------------------

function _studio_window()
    (manager.is_open && !isnothing(manager.master_fig)) ||
        throw(ArgumentError("no studio window is open: start one with `launch_plotter(config; style)` " *
                            "(after `studio_headless!()` to run without a display)"))
    _run_time_axis_rebuild!()   # (scheduled by a slider move: a script sees the rebuilt comparison / lines over time)
    return manager.master_fig
end

# The layout of the plot grid (the right column of the window, see `launch_plotter`).
function _plot_layout()
    fig = _studio_window()
    gl = findfirst(c -> c isa GridLayout, Makie.GridLayoutBase.contents(fig[1, 2]))
    isnothing(gl) && throw(ArgumentError("the studio window has no plot area"))
    return Makie.GridLayoutBase.contents(fig[1, 2])[gl]
end

# The plot axes in the order of the subplots (the order `_initialize_render_layout!` creates them in).
_plot_axes() = Any[c.content for c in _plot_layout().content if c.content isa Union{Axis, Axis3}]

function _selected_axes(plot)
    axes = _plot_axes()
    isempty(axes) && throw(ArgumentError("nothing is plotted yet: run a simulation first (`studio_press!(:run)`)"))
    plot === :all && return axes
    (plot isa Integer && !(plot isa Bool) && 1 <= plot <= length(axes)) ||
        throw(ArgumentError("plot = $(repr(plot)): there are $(length(axes)) plot(s); use 1…$(length(axes)) or :all"))
    return Any[axes[plot]]
end

# The shown limits of an axis: one (lo, hi) per axis direction (2 for `Axis`, 3 for `Axis3`).
function _view_limits(ax)
    l = ax.finallimits[]
    return [(Float64(l.origin[d]), Float64(l.origin[d] + l.widths[d])) for d in 1:length(l.origin)]
end

_is_log(ax, d) = ax isa Axis && (d == 1 ? ax.xscale[] : ax.yscale[]) === log10

# The scale of axis direction `d` of `ax` and its inverse (zoom and pan move on the scale: log, symlog or linear)
_axis_scale(ax, d) = ax isa Axis && d <= 2 ? (d == 1 ? ax.xscale[] : ax.yscale[]) : identity
_scale_pair(ax, d) = (s = _axis_scale(ax, d); (s, Makie.inverse_transform(s)))

function _check_view_limits(ax, lims)
    for (d, (lo, hi)) in enumerate(lims)
        (isfinite(lo) && isfinite(hi) && lo < hi) ||
            throw(ArgumentError("limits ($lo, $hi) of the $("xyz"[d]) axis: two finite numbers, the lower one first"))
        _is_log(ax, d) && lo <= 0 && throw(ArgumentError("the $("xyz"[d]) axis has a log scale: its limits must be positive"))
    end
    return nothing
end

# Applies new limits to the axes (`plan`: axis => limits), after checking all of them (an invalid one changes none).
function _apply_view!(plan)
    for (ax, lims) in plan
        _check_view_limits(ax, lims)
    end
    for (ax, lims) in plan
        _limits!(ax, Float64[v for l in lims for v in l]...)
    end
    return nothing
end

# What a view set by the API belongs to: when the plotted variables, the style or the comparison change, the limits
# of the old view would show the wrong range, so `studio_set!` releases the view (see `_release_stale_view!`).
_view_context() = (style = manager.widgets[:plot_style].selection[], mode = manager.mode[],
                   axes = Tuple(_menu_value(k) for k in PLOT_AXIS_OPTIONS),
                   compare = first(manager.compare_state), plots = length(_plot_axes()))

# Keeps the view the API set: the camera lock (the *Lock Camera* button) re-applies it after every data update.
function _lock_view!(msg::AbstractString)
    manager.camera_locked[] = true
    extract_and_store_camera_state!(_plot_layout())
    # (cleared by the Lock Camera button and loaded cameras; `pending`: a change still waits for its button, so the
    # menus already show the next plot while the view belongs to the drawn one)
    manager.view_context = (context = _view_context(), pending = any(k -> manager.flags[k][], (:Simulation, :Layout, :Plot)))
    _status!(msg * " (camera locked: `studio_reset_view!()` or Lock Camera releases it)", :info)
    return nothing
end

# Whether the camera is locked to a view the API set (not taken over by the Lock Camera button or a loaded camera)
_api_view_locked() = manager.camera_locked[] && !isnothing(manager.view_context)

# After changes of the plotted variables, the style or the comparison: releases a view the API set (it belonged to
# the old plot). Returns whether it did.
function _release_stale_view!()
    _api_view_locked() || return false
    ctx = manager.view_context
    applied = ctx.pending && !any(k -> manager.flags[k][], (:Simulation, :Layout, :Plot))
    ctx.context == _view_context() && !applied && return false
    studio_reset_view!()
    return true
end

# --- the camera ------------------------------------------------------------------------------------------------

_limits_arg(v, name) = isnothing(v) ? nothing :
    (v isa Union{Tuple, AbstractVector} && length(v) == 2 && all(x -> x isa Real, v)) ? (Float64(v[1]), Float64(v[2])) :
    throw(ArgumentError("$name = $(repr(v)): give the limits as (lo, hi)"))

"""
    studio_view!(; plot = :all, xlims = nothing, ylims = nothing, zlims = nothing, azimuth = nothing, elevation = nothing)

Sets what the plots show: the limits of their axes (`(lo, hi)` in data coordinates) and, for 3D plots, the camera
angles in degrees (`azimuth` around the vertical axis, `elevation` above the horizontal plane). Arguments left at
`nothing` keep their current value; `plot` selects one subplot (1, 2, … as in [`studio_state`](@ref)) or `:all`.
The view stays while sliders move and the data updates (the camera is locked, as with *Lock Camera*), until the
plotted variables, the plot style or the comparison change, or [`studio_reset_view!`](@ref) returns to the automatic
view. Returns the new limits per subplot.

```julia
studio_view!(xlims = (0, 1), ylims = (-0.1, 1.1))        # a 2D plot
studio_view!(azimuth = 30, elevation = 20)                 # a 3D plot from another side
studio_view!(plot = 2, zlims = (0, 0.5))                   # the second subplot only
```
"""
function studio_view!(; plot = :all, xlims = nothing, ylims = nothing, zlims = nothing, azimuth = nothing,
                      elevation = nothing)
    axes = _selected_axes(plot)
    want = (_limits_arg(xlims, :xlims), _limits_arg(ylims, :ylims), _limits_arg(zlims, :zlims))
    angles = !isnothing(azimuth) || !isnothing(elevation)
    for (name, a) in ((:azimuth, azimuth), (:elevation, elevation))
        isnothing(a) || (a isa Real && isfinite(a)) || throw(ArgumentError("$name = $(repr(a)): a finite number of degrees"))
    end
    !isnothing(want[3]) && !any(ax -> ax isa Axis3, axes) &&
        throw(ArgumentError("zlims: the selected plot(s) are 2D (only 3D plots have a z axis)"))
    angles && !any(ax -> ax isa Axis3, axes) &&
        throw(ArgumentError("azimuth / elevation: the selected plot(s) are 2D; move them with xlims / ylims, " *
                            "studio_zoom! or studio_pan!"))
    plan = map(axes) do ax
        lims = _view_limits(ax)
        for d in eachindex(lims)
            isnothing(want[d]) || (lims[d] = want[d])
        end
        ax => lims
    end
    _apply_view!(plan)
    for ax in axes
        ax isa Axis3 || continue
        isnothing(azimuth) || (ax.azimuth[] = deg2rad(Float64(azimuth)))
        isnothing(elevation) || (ax.elevation[] = deg2rad(clamp(Float64(elevation), -90.0, 90.0)))
    end
    _lock_view!("View set")
    return _view_summary()
end

"""
    studio_zoom!(factor = 2; plot = :all, center = nothing, dims = :all)

Zooms the plots in (`factor > 1`) or out (`factor < 1`): the shown range of each axis shrinks by `factor` around
`center` (a tuple of data coordinates, one per axis direction) or around the middle of the current view. `dims`
restricts the zoom to some axis directions (`:x`, `(:x, :y)`, …; log and symlog axes zoom on their scale). Zooming a
3D plot narrows its limits, so what lies outside is cut off, as when zooming with the mouse. The view stays when the
data updates (see [`studio_view!`](@ref)). Returns the new limits per subplot.

```julia
studio_zoom!(4)                              # 4× closer, around the middle
studio_zoom!(2; center = (1.5, 0.3))        # around a point of interest
studio_zoom!(0.5; dims = :y)                 # show twice the y range
```
"""
function studio_zoom!(factor::Real = 2; plot = :all, center = nothing, dims = :all)
    (isfinite(factor) && factor > 0) || throw(ArgumentError("factor = $factor: a positive number (> 1 zooms in)"))
    axes = _selected_axes(plot)
    sel = _zoom_dims(dims)
    any(ax -> any(d -> d in sel, eachindex(_view_limits(ax))), axes) ||
        throw(ArgumentError("dims = $(repr(dims)): the selected plot(s) have no such axis (2D plots have x and y)"))
    plan = map(axes) do ax
        lims = _view_limits(ax)
        for d in eachindex(lims)
            d in sel || continue
            fwd, inv = _scale_pair(ax, d)
            lo, hi = fwd.(lims[d])
            c = isnothing(center) ? (lo + hi) / 2 : fwd(_center_coordinate(center, d, _is_log(ax, d)))
            half = (hi - lo) / (2 * factor)
            lims[d] = (inv(c - half), inv(c + half))
        end
        ax => lims
    end
    _apply_view!(plan)
    _lock_view!(factor >= 1 ? "Zoomed in ×$(_fmt_value(factor))" : "Zoomed out ×$(_fmt_value(1 / factor))")
    return _view_summary()
end

function _zoom_dims(dims)
    dims === :all && return (1, 2, 3)
    ds = dims isa Symbol ? (dims,) : Tuple(dims)
    all(d -> d in (:x, :y, :z), ds) || throw(ArgumentError("dims = $(repr(dims)): :all, or some of :x, :y, :z"))
    return Tuple(findfirst(==(d), (:x, :y, :z)) for d in ds)
end

function _center_coordinate(center, d, log)
    (center isa Union{Tuple, AbstractVector} && all(x -> x isa Real && isfinite(x), center)) ||
        throw(ArgumentError("center = $(repr(center)): a tuple of finite data coordinates, e.g. (x, y)"))
    d <= length(center) || throw(ArgumentError("center = $(repr(center)) has no coordinate for the $("xyz"[d]) axis"))
    c = Float64(center[d])
    log && c <= 0 && throw(ArgumentError("center: the $("xyz"[d]) axis has a log scale, the coordinate must be positive"))
    return c
end

"""
    studio_pan!(dx, dy = 0, dz = 0; plot = :all)

Moves the shown part of the plots by fractions of the current view: `studio_pan!(0.25)` shows what lies a quarter
of the view width to the right, `studio_pan!(0, -0.5)` half a view height further down (`dz` for 3D plots).
Log and symlog axes move on their scale. The view stays when the data updates (see [`studio_view!`](@ref)).
Returns the new limits per subplot.
"""
function studio_pan!(dx::Real, dy::Real = 0, dz::Real = 0; plot = :all)
    all(isfinite, (dx, dy, dz)) || throw(ArgumentError("studio_pan!: finite fractions of the view"))
    axes = _selected_axes(plot)
    shift = (Float64(dx), Float64(dy), Float64(dz))
    dz != 0 && !any(ax -> ax isa Axis3, axes) && throw(ArgumentError("dz: the selected plot(s) are 2D"))
    plan = map(axes) do ax
        lims = _view_limits(ax)
        for d in eachindex(lims)
            shift[d] == 0 && continue
            fwd, inv = _scale_pair(ax, d)
            lo, hi = fwd.(lims[d])
            step = shift[d] * (hi - lo)
            lims[d] = (inv(lo + step), inv(hi + step))
        end
        ax => lims
    end
    _apply_view!(plan)
    _lock_view!("View moved")
    return _view_summary()
end

"""
    studio_rotate!(dazimuth, delevation = 0; plot = :all)

Turns the camera of the 3D plots by `dazimuth` degrees around the vertical axis and `delevation` degrees up (the
elevation stays within ±90°). 2D plots don't rotate; with `plot = :all` they are skipped. The view stays when the
data updates (see [`studio_view!`](@ref)). Returns the new limits and angles per subplot.
"""
function studio_rotate!(dazimuth::Real, delevation::Real = 0; plot = :all)
    all(isfinite, (dazimuth, delevation)) || throw(ArgumentError("studio_rotate!: finite angles in degrees"))
    axes = filter(ax -> ax isa Axis3, _selected_axes(plot))
    isempty(axes) && throw(ArgumentError("studio_rotate!: the selected plot(s) are 2D (only 3D plots rotate); " *
                                         "use studio_pan! / studio_zoom! / studio_view!"))
    for ax in axes
        ax.azimuth[] = deg2rad(mod(rad2deg(ax.azimuth[]) + Float64(dazimuth), 360.0))
        ax.elevation[] = deg2rad(clamp(rad2deg(ax.elevation[]) + Float64(delevation), -90.0, 90.0))
    end
    _lock_view!("Camera turned")
    return _view_summary()
end

# Makie's default camera of an `Axis3`
const _DEFAULT_AZIMUTH, _DEFAULT_ELEVATION = 1.275π, π / 8

"""
    studio_reset_view!()

Returns all plots to the automatic view: the limits follow the data again (also after the data changes), 3D plots
get the default camera angles, and the camera lock is released.
"""
function studio_reset_view!()
    axes = _plot_axes()
    manager.camera_locked[] = false
    manager.camera_cache = Dict{Symbol, Any}()
    manager.view_context = nothing
    failures = manager.render_failures
    for ax in axes
        try
            if ax isa Axis3
                ax.azimuth[], ax.elevation[] = _DEFAULT_AZIMUTH, _DEFAULT_ELEVATION
                ax.limits[] = (nothing, nothing, nothing)
                reset_limits!(ax)
            else
                autolimits!(ax)   # (the data step below sets the studio's limits where it computes them)
            end
        catch e
            # (an option that can't be drawn, e.g. a tick format, fails as soon as the limits change: say so)
            e isa InterruptException && rethrow()
            manager.render_failures += 1
            _status!("Drawing failed: $(_short(rstrip(first(split(sprint(showerror, e), '\n')), '.'), 60)). " *
                     "Change the style or options.", :error)
        end
    end
    manager.triggers[:PlotData][] += 1   # recomputes the automatic limits of the 2D plots
    manager.render_failures == failures && _status!("View reset: the plots follow the data.", :info)
    return isempty(axes) ? NamedTuple[] : _view_summary()
end

function _view_summary()
    return [_axis_view(i, ax) for (i, ax) in enumerate(_plot_axes())]
end

function _axis_view(i, ax)
    lims = _view_limits(ax)
    if ax isa Axis3
        return (plot = i, xlims = lims[1], ylims = lims[2], zlims = lims[3],
                azimuth = round(mod(rad2deg(ax.azimuth[]), 360.0), digits = 2),
                elevation = round(rad2deg(ax.elevation[]), digits = 2))
    end
    return (plot = i, xlims = lims[1], ylims = lims[2], scales = (x = _scale_state(ax.xscale[], :x_axis), y = _scale_state(ax.yscale[], :y_axis)),
            aspect = ax.aspect[] isa DataAspect ? :equal : :auto)
end

# The scale an axis draws with: `kind` (`:linear`, `:log`, `:symlog`), the linear range of a symlog scale
# (`linthresh`, else `nothing`) and the floor of a log scale (`floor`: values at or below it are drawn at it, else
# `nothing`)
function _scale_state(scale, axis::Symbol)
    kind = scale === log10 ? :log : scale isa Makie.Symlog10 ? :symlog : :linear
    f = kind === :log ? _log_floor(_axis_ui(axis)) : 0.0
    return (kind = kind, linthresh = _scale_linthresh(scale), floor = f > 0 ? f : nothing)
end

# --- looking at the window -------------------------------------------------------------------------------------

"""
    studio_snapshot(path = nothing; plot = :all, area = :plots, px_per_unit = 1) -> String

Renders what the studio shows to a PNG file and returns its path (by default a new file in
`<figure path>/snapshots/`, see [`set_figure_path!`](@ref)), without changing the window. `area = :plots` gives the plot grid (with colorbars and
legends), `:window` the whole studio with the control panel, as a person sees it; `plot = i` gives subplot `i` with
its axis labels, title and its own colorbar or legend. `px_per_unit` scales the image (2 for twice the resolution).

A GLMakie window renders the snapshot itself; otherwise (without a display, see [`studio_headless!`](@ref), or in a
browser) CairoMakie renders it. CairoMakie can't draw volumes: a snapshot of a volume plot then shows the empty
axes, and the status line warns about it.

```julia
studio_snapshot()                          # the plots, e.g. "…/snapshots/studio_2026-11-09_14-03-12-123_1.png"
studio_snapshot("overview.png"; area = :window)
studio_snapshot("detail.png"; plot = 2, px_per_unit = 2)
```
"""
function studio_snapshot(path::Union{Nothing, AbstractString} = nothing; plot = :all, area::Symbol = :plots,
                         px_per_unit::Real = 1)
    fig = _studio_window()
    area in (:plots, :window) || throw(ArgumentError("area = $(repr(area)): :plots or :window"))
    (isfinite(px_per_unit) && px_per_unit > 0) || throw(ArgumentError("px_per_unit = $px_per_unit: a positive number"))
    area === :window && plot !== :all && throw(ArgumentError("plot = $(repr(plot)) needs area = :plots"))
    isnothing(path) || splitext(path)[2] == ".png" ||
        throw(ArgumentError("studio_snapshot writes PNG files: give a path ending in .png, got $(repr(path))"))
    box = area === :window ? nothing : plot === :all ?
          _union_box(_plot_layout().layoutobservables.computedbbox[], (_drawn_box(ax) for ax in _plot_axes())...) :
          _subplot_box(only(_selected_axes(plot)))
    img, renderer = _render_window(fig, Float64(px_per_unit))
    isnothing(box) || (img = _crop(img, box, fig, _controls_right(fig); margin = plot === :all ? 6 : 3))
    file = something(path, joinpath(get_figure_path(), "snapshots",
                                    "studio_" * Dates.format(Dates.now(), "yyyy-mm-dd_HH-MM-SS-sss") *
                                    "_$(_SNAPSHOTS[] += 1).png"))
    isempty(dirname(file)) || mkpath(dirname(file))
    Makie.FileIO.save(file, img)
    if renderer === :CairoMakie && manager.active_plot_type === :volume_3d   # (the drawn style)
        _status!("Snapshot: CairoMakie can't draw volumes, the image shows the empty axes (use GLMakie for volumes).", :warn)
    end
    return String(file)
end

const _SNAPSHOTS = Ref(0)   # (numbers the default file names: two snapshots in the same millisecond)

"""
    studio_export(name = "plot_export"; formats = nothing, dpi = nothing, fps = nothing, duration = nothing,
                  rasterize = nothing, axis_size = nothing) -> Vector{String}

Exports the plots as the *Export* button does (Files tab), and returns the paths of the files written: a clean
figure without the controls, in `<figure path>/figures/` (see [`set_figure_path!`](@ref)), with the state of the
studio as a state file next to it, which reloads the view: `<name>.toml` (or `<name>.csv` with
`PDEStudio.DEFAULT_STATE_FORMAT[] = :csv`; see [`convert_state_file`](@ref)). `name` is what the person types into the *Name / path* box:

- without an extension, the formats of the export settings are written (Files → Settings: PNG by default) or
  those given as `formats` (`formats = [:png, :pdf]`);
- `"figure.pdf"` writes that format only;
- `"run.mp4"` (also `.gif`, `.webm`, `.mkv`) records an animation of the animation target (`studio_set!(:anim_target
  => :t)`) into `<figure path>/animations/`.

An absolute path or one with folders (`"mixture/profiles"`) places the files there. Unlike
[`studio_snapshot`](@ref) (a PNG of what the window shows), the export draws the figure anew at the export
resolution. `dpi` (PNG/JPEG and animations), `fps` and `duration` (animations, in seconds) replace the export
settings for this export, and so does `rasterize`: `true` draws the plots (heatmaps, lines, contours, …) as images
inside vector formats (PDF/SVG: much smaller files for fine grids; the text and axes stay vectors), an integer sets the
resolution factor of those images (`rasterize = 3`), `false` draws everything as vectors (Files → Settings →
Rasterization). `axis_size = (8.5, 6.0, :cm)` draws each axis (the plot area of a subplot, without its tick labels,
axis labels, legend and colourbar) at that physical size, `(8.5, :cm)` sets the width and keeps the window's ratio of
width to height (units `:cm`, `:mm`, `:in`, `:pt`, `:px`; Files → Settings → `axis_size`, `[]` for the window's *Plot
Width* and *Plot Height*). Font sizes, line widths and marker sizes keep their values in Makie's unit, 1/96 inch: a
font size of 12 is 9 pt in a PDF (see the docs page *Files*). A name ending in `.md`, `.txt` or `.csv` writes the plotted numbers instead of a figure
([`studio_export_data`](@ref)); `"table.csv"` writes `table_data.csv`, since `table.csv` is the state CSV of the
export `table` when the state is written as CSV. A failed export throws an `ErrorException` with the status line, also an export while *Run
Simulation* is pending (the plots would show the previous data while the state file holds the new configuration; nothing is
written): press `:run` (or reset the simulation) first.

```julia
studio_export("profiles")                          # profiles.png and profiles.toml (the default settings)
studio_export("profiles"; formats = [:svg])
studio_export("density"; formats = [:pdf], rasterize = true)   # a heatmap of a fine grid: a small PDF
studio_export("column"; formats = [:pdf, :png], axis_size = (8.5, 6.0, :cm))   # a journal column
studio_set!(:anim_target => :t); studio_export("evolution.mp4"; fps = 24, duration = 5)
```
"""
function studio_export(name::AbstractString = "plot_export"; formats = nothing, dpi = nothing, fps = nothing,
                       duration = nothing, rasterize = nothing, axis_size = nothing)
    _studio_window()
    isempty(_plot_axes()) && throw(ArgumentError("nothing is plotted yet: run a simulation first (`studio_press!(:run)`)"))
    ext = lowercase(lstrip(splitext(name)[2], '.'))
    fmts = nothing
    if !isnothing(formats)
        (ext in STATIC_EXPORT_FORMATS || ext in ANIMATION_EXPORT_FORMATS) &&
            throw(ArgumentError("studio_export: give the format as the extension of the name ($(repr(name))) or as " *
                                "`formats`, not both"))
        items = formats isa Union{AbstractString, Symbol} ? [formats] : collect(formats)
        fmts = String[lowercase(lstrip(string(f), '.')) for f in items]
        isempty(fmts) && throw(ArgumentError("studio_export: no formats given"))
        bad = filter(f -> !(f in STATIC_EXPORT_FORMATS) && !(f in DATA_EXPORT_FORMATS), fmts)
        isempty(bad) || throw(ArgumentError("studio_export: formats $(repr(bad)) can't be exported; formats: " *
                                            join(STATIC_EXPORT_FORMATS, ", ") * ", and " * join(DATA_EXPORT_FORMATS, ", ") *
                                            " for the plotted numbers (animations: name ending in " *
                                            join("." .* ANIMATION_EXPORT_FORMATS, ", ") * ")"))
    end
    settings = manager.ui[:export]
    (isnothing(rasterize) || rasterize isa Bool || rasterize isa Integer) ||
        throw(ArgumentError("studio_export: rasterize = $(repr(rasterize)): true, false or an integer resolution factor ≥ 1"))
    raster = rasterize isa Integer && !(rasterize isa Bool) ?
             (rasterize >= 1 || throw(ArgumentError("studio_export: rasterize = $rasterize: a resolution factor ≥ 1, or true/false"));
              # (typed pairs: `[:a => true, :b => 3]` would promote `true` to the Int 1, which the renderer can't take)
              Pair{Symbol, Any}[:rasterization_enabled => true, :rasterization_quality => Int(rasterize)]) :
             rasterize isa Bool ? Pair{Symbol, Any}[:rasterization_enabled => rasterize] : Pair{Symbol, Any}[]
    if !isnothing(axis_size)
        reason = _invalid_ui_reason(:axis_size, axis_size)
        isnothing(reason) || throw(ArgumentError("studio_export: axis_size = $(repr(axis_size)) is not a valid $reason"))
    end
    given = filter(p -> !isnothing(p[2]),
                   Pair{Symbol, Any}[:dpi => dpi, :animation_FPS => fps, :animation_time => duration,
                                     :axis_size => axis_size, raster...])
    saved = [k => get(settings, k, nothing) for (k, _) in given]
    empty!(manager.last_export)
    manager.export_request = (name = String(name), formats = fmts)
    try
        for (k, v) in given; settings[k] = v; end   # (checked by the export, which reports invalid ones)
        manager.widgets[:export_button].clicks[] += 1
    finally
        manager.export_request = nothing   # (the button didn't take it, e.g. a widget without the listener)
        for (k, v) in saved; settings[k] = v; end
    end
    isempty(manager.last_export) && throw(ErrorException("studio_export: nothing was exported: " * _status_text()))
    isempty(manager.export_error) || throw(ErrorException("studio_export: " * manager.export_error))
    return copy(manager.last_export)
end

_backend_name() = (b = Makie.current_backend(); ismissing(b) || isnothing(b) ? :none : Symbol(nameof(b)))

# An image of the whole window: rendered by GLMakie if that shows it (it draws everything, also volumes, and
# CairoMakie can't render some plots GLMakie has prepared), by CairoMakie otherwise (no display, or a browser).
function _render_window(fig, ppu)
    screen = Makie.getscreen(fig.scene)
    renderer = _backend_name() === :GLMakie ? :GLMakie : :CairoMakie
    # (the backends that have drawn the window: `getscreen` only finds screens of the current backend)
    drawn = unique(Symbol(nameof(parentmodule(typeof(s)))) for s in fig.scene.current_screens)
    other = findfirst(!=(renderer), drawn)
    shown_by = isempty(drawn) ? renderer : isnothing(other) ? first(drawn) : drawn[other]
    try
        renderer === :CairoMakie && return Makie.colorbuffer(fig; backend = CairoMakie, px_per_unit = ppu), :CairoMakie
        # (the window's screen renders it: keep its own resolution, e.g. a HiDPI window)
        own = screen isa Makie.MakieScreen && hasproperty(screen, :px_per_unit) ? screen.px_per_unit[] : nothing
        try
            return Makie.colorbuffer(fig; px_per_unit = ppu), :GLMakie
        finally
            isnothing(own) || screen.px_per_unit[] == own || (screen.px_per_unit[] = own)
        end
    catch e
        e isa InterruptException && rethrow()
        throw(ErrorException("$renderer could not render the studio, which $shown_by has drawn " *
                             "($(_short(sprint(showerror, e), 120))). Choose the backend before opening the studio: " *
                             "reset_plotter!(), then studio_headless!() or GLMakie.activate!(), then launch_plotter(…)"))
    end
end

# The box of a block with its decorations (labels, title, tick labels) in figure coordinates.
function _axis_box(ax)
    bb = ax.layoutobservables.computedbbox[]
    p = ax.layoutobservables.protrusions[]   # (left, right, bottom, top)
    return Rect2f(bb.origin[1] - p.left, bb.origin[2] - p.bottom, bb.widths[1] + p.left + p.right,
                  bb.widths[2] + p.bottom + p.top)
end

# A subplot with its decorations and its own colorbars and legends: those next to it, closer to it than to any other
# subplot (a colorbar shared by the grid is not part of one subplot).
function _subplot_box(ax)
    axes = _plot_axes()
    center(b) = (bb = b.layoutobservables.computedbbox[]; (bb.origin[1] + bb.widths[1] / 2, bb.origin[2] + bb.widths[2] / 2))
    dist(a, b) = (ca = center(a); cb = center(b); hypot(ca[1] - cb[1], ca[2] - cb[2]))
    own = Any[]
    for c in _plot_layout().content
        b = c.content
        b isa Union{Colorbar, Legend} || continue
        nearest = argmin(a -> dist(a, b), axes)
        nearest === ax || continue
        bb, ab = b.layoutobservables.computedbbox[], ax.layoutobservables.computedbbox[]
        overlap = min(bb.origin[2] + bb.widths[2], ab.origin[2] + ab.widths[2]) - max(bb.origin[2], ab.origin[2])
        overlap > 0.5 * min(bb.widths[2], ab.widths[2]) && push!(own, b)   # (beside it, not a row below)
    end
    return _union_box(_axis_box(ax), _drawn_box(ax), (_axis_box(b) for b in own)...)
end

# What a 2D axis draws in the figure (decorations included, e.g. a title wider than the plot); `nothing` if unknown
# and for 3D axes (they draw their decorations inside their box, and the box of their scene is not in pixels).
function _drawn_box(ax)
    ax isa Axis || return nothing
    bb = try
        Makie.boundingbox(ax.blockscene)
    catch
        return nothing
    end
    all(isfinite, bb.origin) && all(isfinite, bb.widths) || return nothing
    return Rect2f(bb.origin[1], bb.origin[2], bb.widths[1], bb.widths[2])
end

# The right edge of the control panel in figure coordinates (crops stay right of it: a long title can reach into it)
function _controls_right(fig)
    cs = Makie.GridLayoutBase.contents(fig[1, 1])
    i = findfirst(c -> c isa GridLayout, cs)
    isnothing(i) && return -Inf
    cb = cs[i].layoutobservables.computedbbox[]
    return Float64(cb.origin[1] + cb.widths[1])
end

function _union_box(boxes...)
    bs = [b for b in boxes if !isnothing(b)]
    lo = (minimum(b -> b.origin[1], bs), minimum(b -> b.origin[2], bs))
    hi = (maximum(b -> b.origin[1] + b.widths[1], bs), maximum(b -> b.origin[2] + b.widths[2], bs))
    return Rect2f(lo[1], lo[2], hi[1] - lo[1], hi[2] - lo[2])
end

# Cuts the box (figure coordinates, origin bottom left) out of an image of the whole figure (first index: rows
# from the top), with a few pixels of margin, but not left of `left_limit`.
function _crop(img, box, fig, left_limit = -Inf; margin = 6)
    h, w = size(img)
    s = w / fig.scene.viewport[].widths[1]   # pixels per figure unit
    x0 = clamp(max(floor(Int, (box.origin[1] - margin) * s), isfinite(left_limit) ? ceil(Int, left_limit * s) + 2 : 0) + 1, 1, w)
    x1 = clamp(ceil(Int, (box.origin[1] + box.widths[1] + margin) * s), x0, w)
    r0 = clamp(h - ceil(Int, (box.origin[2] + box.widths[2] + margin) * s) + 1, 1, h)
    r1 = clamp(h - floor(Int, (box.origin[2] - margin) * s), r0, h)
    return img[r0:r1, x0:x1]
end

# --- what is shown ---------------------------------------------------------------------------------------------

const _STATUS_LEVELS = Dict(v => k for (k, v) in STATUS_COLORS)

# The status line as one line of text (the window wraps it)
_status_text() = replace(String(manager.widgets[:status][]), '\n' => ' ')

_menu_value(key) = haskey(manager.widgets, key) ? manager.widgets[key].selection[] : nothing

# The finite range of the plotted values in `x` (numbers, arrays of numbers or of small vectors), or `nothing`.
function _finite_range(x)
    lo, hi = Inf, -Inf
    for v in _numbers(x)
        isfinite(v) || continue
        lo, hi = min(lo, v), max(hi, v)
    end
    return lo <= hi ? (lo, hi) : nothing
end
_numbers(x::Real) = (Float64(x),)
_numbers(x::AbstractArray{<:Real}) = (Float64(v) for v in x)
_numbers(x::AbstractArray) = (Float64(v) for e in x for v in _numbers(e))
_numbers(x::Union{Tuple, StaticArray, Makie.VecTypes}) = (Float64(v) for v in x if v isa Real)
_numbers(x) = ()

"""
    studio_state() -> NamedTuple

What the studio shows, as data (the same as [`describe_studio`](@ref) prints): the status line, the bound
configuration (solver, methods, swept parameters), the plot style and the variables on the axes, the comparison,
the sliders, and per subplot its title, axis labels, shown limits (and 3D camera angles in degrees) and the range of
the plotted values per method (`value_ranges`, by the keys of [`studio_data`](@ref); `labels`: the legend's name of
each); with `set_compute!(false)` the runs that are missing (`missing_runs`); for stored runs opened from their files
(`launch_plotter(files)`) the files, in the order of their methods (`opened_files`, else empty); the display transform
of the 1D curves (`transform`: `kind`, `reference`, whether the shown style `applied` it, its `label`, and `notes` on
curves it can't draw). Use it to check
the result of an action; [`studio_data`](@ref) gives the plotted
numbers themselves.

Each slider is `(name, value, drawn, shown, range)`: `value` is the slider position, `drawn` the value of the data
drawn there and `shown` its text. A dimension slider (e.g. `:t`) has 100 evenly spaced positions, and the plots draw
the stored snapshot (or grid line) nearest to it, so `drawn` is the time (or coordinate) of that snapshot, the value the
title prints: with data stored at t = 0, 0.5, 1 the slider at 0.303 draws t = 0.5. For a swept parameter `drawn` is
`value`.
"""
function studio_state()
    fig = _studio_window()
    w = manager.widgets
    config = manager.active_config
    status = (text = _status_text(), level = get(_STATUS_LEVELS, w[:status_color][], :info))
    cfg = isnothing(config) ? nothing :
        (solver = get(config.shared, :sim_func_name, nothing), methods = sort!(collect(keys(config.methods))),
         active_methods = copy(config.defaults),
         swept = Dict{Symbol, Any}(k => copy(v) for (k, v) in config.varied))
    style = _public_style(w[:plot_style].selection[])
    target, _, labels, _ = manager.compare_state
    return (
        backend = _backend_name(),
        window_size = Tuple(Int.(fig.scene.viewport[].widths)),
        status = status,
        config = cfg,
        drawn_methods = copy(manager.methods[]),
        style = style,
        style_dim = PLOT_DIM_MAP[_base_style(style)],
        axes = (x = _menu_value(:x_axis), y = _menu_value(:y_axis), z = _menu_value(:z_axis),
                u = _menu_value(:u_axis), component = _menu_value(:component)),
        compare = (target = target, plots = copy(labels)),
        transform = _transform_state(),
        missing_runs = copy(manager.missing_runs),   # (set_compute!(false): runs not stored, not computed)
        opened_files = copy(manager.opened_files),   # (stored runs opened as the configuration, one per method)
        camera_locked = manager.camera_locked[],
        pending = [k for k in (:Simulation, :Layout, :Plot) if manager.flags[k][]],
        sliders = [_slider_state(key) for key in _shown_sliders()],
        plots = [_plot_state(i, ax) for (i, ax) in enumerate(_plot_axes())],
    )
end

# The display transform of the 1D curves (`y_axis_1d.transform`): the option's values, whether the shown plot applies
# it (a 1D grid style), its label and what it can't draw (per curve key)
function _transform_state()
    ui = get(manager.ui, :y_axis_1d, Dict{Symbol, Any}())
    kind, ref = get(ui, :transform, :none), get(ui, :transform_reference, :none)
    tf = _curve_transform(manager.active_plot_type)
    drawn = Set(k for c in values(manager.caches) for k in keys(c))
    return (kind = kind, reference = ref, applied = !isnothing(tf),
            label = isnothing(tf) ? "" : _transform_label("u", tf),
            notes = isnothing(tf) ? Dict{Symbol, String}() :
                    Dict{Symbol, String}(k => v for (k, v) in manager.transform_notes if k in drawn))
end

# The sliders the window shows: those with a choice to make (not a plot axis, not the compare target, more than one
# value; see `_sync_slider_rows!`)
_shown_sliders() = [k for k in _slider_keys() if haskey(manager.widgets, k) && length(manager.widgets[k].range[]) > 1]

function _slider_state(key)
    sl = manager.widgets[key]
    name = get(manager.param_map, key, key)
    raw = sl.value[]
    vals = _param_values(key)
    # (a non-numeric sweep runs over the indices of its values: report the value, as `studio_set!` takes it)
    value = !isnothing(vals) && !_is_numeric_sweep(vals) ? vals[clamp(round(Int, raw), 1, length(vals))] : raw
    is_param = startswith(String(key), "param_")
    drawn = is_param ? value : _slider_drawn(key, raw)
    shown = is_param ? _slider_value_text(key, raw) : _fmt_value(drawn)
    choices = _slider_choices(key)
    return (name = name, value = value, drawn = drawn, shown = shown, range = (first(choices), last(choices), length(choices)))
end

# The coordinate of the data drawn at the position `v` of the slider of the dimension `key` (e.g. the time of the
# snapshot drawn: each dataset shows its snapshot / grid line nearest to the slider), the value the title prints (see
# `_drawn_value`, `_drawn_dataset`); `v` itself without data
function _slider_drawn(key, v)
    data = manager.plot_data[]
    isempty(data) && return v
    w, rev = manager.widgets, manager.reverse_map
    sel_vals = Any[(k = get(rev, n, n); haskey(w, k) ? w[k].value[] : _fallback_selector_value(n)) for n in manager.plot_vars]
    sim = _drawn_dataset(data, manager.methods[], sel_vals)
    isnothing(sim) && (sim = _get_first_valid(_primary_sweep(data)))
    return _drawn_value(sim, key, v)
end

function _plot_state(i, ax)
    caches = get(manager.caches, i, Dict{Symbol, AbstractPlotCache}())
    ranges = Dict{Symbol, Any}(m => _finite_range(c.obs_u[]) for (m, c) in caches)
    labels = Dict{Symbol, String}(m => frontend_key(m) for m in keys(caches))   # (what the legend calls them)
    return merge(_axis_view(i, ax),
                 (title = get(manager.title_texts, objectid(ax), replace(string(ax.title[]), "\n" => " ")), xlabel = string(ax.xlabel[]), ylabel = string(ax.ylabel[]),
                  zlabel = ax isa Axis3 ? string(ax.zlabel[]) : nothing, is_3d = ax isa Axis3, value_ranges = ranges,
                  labels = labels))
end

"""
    describe_studio(io::IO = stdout)

Prints what the studio shows, for a person or an agent reading it: the status line, the configuration, the plot
style and the variables on the axes, every subplot (title, labels, shown limits, 3D camera, range of the plotted
values per method) and every control with its value and choices (the names [`studio_set!`](@ref) and
[`studio_press!`](@ref) take). [`studio_state`](@ref) returns the same as data.
"""
function describe_studio(io::IO = stdout)
    s = studio_state()
    println(io, "PDEStudio ($(s.backend), $(s.window_size[1])×$(s.window_size[2]) px)")
    println(io, "Status [$(s.status.level)]: ", s.status.text)
    isempty(s.pending) || println(io, "Pending: ", join(("$k (press :$(_pending_button(k)))" for k in s.pending), ", "))
    if isnothing(s.config)
        println(io, "Configuration: none (set_sim_config! or launch_plotter(config))")
    else
        c = s.config
        println(io, "Configuration: solver $(c.solver); methods $(join(c.methods, ", ")); active $(join(c.active_methods, ", "))")
        unslid = _unslid_parameters()
        for (k, v) in sort!(collect(c.swept), by = first)
            println(io, "  swept $k = ", _short(join(string.(v), ", "), 100),
                    k in unslid ? "  (no slider: the plots show the first value; set_max_params! opens more)" : "")
        end
    end
    if !isempty(s.opened_files)
        names = isempty(manager.opened_labels) ? fill("", length(s.opened_files)) :
                string.(manager.opened_labels) .* " = "
        println(io, "Stored runs (opened from their files, computing off): ",
                _short(join(names .* basename.(s.opened_files), ", "), 300))
    end
    isempty(s.missing_runs) || println(io, "Missing runs (not computed, set_compute!(false)): ",
                                        _short(join(_run_label.(s.missing_runs), "; "), 300))
    a = s.axes
    println(io, "Plot: style $(s.style) ($(s.style_dim)D); x = $(a.x), y = $(a.y), z = $(a.z), u = $(a.u), component $(a.component)",
            s.compare.target === :none ? "" : "; compare $(s.compare.target): $(join(s.compare.plots, ", "))",
            s.camera_locked ? "; camera locked" : "")
    tf = s.transform
    if tf.kind !== :none
        println(io, "Transform of the 1D curves (y_axis_1d.transform): $(repr(tf.kind))",
                tf.kind === :ratio_to ? " to $(repr(tf.reference))" : "",
                tf.applied ? ", drawn as $(tf.label) (u₀: the first value); the plotted numbers below are transformed, the data is not" :
                             " (not applied: only 1D grid styles are transformed)")
        for (m, note) in sort!(collect(tf.notes), by = first)
            println(io, "  ", m, ": ", note)
        end
    end
    # (the line style list is only drawn with `dashed_lines`: say so where the style has both)
    st_ui = manager.ui[:plot_style]
    if :dashed_lines in get(STYLE_DEPENDENCIES, _base_style(s.style), Symbol[]) && st_ui[:dashed_lines] !== true
        println(io, "Line styles: line_styles inactive: dashed_lines = false (every curve solid; ",
                "studio_option!(:plot_style, :dashed_lines, true) draws line_styles = ", _short(repr(st_ui[:line_styles]), 80), ")")
    end
    for p in s.plots
        lims = p.is_3d ? "x ∈ $(_fmt_lims(p.xlims)), y ∈ $(_fmt_lims(p.ylims)), z ∈ $(_fmt_lims(p.zlims)); " *
                         "azimuth $(p.azimuth)°, elevation $(p.elevation)°" :
                         "x ∈ $(_fmt_lims(p.xlims)), y ∈ $(_fmt_lims(p.ylims))"
        println(io, "  plot $(p.plot): \"$(p.title)\" [$(p.xlabel) | $(p.ylabel)$(p.is_3d ? " | " * p.zlabel : "")] $lims")
        # (an equal aspect asked for: drawn, or why not)
        no_aspect = _equal_aspect_reason(_plot_axes()[p.plot])
        isnothing(no_aspect) || println(io, "    aspect: equal asked for (axis_general.aspect), not applied: ", no_aspect)
        !p.is_3d && p.aspect === :equal &&
            println(io, "    aspect: equal (one unit of x as long as one of y; exports keep the axis width, the height follows)")
        # (ticks of one's own and texts of tick values)
        for a in (p.is_3d ? (:x, :y, :z) : (:x, :y))
            ui = _axis_ui(Symbol(a, "_axis"))
            t, l = _custom_ticks(ui, identity), _tick_label_pairs(ui)
            (isnothing(t) && isempty(l)) && continue
            println(io, "    $a axis: ", isnothing(t) ? "automatic ticks" : "ticks at " * join(_md_num.(t), ", "),
                    isempty(l) ? "" : "; labelled " * join(("$(_md_num(k)) → $(String(v))" for (k, v) in l), ", "))
        end
        if !p.is_3d
            for (a, sc) in pairs(p.scales)
                sc.kind === :symlog && println(io, "    $a axis: symlog, linear for |$a| ≤ $(_fmt_value(sc.linthresh)), logarithmic beyond")
                isnothing(sc.floor) || println(io, "    $a axis: log, values ≤ $(_fmt_value(sc.floor)) are drawn at the floor ",
                                               "(dotted line; `log_floor`), they are not data at the floor")
            end
        end
        for (m, r) in sort!(collect(p.value_ranges), by = first)
            println(io, "    ", _curve_name(m, p.labels), ": values ", isnothing(r) ? "none" : _fmt_lims(r))
        end
        # (over a swept parameter, e.g. errors over N: the local log-log slopes, i.e. the observed orders)
        if !isnothing(s.config) && (haskey(s.config.swept, a.x) || _is_joint_key(a.x))
            for (m, sl) in sort!(collect(studio_rates(p.plot)), by = first)
                isempty(sl) || println(io, "    ", _curve_name(m, p.labels), ": log-log slopes ", join(_md_num.(sl), ", "))
            end
        end
        if length(p.value_ranges) == 1 && length(s.drawn_methods) > 1 && :method_index in get(STYLE_DEPENDENCIES, _base_style(s.style), Symbol[])
            order = [filter(m -> !is_reference_method(m), s.drawn_methods); filter(is_reference_method, s.drawn_methods)]
            println(io, "    (this style shows one method: $(only(keys(p.value_ranges))); " *
                        "studio_option!(:plot_style, :method_index, i) shows " *
                        join(("$i = $m" for (i, m) in enumerate(order)), ", ") * ")")
        end
        # (particle pictures: the categories in the legend, the clip of the 3D particles)
        cats = studio_categories(p.plot)
        isempty(cats) || println(io, "    categories (legend): ", join(("$(_md_num(v)) = $l" for (v, l) in cats), ", "))
    end
    ui = manager.ui[:plot_style]
    if _base_style(s.style) === :scatter_3d && manager.mode[] === :lagrangian && _clip_on(ui)
        println(io, "  clip (studio_clip!): ", ui[:clip_thickness] > 0 ?
                    "the slab |$(ui[:clip_axis]) - $(ui[:clip_value])| ≤ $(ui[:clip_thickness] / 2)" :
                    "$(ui[:clip_axis]) $(ui[:clip_side] === :above ? "≥" : "≤") $(ui[:clip_value])",
                "; the plot shows the particles kept")
    end
    println(io, "Controls (studio_set! / studio_press!):")
    for c in studio_controls()
        println(io, "  ", _control_line(c))
    end
    return nothing
end

# A curve in the text of `describe_studio`: its key, and the legend's label when that says something else (the lines
# of *Lines*: `explicit##2 (explicit, R = 0.6)`)
_curve_name(m, labels) = (l = get(labels, m, string(m)); l == string(m) ? string(m) : "$m ($l)")

function _slider_choice_text(vals)
    length(vals) <= 12 && return join((v isa Real ? _fmt_value(v) : repr(v) for v in vals), ", ")
    return "$(length(vals)) values, $(_fmt_value(first(vals))) … $(_fmt_value(last(vals)))"
end

_pending_button(k) = k === :Simulation ? :run : k === :Layout ? :apply_layout : :update_plot
_fmt_lims(l) = isnothing(l) ? "-" : "[$(_fmt_value(l[1])), $(_fmt_value(l[2]))]"

function _control_line(c)
    val = c.kind === :button ? "" : " = $(repr(c.value))"
    choices = c.kind === :slider ? "  (" * _slider_choice_text(c.choices) * ")" :
              isnothing(c.choices) ? "" : "  ∈ {" * _short(join(repr.(c.choices), ", "), c.kind === :style ? 1000 : 110) * "}"
    return "$(c.name) [$(c.kind)$(c.applies === :none ? "" : ", applies with :$(c.applies)")]$val$choices — $(c.label)"
end

# --- the controls ----------------------------------------------------------------------------------------------

# The buttons `studio_press!` takes, by name: (widget key, label)
const _STUDIO_BUTTONS = (run = (:run_button, "Run Simulation"), apply_layout = (:layout_apply, "Apply Layout"),
                         update_plot = (:plot_button, "Update Plot"), lock_camera = (:lock_camera_button, "Lock Camera"))
const _MENU_LABELS = Dict(:x_axis => "X-Axis", :y_axis => "Y-Axis", :z_axis => "Z-Axis", :u_axis => "dependent field",
                          :component => "component", :anim_target => "animation target", :compare_target => "Compare",
                          :compare_link => "Compare Link", :legend_base => "Legend", :legend_add => "Legend Placement",
                          :line_target => "Lines (1D plots: per method, or per method and value of time or a swept parameter)")
const _VALUES_LABEL = "the values compared: :all, or a list (swept values or times: the nearest one each; components: " *
                      "numbers; methods and non-numeric values: names)"
const _VALUES_CONTROLS = Dict(:compare_values => _VALUES_LABEL,
                              :line_values => "the values of the lines (Lines over time or a swept parameter): :all, or a " *
                                              "list (numbers: the nearest one each; non-numeric values: names)")
const _NUMBER_LABELS = Dict(:plot_width => "Plot Width (px)", :plot_height => "Plot Height (px)",
                            :compare_columns => "Grid Columns")

# The update a control needs: :update_plot (plot options), :apply_layout (layout options), :run (methods) or :none
_control_step(name) = name in PLOT_AXIS_OPTIONS ? :update_plot : name in LAYOUT_OPTIONS ? :apply_layout :
                      name === :methods ? :run : :none

"""
    studio_controls() -> Vector{NamedTuple}

The controls of the studio, as [`studio_set!`](@ref) and [`studio_press!`](@ref) take them: `(name, kind, value,
choices, label, applies)`, where `kind` is `:slider` (choices: the slider values), `:menu`, `:number` (choices:
`(lo, hi)`), `:style` (the plot styles the data allows), `:methods` (the methods of the configuration; the value is
the active ones, in drawing order), `:values` (`compare_values`, `line_values`: the values a comparison or the lines
show, `"all"` or a list) or
`:button`, and `applies` the button that applies a change (`studio_set!`
presses it for you). Sliders are named by their parameter or dimension (e.g. `:N`, `:t`); the value of a dimension
slider is the time or coordinate of the data drawn (the stored snapshot nearest to the slider position, as the title
prints it; see [`studio_state`](@ref) for the slider position).
"""
function studio_controls()
    _studio_window()
    w = manager.widgets
    out = NamedTuple{(:name, :kind, :value, :choices, :label, :applies)}[]
    push!(out, (name = :plot_style, kind = :style, value = _public_style(w[:plot_style].selection[]),
                choices = _style_choices(), label = "plot style (`launch_plotter(; style)` names)", applies = :apply_layout))
    for key in (:x_axis, :y_axis, :z_axis, :u_axis, :component, :anim_target, :compare_target, :compare_link,
                :legend_base, :legend_add, :line_target)
        haskey(w, key) || continue
        label = key === :u_axis ? join(filter(!isempty, [_MENU_LABELS[key], _statistics_hint()]), "; ") :
                key === :x_axis && manager.mode[] === :eulerian ?
                _MENU_LABELS[key] * " (an entry :stat|dim puts the statistic on the x axis, against the dependent field)" :
                _MENU_LABELS[key]
        push!(out, (name = key, kind = :menu, value = w[key].selection[], choices = Any[o[2] for o in w[key].options[]],
                    label = label, applies = _control_step(key)))
    end
    for key in (:plot_width, :plot_height, :compare_columns)
        haskey(w, key) || continue
        nb = w[key]
        push!(out, (name = key, kind = :number, value = nb.selection[], choices = (nb.lo, nb.hi),
                    label = _NUMBER_LABELS[key], applies = :apply_layout))
    end
    for (key, label) in sort!(collect(_VALUES_CONTROLS), by = first)
        haskey(w, key) && push!(out, (name = key, kind = :values, value = w[key].selection[], choices = nothing,
                                      label = label, applies = :apply_layout))
    end
    config = manager.active_config
    isnothing(config) || push!(out, (name = :methods, kind = :methods, value = copy(config.defaults),
                                     choices = sort!(collect(keys(config.methods))),
                                     label = "active methods, in drawing order", applies = :run))
    for key in _shown_sliders()
        st = _slider_state(key)
        # (a dimension: the coordinate of the data drawn, nearest to the slider position, as the title prints it)
        label = startswith(String(key), "param_") ? "swept parameter (shown: $(st.shown))" :
                isequal(st.drawn, st.value) ? "dimension" :
                "dimension (the data drawn, nearest to the slider at $(_fmt_value(st.value)))"
        push!(out, (name = st.name, kind = :slider, value = st.drawn, choices = _slider_choices(key), label = label,
                    applies = :none))
    end
    for (name, (key, label)) in pairs(_STUDIO_BUTTONS)
        haskey(w, key) && push!(out, (name = name, kind = :button, value = nothing, choices = nothing, label = label,
                                      applies = :none))
    end
    return out
end

# The plot styles the data allows, by their user-facing names: what the page of all plot styles offers (the grid
# styles, and the particle styles matching the dimension of the particles)
function _style_choices()
    grid = Symbol[o[2] for b in (:lines, :scatter, :contour, :heatmap, :volume) for o in EULERIAN_PLOT_STYLE_OPTIONS[b]]
    manager.mode[] === :eulerian && !isempty(manager.allowed_styles) && filter!(in(manager.allowed_styles), grid)
    return Symbol[grid; _particle_styles_for_data()]
end

# The values a slider offers: its numbers, or the swept values of a non-numeric parameter
function _slider_choices(key)
    rng = collect(manager.widgets[key].range[])
    vals = _param_values(key)
    return isnothing(vals) || _is_numeric_sweep(vals) ? rng : vals
end

# The swept values of the parameter behind a parameter slider (`nothing` for dimension sliders)
function _param_values(key)
    param = get(manager.param_map, key, nothing)
    (isnothing(param) || isempty(manager.plot_data[])) && return nothing
    pd = _primary_sweep(manager.plot_data[])
    i = findfirst(==(param), pd.active_param_keys)
    return isnothing(i) ? nothing : pd.active_param_values[i]
end

"""
    studio_set!(name => value, ...; apply = true) -> NamedTuple

Sets controls of the studio, as a person would in the window, and applies them: sliders (by parameter or dimension
name, e.g. `:N => 128` or `:t => 1.5`; the nearest slider value is taken, non-numeric sweeps by their value), menus
(`:x_axis => :t`, `:u_axis => :l2error`, `:compare_target => :methods`, … by value or label), the plot style
(`:plot_style => :heatmap_surface`, also groups such as `:contour`), the numbers of the layout (`:plot_width => 600`)
and the active methods (`:methods => [:upwind, :exact]`). See [`studio_controls`](@ref) for the names, values and
choices. With `apply = true` the button a change needs is pressed afterwards (*Update Plot*, *Apply Layout* or *Run
Simulation*, once for all changes, also if a change made before is still pending). The changes of one call are made
in the order the controls depend on each other, whatever order they are given in: the plot style, the methods, the
layout and comparison, the axes (x, y, z, then the dependent field, whose statistics depend on the axes), and the
sliders after the rest is applied: a slider that a change frees (e.g. the former compare target) can be set in the
same call (with `apply = false` it is still disabled then, and the call throws), and a slider the same call puts on a
plot axis or into the comparison is left as it is (the status line names it). Every name is checked before anything
is set; an invalid name or value throws an `ArgumentError` that lists the valid ones, and leaves the studio as it was
before the call (a value found invalid only after earlier controls were set, e.g. a dependent field the new axes don't
offer, returns those controls to their former values). Returns `(values, status)`: the
value each control has now (for a dimension slider the time or coordinate of the data drawn, the stored snapshot
nearest to the slider, as in [`studio_controls`](@ref)) and the status line.

Statistics are dependent fields (`:u_axis`) over the dimensions they keep or over swept parameters, in a 1D grid style
(particle data is converted). They are computed by the run for the statistics registered before it: call
`set_stat_preset!("hyperbolic")` (errors, mass, norms) or `register_stat!` first, then run (`launch_plotter` or
`studio_press!(:run)`); without statistics, the solution is the only dependent field. Then an error over time is
`studio_set!(:plot_style => :lines, :x_axis => :t, :u_axis => :l1error)`, over a swept parameter
`studio_set!(:x_axis => :N, :u_axis => :l1error)`. The latter takes each run at its stored time nearest to the `:t`
slider (runs with other time steps can differ there; for convergence studies use a common output time or a statistic
of the final state). For lines with markers use `:plot_style => :scatter_lines`.

```julia
studio_set!(:plot_style => :heatmap, :x_axis => :x, :y_axis => :t)
studio_set!(:N => 128)
studio_set!(:compare_target => :methods, :compare_columns => 3)
studio_set!(:compare_target => :epsilon, :compare_values => [1e-2, 1e-4])   # (some of the swept values)
studio_set!(:line_target => :ic)   # (1D plots: a line per method and initial condition)
studio_set!(:compare_target => :none, :cfl => 0.5)   # (the slider the comparison held)
```
"""
function studio_set!(changes::Pair...; apply::Bool = true)
    _studio_window()
    isempty(changes) && throw(ArgumentError("studio_set!(name => value, ...): nothing to set (see studio_controls())"))
    names = Symbol[Symbol(first(c)) for c in changes]
    foreach(_check_control_name, names)   # (nothing is set or pressed before every name is known)
    steps = Symbol[]
    before, failures = _status_text(), manager.render_failures
    # in the order the controls depend on each other (the style decides the axes, the x axis the statistics the dependent
    # field offers, ...), and the sliders after the rest is applied (e.g. a slider the comparison held)
    ordered = sort!(collect(Pair{Symbol, Any}, Symbol(first(c)) => last(c) for c in changes), by = c -> _control_rank(first(c)))
    sliders = filter(c -> _control_rank(first(c)) == _SLIDER_RANK, ordered)
    enabled = Dict(n => _slider_enabled(n) for (n, _) in sliders)   # (before the other changes of this call)
    # (the values of the sliders that are usable now are checked before anything is set or pressed; a change of the
    # methods or the style may change their ranges: then they are checked when they are set)
    if !any(n -> n in (:methods, :plot_style), names)
        foreach(((n, v),) -> enabled[n] && _slider_target(n, _slider_key(n), v), sliders)
    end
    # (a value that turns out invalid on the way, e.g. a menu value or a slider freed by the call, throws after earlier
    # controls were set and maybe applied: then the controls return to their state before the call)
    saved = _controls_snapshot()
    pressed = nothing
    skipped = Symbol[]   # sliders this call put on a plot axis or into the comparison: left as they are
    try
        for (n, value) in ordered
            _control_rank(n) == _SLIDER_RANK && continue
            push!(steps, _set_control!(n, value))
        end
        if apply && !isempty(sliders)
            pressed = _apply_steps!(steps)
            empty!(steps)
        end
        for (n, value) in sliders
            if apply && enabled[n] && !_slider_enabled(n)
                push!(skipped, n)
                continue
            end
            push!(steps, _set_control!(n, value))
        end
        if apply
            last_press = _apply_steps!(steps)
            isnothing(last_press) || (pressed = last_press)
        end
    catch
        _restore_controls!(saved, !isnothing(pressed))
        rethrow()
    end
    _run_time_axis_rebuild!()   # (a slider moved to a run with other times: the comparison / lines over time follow)
    note = isempty(skipped) ? "" : "; not set: $(join(repr.(skipped), ", ")) (disabled by this call: a plot axis, the " *
                                    "compare target, or not kept by the dependent field)"
    reported = _status_text() != before || manager.render_failures != failures ?
               (manager.widgets[:status][], manager.widgets[:status_color][]) : nothing
    released = apply && _release_stale_view!()   # (a view set by the API showed the old variables)
    # (the status line tells the person at the window what happened, unless the step reported something itself)
    if isnothing(reported)
        _status!("Set " * join(("$(first(c)) = $(_short(repr(last(c)), 30))" for c in changes), ", ") *
                 (isnothing(pressed) ? (any(!=(:none), steps) ? " (not applied yet)" : "") : " ($pressed)") *
                 (released ? "; the view set before follows the data again" : "") * note * ".", :ok)
    else
        manager.widgets[:status][], manager.widgets[:status_color][] = reported
        isempty(note) || (manager.widgets[:status][] = rstrip(manager.widgets[:status][], '.') * note * ".")
    end
    return (values = _control_values(names), status = _status_text())
end

# The value of each control in `names`, under the name given (a slider also by its widget key, `:param_1`, or a joint
# sweep by its first parameter; also a slider that is disabled now, which `studio_controls` doesn't list)
function _control_values(names)
    controls = studio_controls()
    now = Dict{Symbol, Any}()
    for n in names
        key = _control_rank(n) == _SLIDER_RANK ? _slider_key(n) : nothing
        if isnothing(key)
            i = findfirst(c -> c.name === n, controls)
            isnothing(i) || (now[n] = controls[i].value)
        else
            now[n] = _slider_state(key).drawn
        end
    end
    return now
end

# The controls `studio_set!` changes, as they are now (see `_restore_controls!`)
function _controls_snapshot()
    w = manager.widgets
    config = manager.active_config
    return (style = _public_style(w[:plot_style].selection[]),
            methods = isnothing(config) ? nothing : copy(config.defaults),
            menus = [k => w[k].selection[] for k in sort!(collect(keys(_MENU_LABELS)), by = _control_rank) if haskey(w, k)],
            boxes = [k => w[k].selection[] for k in [collect(keys(_NUMBER_LABELS)); collect(keys(_VALUES_CONTROLS))] if haskey(w, k)],
            sliders = [k => w[k].value[] for k in _slider_keys() if haskey(w, k) && w[k] isa Makie.Slider],
            flags = [k => manager.flags[k][] for k in (:Simulation, :Layout, :Plot)],
            status = (w[:status][], w[:status_color][]))
end

# Returns the controls to the state `saved` (`_controls_snapshot`) after a `studio_set!` that failed midway: in the order
# they depend on each other, and, if the call has pressed a button, applied again (drawn as before the call when
# nothing was pending then), with the pending changes and the status line of before. Never throws (the call's own error
# is the one to report).
function _restore_controls!(saved, pressed::Bool)
    w = manager.widgets
    try
        config = manager.active_config
        if !isnothing(config) && !isnothing(saved.methods) && config.defaults != saved.methods
            config.defaults = copy(saved.methods)
            manager.flags[:Simulation][] = true
        end
        _public_style(w[:plot_style].selection[]) === saved.style || _set_public_style!(w[:plot_style], saved.style)
        for (k, v) in saved.menus
            i = findfirst(o -> isequal(o[2], v), w[k].options[])
            isnothing(i) || w[k].i_selected[] == i || (w[k].i_selected[] = i)
        end
        for (k, v) in saved.boxes
            w[k] isa NumberBox ? _set_number!(w[k], v) : _set_values_text!(w[k], v)
        end
        if pressed
            f = manager.flags
            button = f[:Simulation][] ? :run : f[:Layout][] ? :apply_layout : f[:Plot][] ? :update_plot : nothing
            isnothing(button) || _press!(button)
        end
        for (k, v) in saved.sliders
            isequal(w[k].value[], v) || set_close_to!(w[k], v)
        end
        for (k, v) in saved.flags
            manager.flags[k][] == v || (manager.flags[k][] = v)
        end
        w[:status][], w[:status_color][] = saved.status
    catch e
        e isa InterruptException && rethrow()
        @warn "studio_set!: the controls could not be restored after the error" exception = e
    end
    return nothing
end

# Throws the error `studio_set!` gives for a name that is no control (before anything is set)
function _check_control_name(n::Symbol)
    w = manager.widgets
    (n in (:plot_style, :methods) || (n in keys(_MENU_LABELS) && haskey(w, n)) || (haskey(_VALUES_CONTROLS, n) && haskey(w, n)) ||
     (n in keys(_NUMBER_LABELS) && haskey(w, n)) || !isnothing(_slider_key(n))) && return nothing
    n in _unslid_parameters() && throw(_unslid_error(n))
    throw(_no_control_error(n))
end

_unslid_error(n) = ArgumentError("parameter :$n is swept but has no slider: the window has $(manager.max_params) " *
    "parameter slider(s) and draws its first value; open the studio with more (set_max_params!(" *
    "$(manager.max_params + length(_unslid_parameters()))) before launch_plotter)")
_no_control_error(n) = ArgumentError("studio_set!: no control named :$n; controls: " *
                                     join((repr(c.name) for c in studio_controls() if c.kind !== :button), ", "))

_slider_enabled(n) = (key = _slider_key(n); !isnothing(key) && length(manager.widgets[key].range[]) > 1)

# The order `studio_set!` sets controls in (stable within a rank)
const _SLIDER_RANK = 9
const _CONTROL_RANKS = Dict(:plot_style => 1, :methods => 2, :compare_target => 3, :compare_link => 3, :compare_columns => 3, :compare_values => 3, :line_target => 3, :line_values => 3,
                            :legend_base => 3, :legend_add => 3, :plot_width => 3, :plot_height => 3, :x_axis => 4,
                            :y_axis => 5, :z_axis => 6, :u_axis => 7, :component => 8, :anim_target => 8)
_control_rank(name::Symbol) = get(_CONTROL_RANKS, name, _SLIDER_RANK)

# An entry of *Compare Values* as text (numbers exactly, so the nearest value is the one meant)
_values_entry(v) = v isa AbstractFloat ? repr(v) : string(v)

function _apply_steps!(steps)
    f = manager.flags
    needs(step, flag) = step in steps || f[flag][]
    any(!=(:none), steps) || return nothing
    button = needs(:run, :Simulation) ? :run : needs(:apply_layout, :Layout) ? :apply_layout :
             needs(:update_plot, :Plot) ? :update_plot : nothing
    isnothing(button) || _press!(button)   # (`studio_set!` releases a stale view itself)
    return button
end

function _set_control!(name::Symbol, value)
    w = manager.widgets
    name === :plot_style && return _set_style_control!(value)
    name === :methods && return _set_methods_control!(value)
    if name in keys(_MENU_LABELS) && haskey(w, name)
        _set_menu_control!(name, w[name], value)
        return _control_step(name)
    end
    if haskey(_VALUES_CONTROLS, name) && haskey(w, name)
        ok = value isa Union{Symbol, AbstractString, Real} || (value isa Union{AbstractVector, Tuple} && !isempty(value))
        ok || throw(ArgumentError("$name = $(repr(value)): " * _VALUES_CONTROLS[name]))
        _set_values_text!(w[name], value isa Union{AbstractVector, Tuple} ? [_values_entry(v) for v in value] : _values_entry(value))
        return :apply_layout
    end
    if name in keys(_NUMBER_LABELS) && haskey(w, name)
        nb = w[name]
        (value isa Integer && nb.lo <= value <= nb.hi) ||
            throw(ArgumentError("$name = $(repr(value)): a whole number from $(nb.lo) to $(nb.hi)"))
        _set_number!(nb, value)
        return :apply_layout
    end
    key = _slider_key(name)
    name in _unslid_parameters() && throw(_unslid_error(name))
    isnothing(key) && throw(_no_control_error(name))
    _set_slider_control!(name, key, value)
    return :none
end

# The swept parameters without a slider (more than `max_params`; the plot shows their first value)
function _unslid_parameters()
    config = manager.active_config
    isnothing(config) && return Symbol[]
    return Symbol[k for k in keys(config.varied) if !(k in values(manager.param_map))]
end

# The joint sweep (`joint_sweep`) whose first parameter is `name`, or `name` itself
function _joint_key(name)
    for k in keys(manager.reverse_map)
        k isa Symbol && startswith(String(k), String(name) * "&") && return k
    end
    return name
end

# The widget key of a slider named by its parameter (a joint sweep also by its first one), its dimension or its key
# (`:param_1`)
function _slider_key(name)
    key = get(manager.reverse_map, name, get(manager.reverse_map, _joint_key(name), name))
    return key in _slider_keys() && haskey(manager.widgets, key) && manager.widgets[key] isa Makie.Slider ? key : nothing
end

_set_slider_control!(name, key, value) = (set_close_to!(manager.widgets[key], _slider_target(name, key, value)); nothing)

# The slider position for `value` (an index for a non-numeric sweep); throws an `ArgumentError` for an invalid value
function _slider_target(name, key, value)
    sl = manager.widgets[key]
    rng = collect(sl.range[])
    length(rng) > 1 || throw(ArgumentError("slider :$name is disabled: it is a plot axis or the compare target, or the " *
                                           "data has a single value for it"))
    vals = _param_values(key)
    target = if !isnothing(vals) && !_is_numeric_sweep(vals)
        # a non-numeric sweep: the slider runs over the indices of its values
        i = findfirst(v -> isequal(v, value) || string(v) == string(value), vals)
        isnothing(i) && throw(ArgumentError("slider :$name has no value $(repr(value)); values: " * join(repr.(vals), ", ")))
        Float64(i)
    else
        value isa Real && isfinite(value) || throw(ArgumentError("slider :$name: a number, got $(repr(value))"))
        lo, hi = extrema(rng)
        tol = (hi - lo) / max(length(rng) - 1, 1) / 2
        (lo - tol <= value <= hi + tol) ||
            throw(ArgumentError("slider :$name = $value is outside its range $(_fmt_value(lo)) … $(_fmt_value(hi))"))
        Float64(value)
    end
    return target
end

function _set_menu_control!(name, menu, value)
    opts = menu.options[]
    i = findfirst(o -> isequal(o[2], value) || string(o[2]) == string(value), opts)
    isnothing(i) && value isa AbstractString &&
        (i = findfirst(o -> lowercase(string(o[1])) == lowercase(strip(value)), opts))
    # (a joint sweep also by its first parameter, as its slider: `:Grid_Ns__1` for `Symbol("Grid_Ns__1&IC_cell")`)
    isnothing(i) && value isa Union{Symbol, AbstractString} &&
        (i = findfirst(o -> o[2] isa Symbol && startswith(String(o[2]), string(value) * "&"), opts))
    if isnothing(i)
        hint = name === :u_axis ? _statistics_hint(Symbol(value)) : ""
        throw(ArgumentError("$name has no option $(repr(value)); options: " *
                            join(("$(repr(o[2])) (\"$(o[1])\")" for o in opts), ", ") * (isempty(hint) ? "" : ". " * uppercasefirst(hint))))
    end
    menu.i_selected[] == i || (menu.i_selected[] = i)
    return nothing
end

# The statistics of the data the dependent field doesn't offer with the current axes (or only `stat`), and how to get
# them: statistics are fields over the dimensions they keep and over swept parameters, plotted with a grid style; for
# data without statistics, how to compute them
function _statistics_hint(stat = nothing)
    data = manager.plot_data[]
    isempty(data) && return ""
    pd = _primary_sweep(data)
    sim = _get_first_valid(pd)
    isnothing(sim) && return ""
    # (no statistics in the data: they are computed by a run, for the statistics registered before it)
    if all(==(:Solution), keys(sim.stats))
        registered = sort!(Symbol[k for k in keys(get_stat_registry()) if k !== :Solution])
        isempty(registered) &&
            return "no statistics are registered, so the solution is the only dependent field: register some before " *
                   "the run that computes them, e.g. set_stat_preset!(\"hyperbolic\") (errors, mass, norms) or " *
                   "register_stat!, then studio_press!(:run)"
        return "the data has no statistics: the registered ones ($(_short(join(repr.(registered), ", "), 120))) are " *
               "computed by a new run, studio_press!(:run)"
    end
    offered = Set(o[2] for o in manager.widgets[:u_axis].options[])
    params = Symbol.(pd.active_param_keys)
    kept(k) = PDEStudioCore.get_kept_dims(k, sim.domain)
    # (registered statistics the data lacks: why they aren't offered)
    missing_hint = _missing_statistics_hint(sim, stat)
    # (a statistic that keeps no dimension needs a swept parameter to be plotted over)
    stats = sort!(Symbol[k for k in keys(sim.stats) if k !== :Solution && !(k in offered) && (isnothing(stat) || k === stat) &&
                         (!isempty(kept(k)) || !isempty(params))])
    isempty(stats) && return missing_hint
    isempty(missing_hint) || return _offered_hint(stats, sim, pd, kept, params) * "; " * missing_hint
    return _offered_hint(stats, sim, pd, kept, params)
end

# The kind of a registered statistic by its `calc_stat` methods: `:data`, `:reference` (it takes the reference's
# values) or `:none` (PDEStudioCore's own test where it has one)
function _registered_stat_kind(name::Symbol)
    isdefined(PDEStudioCore, :_stat_kind) && return PDEStudioCore._stat_kind(name)
    calc = PDEStudioCore.calc_stat
    return Base.invokelatest() do
        !isempty(methods(calc, Tuple{Val{name}, Any, Any, PDEStudioCore.DomainInfo})) ? :data :
        !isempty(methods(calc, Tuple{Val{name}, Any, Any, Any, PDEStudioCore.DomainInfo})) ? :reference : :none
    end
end

# Why registered statistics the data `sim` lacks (only `stat`, if given) aren't offered as dependent fields: those that
# compare with a reference need a configuration with one, those of the data alone a run that computes them
function _missing_statistics_hint(sim, stat = nothing)
    registered = Symbol[k for k in keys(get_stat_registry()) if k !== :Solution && !haskey(sim.stats, k) &&
                                                                 (isnothing(stat) || k === stat)]
    isempty(registered) && return ""
    sort!(registered)
    config = manager.active_config
    has_ref = !isnothing(config) && !isnothing(config.reference)
    kinds = Dict(k => _registered_stat_kind(k) for k in registered)
    ref = filter(k -> kinds[k] === :reference, registered)
    data = filter(k -> kinds[k] === :data, registered)
    names(v) = _short(join(repr.(v), ", "), 120)
    parts = String[]
    isempty(ref) || push!(parts,
        "$(names(ref)) $(length(ref) == 1 ? "is a registered statistic" : "are registered statistics") that " *
        "compare$(length(ref) == 1 ? "s" : "") with the reference (reference layer), not in the data: " *
        (has_ref ? "the runs were stored without them; set_compute!(true) and studio_press!(:run) evaluate them" :
                   "the configuration has no reference, so they are never evaluated") *
        " (a change of a stored statistic relative to its first value, e.g. the drift of :mass, is a display " *
        "transform: studio_option!(:y_axis_1d, :transform, :abs_relative_change))")
    isempty(data) || push!(parts,
        "$(names(data)) $(length(data) == 1 ? "is" : "are") registered but not in the data: the runs were computed " *
        "without $(length(data) == 1 ? "it" : "them"); set_compute!(true) and studio_press!(:run) compute " *
        (length(data) == 1 ? "it" : "them"))
    return join(parts, "; ")
end

# How to plot the statistics `stats` the data has but the dependent field doesn't offer with the current axes
function _offered_hint(stats, sim, pd, kept, params)
    s1 = first(stats)
    axis = !isempty(kept(s1)) ? first(kept(s1)) : first(params)
    over(k) = join([isempty(kept(k)) ? String[] : ["over $(join(repr.(kept(k)), ", "))"];
                    isempty(params) ? String[] : ["over a swept parameter"]], " or ")
    what, how = length(stats) == 1 ? ("the statistic $(repr(s1))", over(s1)) :
                ("statistics ($(_short(join(repr.(stats), ", "), 120)))",
                 allequal(kept.(stats)) ? over(s1) :
                 "over the dimensions each keeps" * (isempty(params) ? "" : " or a swept parameter"))
    # a 1D style: a 2D/3D style needs as many axes the statistic is plotted over (particle styles: a grid style)
    style_dim = get(PLOT_DIM_MAP, manager.widgets[:plot_style].selection[], 1)
    one_d = manager.mode[] === :lagrangian || style_dim > 1
    where_ = !one_d ? "" : manager.mode[] === :lagrangian ? " in a 1D grid style (the particles are converted)" : " in a 1D grid style"
    example = "studio_set!(" * (one_d ? ":plot_style => :lines, " : "") * ":x_axis => $(repr(axis)), :u_axis => $(repr(s1)))"
    return "$what: plotted $how$where_, e.g. $example"
end

function _set_style_control!(value)
    style = value isa Symbol || value isa AbstractString ? Symbol(value) :
            throw(ArgumentError("plot_style: a style name such as :heatmap_flat, got $(repr(value))"))
    _is_plot_style_name(style) || throw(ArgumentError("plot_style = :$style is no plot style; styles: " *
                                                       join(repr.(_style_choices()), ", ")))
    public = _resolve_plot_style(style)
    if style === :particles && !(public in _style_choices())   # the particles' dimension picks the style
        public = first(_particle_styles_for_data())
    end
    public in _style_choices() || throw(ArgumentError("plot_style = :$public is not available for this data; " *
                                                       "available: " * join(repr.(_style_choices()), ", ")))
    _set_public_style!(manager.widgets[:plot_style], public)
    return :apply_layout
end

function _set_methods_control!(value)
    config = manager.active_config
    isnothing(config) && throw(ArgumentError("methods: no configuration is bound"))
    ms = value isa Union{Symbol, AbstractString} ? [Symbol(value)] :
         value isa Union{AbstractVector, Tuple} ? Symbol[Symbol(v) for v in value] :
         throw(ArgumentError("methods: a list of method names, got $(repr(value))"))
    isempty(ms) && throw(ArgumentError("methods: at least one method"))
    known = isempty(config.methods) ? [DEFAULT_METHOD] : collect(keys(config.methods))
    unknown = setdiff(ms, known)
    isempty(unknown) || throw(ArgumentError("methods: unknown $(join(repr.(unknown), ", ")); methods: " *
                                            join(repr.(sort!(known)), ", ")))
    if unique(ms) != config.defaults
        config.defaults = unique(ms)
        manager.flags[:Simulation][] = true
        _status!("Active methods: $(join(unique(ms), ", ")). Run Simulation to apply.", :ok)
    end
    return :run
end

"""
    studio_press!(name) -> String

Presses a button of the studio: `:run` (*Run Simulation*), `:apply_layout`, `:update_plot` or `:lock_camera`
(toggles the camera lock; a view set by the `studio_*` camera functions is then the person's own and stays). The work
is done when it returns; it returns the status line. Like [`studio_set!`](@ref), a press that changes the plotted
variables, the style or the comparison releases a view set before (see [`studio_view!`](@ref)).
"""
function studio_press!(name::Symbol)
    _studio_window()
    haskey(_STUDIO_BUTTONS, name) ||
        throw(ArgumentError("studio_press!: no button :$name; buttons: " * join(repr.(keys(_STUDIO_BUTTONS)), ", ")))
    failures = manager.render_failures
    _press!(name)
    reported = (manager.widgets[:status][], manager.widgets[:status_color][])
    name in (:run, :apply_layout, :update_plot) && _release_stale_view!()   # (e.g. after `studio_set!(…; apply = false)`)
    manager.render_failures == failures || ((manager.widgets[:status][], manager.widgets[:status_color][]) = reported)
    return _status_text()
end

_press!(name::Symbol) = (manager.widgets[_STUDIO_BUTTONS[name][1]].clicks[] += 1; nothing)

# --- the look (the UI tab) -------------------------------------------------------------------------------------

"""
    studio_options([scope]) -> Dict

The options of the look (the *UI* tab), by scope: `:plot_style` (colours, colormap, line width, levels, …),
`:labels` (title and axis labels; a label enclosed in dollar signs, `"\$\\delta\$"` or `L"\\delta"`, is drawn as math),
`:axis_general` (font sizes, and `font`: the font of all text of the plots, `"default"`, the exact name of an
installed font such as `"Liberation Serif"`, or the path of a font file; an unknown one is refused),
`colorbar_gap` (the space between a 3D plot and its colourbar) and `aspect` (`:auto`, or `:equal`: one unit of x as
long as one unit of y in the 2D plots, see [`studio_option!`](@ref)), the axis scopes (`:x_axis_1d`, `:y_axis_1d` for 1D
plots, `:x_axis_nd`, `:y_axis_nd`, `:z_axis_3d` for 2D and 3D plots: log scale, limits, ticks, …), `:hud` and
`:outliers_extrema`. `:y_axis_1d` also has `transform`, the display transform of the 1D curves (`:none`, `:abs`,
`:change`, `:relative_change`, `:abs_relative_change`, `:diff`, `:ratio_to`; see `PDEStudio.CURVE_TRANSFORMS`), and
`transform_reference`, the method of `:ratio_to`. The axes of 1D plots (`:x_axis_1d`, `:y_axis_1d`) also take values
that a log scale can't draw: `log_floor` (a number > 0; 0: none) draws the values at or below it at the floor of a
log axis, marked by a dotted line and a tick label `≤ floor`, and `symlog` (true: instead of `log_scale`) a scale
linear for `|v| ≤ linthresh` and logarithmic beyond (`linthresh` 0: the decade of the smallest magnitude drawn that
isn't zero). Every axis scope also takes ticks of its own: `ticks` (tick values, `[]`: automatic) and `tick_labels`
(texts of tick values, `Dict(value => "text")`, math in dollar signs; the other ticks keep the axis's labels). Returns
a copy; change them with [`studio_option!`](@ref).
"""
function studio_options()
    return Dict{Symbol, Dict{Symbol, Any}}(s => deepcopy(manager.ui[s]) for s in UI_SCOPES if haskey(manager.ui, s) && s !== :export)
end
function studio_options(scope::Symbol)
    _check_ui_scope(scope)
    return deepcopy(manager.ui[scope])
end

function _check_ui_scope(scope)
    (scope !== :export && haskey(manager.ui, scope)) ||
        throw(ArgumentError("no option scope :$scope; scopes: " *
                            join(repr.(s for s in UI_SCOPES if haskey(manager.ui, s) && s !== :export), ", ")))
    return nothing
end

"""
    studio_option!(scope, key, value) -> String

Changes an option of the look, as the *UI* tab does (see [`studio_options`](@ref) for the scopes and keys), checked
like the tab's input, and redraws: e.g. `studio_option!(:plot_style, :color_map, :plasma)`,
`studio_option!(:y_axis_1d, :log_scale, true)` or `studio_option!(:labels, :title, "Advection")`. Returns the
status line. `studio_option!(:y_axis_1d, :transform, :abs_relative_change)` draws the 1D curves transformed (here
`|u / u₀ − 1|`, `u₀` the first value), with the values that `studio_data`, `studio_rates` and `studio_export_data`
report; the data is not changed. `studio_option!(:y_axis_1d, :log_floor, 1e-16)` draws the zeros of a log axis at
1e-16 (an exactly conserved quantity stays visible), `studio_option!(:y_axis_1d, :symlog, true)` switches to a symlog
scale (and `log_scale` off; switching `log_scale` on switches `symlog` off).
`studio_option!(:axis_general, :aspect, :equal)` draws the 2D plots (heatmaps, contours, 2D particles) with one unit
of x as long as one unit of y: exports and figure panels keep the axis width (`axis_size`, else the window's Plot
Width) and take the height from the drawn limits, the window fits the plot area into its cell. 1D and 3D plots and
log or symlog axes are drawn as with `:auto` ([`describe_studio`](@ref) says why); `studio_state().plots[i].aspect`
says what is drawn.
`studio_option!(:x_axis_1d, :ticks, [0.01, 0.1, 1, 1000])` and `studio_option!(:x_axis_1d, :tick_labels,
Dict(1000 => "∞"))` draw ticks at those values and the one at 1000 labelled ∞, e.g. a Knudsen number ∞ run at a
finite stand-in value (the data is drawn where it is; a log axis drops ticks that aren't positive).
"""
function studio_option!(scope::Symbol, key::Symbol, value)
    _studio_window()
    _check_ui_scope(scope)
    target = manager.ui[scope]
    _is_removed_ui_option(scope, key) &&
        throw(ArgumentError("the option :$key of scope :$scope was removed (it did nothing); see `REMOVED_UI_OPTIONS`"))
    haskey(target, key) || throw(ArgumentError("scope :$scope has no option :$key; options: " *
                                               join(repr.(sort!(collect(keys(target)))), ", ")))
    default = _option_default(scope, key, target[key])
    reason = something(_option_type_reason(key, default, value), Some(_invalid_ui_reason(key, value)))
    isnothing(reason) || throw(ArgumentError("$scope.$key = $(repr(value)) is not a valid $reason"))
    if key === :method_index
        n = length(manager.methods[])
        1 <= value <= max(n, 1) || throw(ArgumentError("method_index = $value: the studio draws $n method(s), give 1…$n"))
    end
    if key === :transform_reference && value !== :none
        known = isnothing(manager.active_config) ? manager.methods[] : collect(keys(manager.active_config.methods))
        value in known || throw(ArgumentError("transform_reference = $(repr(value)): not a method of the studio; methods: " *
                                              join(repr.(sort(known)), ", ")))
    end
    failures = manager.render_failures
    key === :colors && !(value isa AbstractVector) && _valid_color(value) && (value = Any[value])   # (a list of one)
    key === :more_insets && (value = Any[Tuple(e) for e in value])   # (shown and saved as a plain list of tuples)
    # (a list option takes a tuple as its list; a colour tuple such as (:red, 0.5) stays one colour)
    target[key] = value isa Tuple && default isa AbstractVector && !(key in _COLOR_UI_KEYS) ? collect(Any, value) : value
    manager.category_refusal = ""
    _after_editor_change!(:ui, scope, key, target)
    if key === :categorical && value === true && !isempty(manager.category_refusal)
        # (too many values for categories: refused, the option stays off)
        reason = manager.category_refusal
        target[key] = false
        _after_editor_change!(:ui, scope, key, target)
        _status!("Categorical colours refused: $reason.", :error)
        throw(ArgumentError("plot_style.categorical = true refused: $reason (see `MAX_CATEGORIES`)"))
    end
    # (a drawing that failed reports itself in the status line: keep that)
    manager.render_failures == failures && _change_status!(:ui, scope, key, target)
    return _status_text()
end

"""
    studio_clip!(axis, value; side = :below, thickness = 0) -> String

Clips the 3D particle plot (`particles_3d`): only the particles on one side of the plane `axis = value` are drawn,
`side = :below` (`axis ≤ value`) or `:above` (`axis ≥ value`); with `thickness > 0` the particles of the slab
`|axis - value| ≤ thickness / 2` (the side doesn't matter then). `axis` is a dimension of the particles (e.g. `:x`,
`:y`, `:z`). The clip is a view filter: the axis box keeps the extent of all particles, [`studio_data`](@ref) returns
the particles drawn, and the colour range is that of the drawn particles unless `color_range` is set. It is part of
the look (`plot_style`: `clip_axis`, `clip_value`, `clip_side`, `clip_thickness`, also on the *3D Scatter* page of
the UI tab) and is saved with it; other styles ignore it. [`studio_clear_clip!`](@ref) removes it. Returns the status
line.
"""
function studio_clip!(axis::Symbol, value::Real; side::Symbol = :below, thickness::Real = 0.0)
    _studio_window()
    axis === :none && return studio_clear_clip!()
    for (k, v) in ((:clip_value, value), (:clip_side, side), (:clip_thickness, thickness))
        reason = _invalid_ui_reason(k, v)
        isnothing(reason) || throw(ArgumentError("$k = $(repr(v)) is not a valid $reason"))
    end
    _, data = _get_active_sim_data(manager.plot_data[])
    if !isnothing(data)
        spatial = Symbol[k for k in data.domain.dim_keys if k !== data.domain.time_dim]
        axis in spatial || throw(ArgumentError("clip axis :$axis is not a dimension of the particles; give one of " *
                                               join(repr.(spatial), ", ")))
    end
    target = manager.ui[:plot_style]
    target[:clip_axis], target[:clip_value] = axis, Float64(value)
    target[:clip_side], target[:clip_thickness] = side, Float64(thickness)
    failures = manager.render_failures
    _after_editor_change!(:ui, :plot_style, :clip_axis, target)
    if manager.render_failures == failures
        what = thickness > 0 ? "the slab |$axis - $value| ≤ $(thickness / 2)" : "$axis $(side === :above ? "≥" : "≤") $value"
        style = _public_style(manager.active_plot_type)
        _status!("Clip: drawing the particles with $what" *
                 (style === :particles_3d ? "." : " (in the 3D particle plot; $style ignores it)."), :ok)
    end
    return _status_text()
end

"""
    studio_clear_clip!() -> String

Removes the clip of the 3D particle plot ([`studio_clip!`](@ref)): all particles are drawn again. Returns the status
line.
"""
function studio_clear_clip!()
    _studio_window()
    target = manager.ui[:plot_style]
    target[:clip_axis] = :none
    _after_editor_change!(:ui, :plot_style, :clip_axis, target)
    _status!("Clip removed: all particles are drawn.", :ok)
    return _status_text()
end

# The built-in default of an option (its type is the type the option takes), or its current value for options
# without one
function _option_default(scope, key, current)
    template = scope in UI_AXIS_SCOPES ? MASTER_UI_DICT[scope] : get(MASTER_UI_DICT, scope, Dict{Symbol, Any}())
    return get(template, key, current)
end

# Options that count something: whole numbers only
const _WHOLE_NUMBER_OPTIONS = (:levels, :tick_count, :method_index, :animation_FPS, :dpi,
                               :rasterization_quality, :mp4_compression)

# Why `val` doesn't fit the option `key` whose default is `default` (the types the UI tab keeps), or `nothing`;
# colours and colormaps are checked by `_invalid_ui_reason`.
function _option_type_reason(key, default, val)
    key in (_COLOR_UI_KEYS..., :color_map) && return nothing
    old = default
    old isa Bool && return val isa Bool ? nothing : "true or false"
    key in _WHOLE_NUMBER_OPTIONS && return val isa Integer && !(val isa Bool) ? nothing : "whole number"
    old isa Real && return val isa Real && !(val isa Bool) && isfinite(val) ? nothing : "number"
    old isa AbstractString && return val isa AbstractString ? nothing : "text (a String)"
    old isa Symbol && return val isa Symbol ? nothing : "name (a Symbol, e.g. :$old)"
    old isa AbstractVector && return val isa Union{AbstractVector, Tuple} ? nothing : "list (a vector)"
    return nothing
end

# --- the plotted numbers ---------------------------------------------------------------------------------------

"""
    studio_data(plot = 1) -> NamedTuple

The numbers subplot `plot` draws, per method: `(plot, variables, methods)` where `variables` names what the axes
show (`x`, `y`, `z`, the dependent field `u` and its component) and `methods[m]` holds the drawn coordinates and
values of method `m` (`x`, `y`, `z`, `u` for grid data, `points` and `u` for particles), as plotted (after the
display resolution). Use it to compute with what is shown instead of reading it from an image. `labels[m]` is what
the legend calls curve `m`: with *Lines* over time or a swept parameter (`:line_target`) the curves are keyed
`Symbol("method##k")`, method `method` at the `k`-th value of the lines (e.g. `Symbol("explicit##2")`, labelled
`"explicit, R = 0.6"`), and [`studio_rates`](@ref), [`studio_state`](@ref) and [`describe_studio`](@ref) use the same
keys. `series[label]` holds the External Series the subplot draws ([`studio_add_series!`](@ref)) as `(x, y, errors)`:
the points as given, `y` in the vertical variable (the dependent field of a 1D plot, the y variable of a 2D plot),
`errors` the `(down, up)` of each point or `nothing`; empty when the subplot doesn't show their axes.
"""
function studio_data(plot::Integer = 1)
    n = length(_plot_axes())
    1 <= plot <= n || throw(ArgumentError("plot = $plot: there are $n plot(s)"))
    caches = get(manager.caches, plot, Dict{Symbol, AbstractPlotCache}())
    data = Dict{Symbol, Any}()
    for (m, c) in caches
        data[m] = c isa EulerianPlotCache ?
            (x = deepcopy(c.obs_x[]), y = deepcopy(c.obs_y[]), z = deepcopy(c.obs_z[]), u = deepcopy(c.obs_u[])) :
            (points = deepcopy(c.obs_pts[]), u = deepcopy(c.obs_u[]))
    end
    a = studio_state().axes
    return (plot = plot, variables = a, methods = data, labels = Dict{Symbol, String}(m => frontend_key(m) for m in keys(data)),
            series = _subplot_series(plot))
end

# The External Series subplot `plot` draws, in their order: label => (x, y, errors) (an ordered list of pairs)
_subplot_series_list(plot::Integer) =
    [label => (x = x, y = u, errors = errs)
     for (label, x, u, errs) in _shown_series(_subplot_field(manager.widgets[:u_axis].selection, plot)[])]
_subplot_series(plot::Integer) = haskey(manager.widgets, :u_axis) ?
    Dict{String, Any}(_subplot_series_list(plot)) : Dict{String, Any}()

# Whether the plot style shown is a 1D style (curves over x; External Series are curves of the dependent field)
_style_is_1d() = (st = _base_style(manager.active_plot_type); get(PLOT_DIM_MAP, st, 1) == 1 && !is_surface(st))

# The External Series of 1D subplot `plot` as curves `label => (x, u)` sorted by x, in their order (none in 2D plots)
function _series_curves(plot::Integer)
    (_style_is_1d() && haskey(manager.widgets, :u_axis)) || return Pair{String, Tuple{Vector{Float64}, Vector{Float64}}}[]
    return [label => _curve_points((x = s.x, u = s.y)) for (label, s) in _subplot_series_list(plot)]
end

# The name of a curve in an export: the legend's name of a method or line, the label of an External Series
_series_name(m) = m isa AbstractString ? String(m) : frontend_key(m)

# The key of the series `label` in `studio_rates`: `Symbol(label)`, or `Symbol("label (series)")` where a curve of
# the studio already has that key
_series_rate_key(label, taken) = (k = Symbol(label); k in taken ? Symbol(label, " (series)") : k)

"""
    studio_rates(plot = 1) -> Dict{Symbol, Vector{Float64}}

The local slopes of the curves of 1D subplot `plot` on log-log axes, per method (or line, see *Lines*): entry `k` is
`Δlog u / Δlog x` between the `k`-th and the `k+1`-th point in the order of `x`. For an error over a swept grid size
`N` the observed order of convergence is `-slope`; over a step size `h` it is the slope. Pairs with a value or
coordinate that isn't positive and finite give `NaN`, as do points drawn at the floor of a log axis (`log_floor`).
[`describe_studio`](@ref) lists them when the x axis is a swept
parameter; [`studio_export_data`](@ref) writes them with the plotted numbers. The keys are those of
[`studio_data`](@ref) (with *Lines*: `Symbol("method##k")`), whose `labels` give the legend's name of each. The
External Series the subplot draws ([`studio_add_series!`](@ref), e.g. the errors a paper reports) are included under
`Symbol(label)` (`Symbol("label (series)")` if a method or line already has that key).
"""
function studio_rates(plot::Integer = 1)
    out = Dict{Symbol, Vector{Float64}}()
    for (m, c) in studio_data(plot).methods
        xu = _curve_points(c)
        isnothing(xu) && continue
        out[m] = _loglog_slopes(_off_floor(xu...)...)
    end
    taken = Set(keys(out))
    for (label, xu) in _series_curves(plot)
        out[_series_rate_key(label, taken)] = _loglog_slopes(_off_floor(xu...)...)
    end
    return out
end

# The points of a curve with the values drawn at the floor of a log axis (`log_floor`) as NaN: they are not data
function _off_floor(x, u)
    fx, fy = _log_floor(_axis_ui(:x_axis)), _log_floor(_axis_ui(:y_axis))
    off(v, f) = f > 0 ? [a <= f ? NaN : a for a in v] : v
    return off(x, fx), off(u, fy)
end

# The points of a 1D curve `(x, u)` sorted by x, or `nothing` for other data
function _curve_points(c)
    hasproperty(c, :x) || return nothing
    x, u = c.x, c.u
    (x isa AbstractVector && u isa AbstractVector && length(x) == length(u) && all(v -> v isa Real, x) &&
     all(v -> v isa Real, u)) || return nothing
    p = sortperm(x)
    return Float64.(x[p]), Float64.(u[p])
end

_loglog_slopes(x, u) = [x[k] > 0 && x[k + 1] > 0 && u[k] > 0 && u[k + 1] > 0 && isfinite(u[k]) && isfinite(u[k + 1]) &&
                        x[k + 1] != x[k] ? log(u[k + 1] / u[k]) / log(x[k + 1] / x[k]) : NaN for k in 1:length(x) - 1]

"""
    studio_export_data(path; plot = :all) -> String

Writes the numbers the 1D subplots draw: per subplot and method (or line) the points `x`, `u` and the local log-log
slope from the previous point ([`studio_rates`](@ref); none at the first point, as in a convergence table), followed
by the External Series the subplot draws ([`studio_add_series!`](@ref)), under their labels. `path` ending in `.md` gives Markdown tables, one per subplot under
its title, with a column of values and of slopes per method when they share the x values; any other path a CSV file
with the columns `plot, title, series, x, u, slope`. Returns the path.

```julia
studio_set!(:x_axis => :N, :u_axis => :l1error, :t => 1.0)
studio_export_data("convergence.md")   # | N | upwind | slope | lax_wendroff | slope |
```
"""
function studio_export_data(path::AbstractString; plot = :all)
    n = length(_plot_axes())
    plots = plot === :all ? collect(1:n) : [plot]
    all(p -> p isa Integer && 1 <= p <= n, plots) || throw(ArgumentError("plot = $(repr(plot)): there are $n plot(s); use 1…$n or :all"))
    states = studio_state().plots
    xname = frontend_key(something(_menu_value(:x_axis), :x))
    # (a display transform: the values are those drawn, the column says which)
    transformed = !isnothing(_curve_transform(manager.active_plot_type))
    uname = _transform_label(frontend_key(something(_menu_value(:u_axis), :u)),
                             _curve_transform(manager.active_plot_type))
    md = endswith(lowercase(path), ".md")
    io = IOBuffer()
    md || println(io, "plot,title,series,x,u,slope")
    for p in plots
        curves = [(m, _curve_points(c)) for (m, c) in studio_data(p).methods]
        # (a series without a finite point, e.g. the reference method of an error statistic, draws nothing: left out)
        drawn((x, u)) = any(i -> isfinite(x[i]) && isfinite(u[i]), eachindex(x))
        curves = sort!(Any[(m, xu) for (m, xu) in curves if !isnothing(xu) && drawn(xu)],
                       by = c -> something(_style_index(c[1]), typemax(Int)))
        # (then the External Series, in their order, named by their labels)
        append!(curves, [(label, xu) for (label, xu) in _series_curves(p) if !isnothing(xu) && drawn(xu)])
        title = states[p].title
        if !md
            for (m, (x, u)) in curves, (k, s) in enumerate([NaN; _loglog_slopes(_off_floor(x, u)...)])
                println(io, p, ",", _csv_field(title), ",", _csv_field(_series_name(m)), ",", x[k], ",", u[k], ",", s)
            end
            continue
        end
        println(io, "### ", isempty(title) ? "Plot $p" : title, "\n")
        transformed && println(io, "Values: ", uname, " (display transform `y_axis_1d.transform`; the data is unchanged)\n")
        yfloor = _log_floor(_axis_ui(:y_axis))
        yfloor > 0 && println(io, "Values ≤ ", _md_num(yfloor), " are drawn at the floor of the log axis (`y_axis_1d.log_floor`) and ",
                              "listed as ", _md_num(yfloor), "; they have no slope\n")
        if !isempty(curves) && all(c -> c[2][1] == curves[1][2][1], curves)   # (shared x: one row per x)
            x = curves[1][2][1]
            println(io, "| $xname | ", join(("$(_series_name(m)) | slope" for (m, _) in curves), " | "), " |")
            println(io, "|", repeat("---|", 1 + 2 * length(curves)))
            slopes = [[NaN; _loglog_slopes(_off_floor(xu...)...)] for (_, xu) in curves]
            for k in eachindex(x)
                cells = [string(_md_num(xu[2][k]), " | ", k == 1 ? "" : _md_num(slopes[j][k])) for (j, (_, xu)) in enumerate(curves)]
                println(io, "| ", _md_num(x[k]), " | ", join(cells, " | "), " |")
            end
        else
            println(io, "| series | $xname | $uname | slope |\n|---|---|---|---|")
            for (m, (x, u)) in curves, (k, s) in enumerate([NaN; _loglog_slopes(_off_floor(x, u)...)])
                println(io, "| ", _series_name(m), " | ", _md_num(x[k]), " | ", _md_num(u[k]), " | ", k == 1 ? "" : _md_num(s), " |")
            end
        end
        println(io)
    end
    isempty(dirname(path)) || mkpath(dirname(path))
    write(path, take!(io))
    return String(path)
end

"""
    studio_add_series!(label, x, y; color, style, marker, marker_size, line_style, line_width, errors) -> Int
    studio_add_series!([label,] path; x, y, errors, group, color, style, …) -> Int
    studio_clear_series!()

Draws data from outside the studio (the errors a paper reports, a measurement, a curve `y(x)` separating regions
of a heatmap) in the 1D and 2D plots, like the HUD but in the plot's coordinates: the points `(x, y)` in the
plotted x variable and the vertical one, the dependent field of a 1D plot (`studio_set!(:x_axis => :N, :u_axis =>
:l1error)` first, then a paper's errors over `N`) or the y variable of a 2D plot (`(:x_axis => :x, :y_axis => :t)`,
then a front `t(x)` over the heatmap). The series belong to the axes shown when they are added and are drawn (with
a legend entry where the style has one, counting for the limits of 1D plots, also in exports) while the plot shows
those; they are hidden when the axes change and shown again when they are back. On a log axis the points it can't
show (and their error bars) are left out. The same label again replaces the series; adding a series under other
axes replaces all of them. Returns the number of series.

**Look of a series.** Colours and markers continue the methods' lists (`plot_style`), after the methods; line style,
width and marker size are the options of *UI → External Series* (`studio_option!(:series, …)`). Each series can
have its own:
- `color`: a colour (`:black`, `"#1f77b4"`, `(:red, 0.5)`), or the name of an active method, whose colour it takes
  (e.g. the Euler limit in the colour of the kinetic method it belongs to: `color = :mood_u2`); kept in
  `series_colors` (`label => colour or method`).
- `style`: `:lines` (no markers), `:markers` (markers only, no line) or `:markers_lines`; `marker` (`:rect`, `'x'`,
  `:none`), `marker_size`, `line_style` (`:solid`, `:dot`, …) and `line_width` (`0`: markers only). Kept in
  `series_styles` (`label => Dict(:style => :markers, :marker => :rect, …)`), only the entries given.
The same label added again without them keeps its colour and look (given ones replace those entries).
Legend entries, colours and markers follow the order the series were added (the same label again keeps its place),
kept in `series_order` (a list of labels; series it doesn't list, e.g. of a look written before it, follow
alphabetically).

**Error bars.** `errors`: a vector (symmetric: `y ± e`) or a tuple of two vectors `(down, up)` (`y - down` to
`y + up`), one number ≥ 0 per point; drawn as vertical bars in the series' colour and counted for the limits. Kept in
`series_errors` (`label => [(down, up), …]`); a series added again without `errors` has none.

**From a CSV file.** With a `path` instead of the points the columns of a table are read: `x` and `y` name them
(`:t`, `"CD_cv"`; the header line gives the names; default: the first two numeric columns), `errors` one column
(symmetric) or two (`(:lo, :hi)`), `group` a column whose values split the rows into one series each (labelled
`"label: value"`, or the value without `label`); `label` defaults to the file name. Cells are separated by a comma,
a semicolon, a tab or spaces (a decimal comma with a semicolon or tab); quotes are skipped; rows with a missing or
non-numeric value are left out. The points are copied: the look carries them, the file isn't needed again.

All of it is the UI scope `series` (`data`: `Dict("label" => [(x, u), …])`, `series_colors`, `series_styles`,
`series_errors`, `series_order`), editable on the page *UI → External Series* and saved by presets and exports: an exported state
CSV dropped into the studio draws the series again. In the window, **Load** or a drop of a CSV file that isn't a
studio CSV adds it the same way, named after the file: the columns named by the options `csv_x`, `csv_y`,
`csv_errors` (`"e"` or `"low, high"`) and `csv_group` of that page, the first two numbers of each line where they
are empty. Without an open studio, or in a studio with no data plotted yet (no configuration bound), `studio_add_series!`
throws an `ArgumentError` (the series belong to the axes it shows); `studio_clear_series!` works without one.
"""
function studio_add_series!(label::AbstractString, x::AbstractVector{<:Real}, y::AbstractVector{<:Real}; color = nothing,
                            style = nothing, marker = nothing, marker_size = nothing, line_style = nothing,
                            line_width = nothing, errors = nothing)
    _studio_window()   # (the series belong to the axes shown: without a studio they would never be drawn)
    length(x) == length(y) || throw(ArgumentError("studio_add_series!: x has $(length(x)) values, y $(length(y))"))
    isempty(x) && throw(ArgumentError("studio_add_series!: no points"))
    all(v -> isfinite(v), x) && all(v -> isfinite(v), y) || throw(ArgumentError("studio_add_series!: the points must be finite numbers"))
    isempty(strip(label)) && throw(ArgumentError("studio_add_series!: give a label"))
    isnothing(color) || color isa Symbol || _valid_color(color) ||
        throw(ArgumentError("studio_add_series!: color = $(repr(color)) is no colour (e.g. :black, \"#1f77b4\", (:red, 0.5)) " *
                            "nor the name of a method"))
    look = Dict{Symbol, Any}()
    for (k, v) in ((:style, style), (:marker, marker), (:marker_size, marker_size), (:line_style, line_style),
                   (:line_width, line_width))
        isnothing(v) && continue
        look[k] = v isa Real ? Float64(v) : v
        _valid_series_style(Dict(k => look[k])) ||
            throw(ArgumentError("studio_add_series!: $k = $(repr(v)) is not valid (" *
                                (k === :style ? ":lines, :markers or :markers_lines" :
                                 k === :marker ? "a marker such as :circle, :rect, 'x' or :none" :
                                 k === :line_style ? "a line style such as :solid, :dash, :dot" : "a number ≥ 0") * ")"))
    end
    errs = _series_error_pairs(errors, length(y))
    haskey(manager.ui, :series) || (manager.ui[:series] = deepcopy(MASTER_UI_DICT[:series]))
    ui = manager.ui[:series]
    for key in (:series_colors, :series_styles, :series_errors)   # (a look saved before the option)
        haskey(ui, key) || (ui[key] = Dict{String, Any}())
    end
    # (the order drawn so far, kept as a list: series of a look saved before `series_order` keep their alphabetical place)
    ui[:series_order] = _series_label_order(ui)
    x_sel = haskey(manager.widgets, :x_axis) ? something(_menu_value(:x_axis), :none) : :none
    shown = _series_vertical()   # (the dependent field of a 1D plot, the y variable of a 2D one; `nothing` in 3D)
    if haskey(manager.widgets, :plot_style)
        isnothing(shown) &&
            throw(ArgumentError("studio_add_series!: a 3D plot has no plane for the series; choose a 1D or 2D style first"))
        # (a 1D or 2D style with no variable chosen yet: no configuration is bound, so there are no axes to draw on)
        shown === :none &&
            throw(ArgumentError("studio_add_series!: no data is plotted yet, so the series has no axes to belong to: " *
                                "bind a configuration first (`launch_plotter(config)`, `set_sim_config!(config)` and " *
                                "*Run Simulation*), then choose the x axis and the vertical variable (`studio_set!`)"))
    end
    vertical = something(shown, :none)
    if !isempty(ui[:data]) && (ui[:x_axis] !== x_sel || ui[:y_axis] !== vertical)
        @warn "The External Series were added for $(ui[:x_axis]) / $(ui[:y_axis]); the plot now shows $x_sel / $vertical: " *
              "they are replaced."
        empty!(ui[:data])
        empty!(ui[:series_errors])
        empty!(ui[:series_order])
    end
    ui[:x_axis], ui[:y_axis] = x_sel, vertical
    name = String(strip(label))
    name in ui[:series_order] || push!(ui[:series_order], name)   # (the same label again keeps its place)
    ui[:data][name] = [(Float64(xi), Float64(yi)) for (xi, yi) in zip(x, y)]
    isnothing(color) || (ui[:series_colors][name] = color)
    if !isempty(look)
        old = get(ui[:series_styles], name, nothing)
        merged = old isa AbstractDict ? Dict{Symbol, Any}(Symbol(a) => b for (a, b) in old) : Dict{Symbol, Any}()
        ui[:series_styles][name] = merge!(merged, look)
    end
    isnothing(errs) ? delete!(ui[:series_errors], name) : (ui[:series_errors][name] = errs)
    ui[:visible] = true
    _redraw_series!()
    return length(ui[:data])
end

function studio_add_series!(label::AbstractString, path::AbstractString; x = nothing, y = nothing, errors = nothing,
                            group = nothing, kwargs...)
    _studio_window()
    tables = _series_csv_table(path; x, y, errors, group)
    n = 0
    for (g, t) in tables
        name = isnothing(g) ? label : isempty(strip(label)) ? g : "$(strip(label)): $g"
        n = studio_add_series!(name, t.x, t.y; errors = t.errors, kwargs...)
    end
    return n
end
studio_add_series!(path::AbstractString; kwargs...) = studio_add_series!(_series_default_label(path; kwargs...), path; kwargs...)
_series_default_label(path; group = nothing, kwargs...) = isnothing(group) ? first(splitext(basename(path))) : ""

# `errors` of `studio_add_series!` as `[(down, up), …]` for `n` points (`nothing`: none)
function _series_error_pairs(errors, n::Int)
    isnothing(errors) && return nothing
    down, up = errors isa Tuple && length(errors) == 2 ? errors : (errors, errors)
    ok(v) = v isa AbstractVector{<:Real} && length(v) == n && all(e -> isfinite(e) && e >= 0, v)
    (ok(down) && ok(up)) ||
        throw(ArgumentError("studio_add_series!: errors must be a vector of $n numbers ≥ 0 (one per point), or a tuple " *
                            "of two such vectors (down, up)"))
    return [(Float64(d), Float64(u)) for (d, u) in zip(down, up)]
end

function studio_clear_series!()
    if haskey(manager.ui, :series)
        ui = manager.ui[:series]
        empty!(ui[:data])
        for key in (:series_colors, :series_styles, :series_errors)
            haskey(ui, key) && empty!(ui[key])
        end
        ui[:series_order] = String[]
    end
    _redraw_series!()
    return nothing
end

"""
    studio_inset!(xlims, ylims; plot = 1, position = :rt, size = 0.4) -> Int
    studio_clear_insets!()

A zoom inset in 1D subplot `plot`: a small axis in a corner (`position`: `:rt`, `:lt`, `:rb`, `:lb`) of `size` times
the subplot's width and height, which shows the subplot's curves in `xlims` × `ylims` (e.g. a contact
discontinuity), and a box marking that region in the subplot. The inset follows the sliders and is drawn by exports.
The insets stay until `studio_clear_insets!()`. Returns the number of insets. They are the UI option page
*UI → Zoom Inset* (`studio_option!(:inset, …)`), saved with the look (presets, exports): the first inset has the
named options `x_lims`, `y_lims`, `position`, `size`, `plot`; `more_insets` lists further ones as
`(x_lo, x_hi, y_lo, y_hi)`, optionally followed by the corner, size and subplot. `studio_inset!` appends to that list
(and shows the page's insets, `visible`); `studio_clear_insets!()` empties it and the first inset's ranges.
`studio_inset!` needs an open studio (it throws an `ArgumentError` otherwise); `studio_clear_insets!` works without one.

```julia
studio_inset!((0.45, 0.6), (0.9, 1.6); position = :lt)
studio_export("riemann_with_contact")
```
"""
function studio_inset!(xlims, ylims; plot::Integer = 1, position::Symbol = :rt, size::Real = 0.4)
    _studio_window()
    ok(l) = length(l) == 2 && all(v -> v isa Real && isfinite(v), l) && l[1] < l[2]
    ok(xlims) && ok(ylims) || throw(ArgumentError("studio_inset!: xlims and ylims are (lo, hi) with lo < hi"))
    position in keys(_INSET_ALIGN) || throw(ArgumentError("position = $(repr(position)): one of :rt, :lt, :rb, :lb"))
    0.1 <= size <= 0.9 || throw(ArgumentError("size = $size: a fraction of the subplot from 0.1 to 0.9"))
    plot >= 1 || throw(ArgumentError("plot = $plot: a subplot number"))
    ui = get(manager.ui, :inset, nothing)
    isnothing(ui) && throw(ArgumentError("studio_inset!: no studio is open (launch_plotter or studio_headless!)"))
    more = ui[:more_insets] = Any[e for e in get(ui, :more_insets, Any[])]   # (the editor may have stored a typed list)
    push!(more, (Float64(xlims[1]), Float64(xlims[2]), Float64(ylims[1]), Float64(ylims[2]), position, Float64(size), Int(plot)))
    ui[:visible] = true
    _redraw_series!()
    return length(_ui_insets())
end

function studio_clear_insets!()
    ui = get(manager.ui, :inset, nothing)
    if !isnothing(ui)
        empty!(get!(() -> Any[], ui, :more_insets))
        ui[:x_lims], ui[:y_lims] = Any[], Any[]
    end
    _redraw_series!()
    return nothing
end

const _INSET_ALIGN = Dict(:rt => (:right, :top), :lt => (:left, :top), :rb => (:right, :bottom), :lb => (:left, :bottom))

# Draws the insets (*UI → Zoom Inset*, `studio_inset!`) of the 1D subplots `axes` in `plot_layout`, replacing those
# drawn before
function _draw_insets!(plot_layout, axes)
    for ia in get(manager.inset_axes, objectid(plot_layout), Any[])
        try delete!(ia) catch end   # (a rebuilt layout has removed them already)
    end
    delete!(manager.inset_axes, objectid(plot_layout))
    foreach(ax -> ax isa Axis && delete_plots_by_label!(ax, "Inset Box"), axes)   # (the boxes of the insets drawn before)
    insets = _ui_insets()
    isempty(insets) && return nothing   # (no entry kept for layouts without insets, e.g. exports)
    drawn = Any[]
    manager.inset_axes[objectid(plot_layout)] = drawn
    plots = get(manager.layout_dict[], :Plots, nothing)
    for s in insets
        (s.plot <= length(axes) && axes[s.plot] isa Axis && !isnothing(plots) && s.plot <= length(plots)) || continue
        ax = axes[s.plot]
        (x0, x1), (y0, y1) = s.xlims, s.ylims
        lines!(ax, [x0, x1, x1, x0, x0], [y0, y0, y1, y1, y0]; color = :gray40, linewidth = 1, label = "Inset Box")
        r, c = plots[s.plot]
        ha, va = _INSET_ALIGN[s.position]
        ia = Axis(plot_layout[r, c]; width = Relative(s.size), height = Relative(s.size), halign = ha, valign = va,
                  tellwidth = false, tellheight = false, backgroundcolor = :white,
                  xticklabelsize = 0.75 * ax.xticklabelsize[], yticklabelsize = 0.75 * ax.yticklabelsize[],
                  xticklabelfont = ax.xticklabelfont[], yticklabelfont = ax.yticklabelfont[],
                  xscale = ax.xscale[], yscale = ax.yscale[], alignmode = Mixed(left = 12, right = 12, top = 12, bottom = 12))
        # (a small axis: few ticks; a symlog axis the main axis's kind of ticks and labels, a floor its line)
        for (scale, ticks, format, horizontal) in ((ax.xscale[], :xticks, :xtickformat, true), (ax.yscale[], :yticks, :ytickformat, false))
            if scale isa Makie.Symlog10
                setproperty!(ia, ticks, _SymlogTicks(ia.layoutobservables.computedbbox, horizontal, 4, 0.75 * ax.xticklabelsize[]))
                setproperty!(ia, format, _symlog_labels)
            elseif scale !== log10
                setproperty!(ia, ticks, WilkinsonTicks(3, k_min = 2))
            end
            # (the texts of tick values of the main axis, e.g. ∞ at a stand-in value, where the inset has those ticks)
            # (the inset's own labels stay as they are, also on a log axis: `_TickLabels` overlays the texts on the
            # labels of Makie's log locator, so the base doesn't depend on whether there are texts)
            ui = _axis_ui(horizontal ? :x_axis : :y_axis)
            setproperty!(ia, format, _with_tick_labels(getproperty(ia, format)[], ui))
        end
        _plot_log_floor!(ia)
        for cache in values(get(manager.caches, s.plot, Dict()))
            cache isa EulerianPlotCache || continue
            for (key, prim) in cache.primitives
                key in (:lines_1d, :scatter_lines) || continue
                kw = (color = prim.color[], linewidth = prim.linewidth[], linestyle = prim.linestyle[])
                key === :lines_1d ? lines!(ia, cache.obs_x, cache.obs_u; kw...) :
                    scatterlines!(ia, cache.obs_x, cache.obs_u; kw..., marker = prim.marker[], markersize = prim.markersize[])
            end
        end
        try _limits!(ia, x0, x1, y0, y1) catch end
        translate!(ia.blockscene, 0, 0, 100)   # (above the subplot's curves: CairoMakie draws the plots sorted by z)
        translate!(ia.scene, 0, 0, 100)
        push!(drawn, ia)
    end
    return nothing
end

_redraw_series!() = (manager.is_open && haskey(manager.triggers, :Plot) && (manager.triggers[:Plot][] += 1); nothing)

# The insets of the UI options (*UI → Zoom Inset*, `studio_option!(:inset, …)`, `studio_inset!`) while `visible`: the
# first (its named options, if it has ranges) and `more_insets`; an entry without corner, size or subplot takes the
# page's
function _ui_insets()
    ui = get(manager.ui, :inset, nothing)
    (isnothing(ui) || get(ui, :visible, false) !== true) && return NamedTuple[]
    ok(l) = l isa Union{AbstractVector, Tuple} && length(l) == 2 && all(v -> v isa Real && isfinite(v), l) && l[1] < l[2]
    plot, position, size = Int(get(ui, :plot, 1)), Symbol(get(ui, :position, :rt)), Float64(get(ui, :size, 0.4))
    insets = NamedTuple[]
    ok(ui[:x_lims]) && ok(ui[:y_lims]) &&
        push!(insets, (plot = plot, xlims = Float64.(Tuple(ui[:x_lims])), ylims = Float64.(Tuple(ui[:y_lims])), position = position, size = size))
    for e in get(ui, :more_insets, Any[])
        _valid_inset_entry(e) || continue
        push!(insets, (plot = length(e) >= 7 ? Int(e[7]) : plot, xlims = (Float64(e[1]), Float64(e[2])),
                       ylims = (Float64(e[3]), Float64(e[4])), position = length(e) >= 5 ? Symbol(e[5]) : position,
                       size = length(e) >= 6 ? Float64(e[6]) : size))
    end
    return insets
end


_md_num(v::Real) = isnan(v) ? "–" : isinteger(v) && abs(v) < 1e15 ? string(Int(v)) : _fmt_compare(Float64(v))
_csv_field(s) = (s = string(s); occursin(r"[,\"\n]", s) ? "\"" * replace(s, "\"" => "\"\"") * "\"" : s)
