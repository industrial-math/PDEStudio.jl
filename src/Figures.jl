# ==============================================================================
# --- PUBLICATION FIGURES: THE FIGURE MANIFEST AND THE PAGE RENDER ---
# ==============================================================================
# A figure is a small versioned TOML file (`<name>.figure.toml`) that points to panel state files (exports of the
# studio, one configuration each, CSV or TOML; the manifest's key stays `csv`) and owns only page-level things: the page width, the panels' cells, gaps, margins
# and the panels' tags. Plot settings stay in the panel CSVs. `render_figure` draws each panel through the private
# panel renderer (`_render_panel_csv!`, UILogic.jl) into a cell of one CairoMakie figure, scales the page uniformly to
# its width, and writes the images and a render report. The glued figure never exists in the interactive studio.
# Plan: plans/2026-12-25-review-publication-plan.md (phase 2) in the PDEStudioDev project folder.

const _FIGURE_SUFFIX = ".figure.toml"
const _FIGURE_VERSIONS = (1,)
const _FIGURE_KEYS = ("version", "unit", "width", "colgap", "rowgap", "margin", "dpi", "background",
                      "tag_fontsize", "tag_font", "tag_color", "min_scale")
const _PANEL_KEYS = ("id", "csv", "row", "col", "rowspan", "colspan", "tag")
const _PAGE_UNITS = (:cm, :mm, :in, :pt)                  # (lengths of the page; `_LENGTH_UNITS` converts them)
const _TAG_FONTS = ("regular", "bold", "italic", "bold_italic")
const _FIGURE_FORMATS = (:png, :pdf, :svg)
const _SCALE_WARNING = 0.5                                # (a page scale below this is warned about without min_scale)

struct _FigurePanel
    id::String
    csv::String          # (absolute, resolved against the manifest's folder)
    given::String        # (as written in the manifest)
    row::Int
    col::Int
    rowspan::Int
    colspan::Int
    tag::String
end

struct _FigureSpec
    path::String
    version::Int
    unit::Symbol
    width::Float64                     # (in `unit`)
    colgap::Float64
    rowgap::Float64
    margin::NTuple{4, Float64}         # (left, right, bottom, top, in `unit`)
    dpi::Float64
    background::Any                    # (`nothing`: the panels' own default, white)
    tag_fontsize::Float64              # (pt on the page)
    tag_font::Symbol
    tag_color::Any
    min_scale::Union{Nothing, Float64}  # (`nothing`: no limit, a warning below `_SCALE_WARNING`)
    panels::Vector{_FigurePanel}
end

_is_real(x) = x isa Real && !(x isa Bool) && isfinite(x)

# Why `file` is not the state file (CSV or TOML) of a configuration (or `nothing`): a panel names its own
# configuration, a file of a look only would draw what was bound before
function _state_csv_problem(file::AbstractString)
    (_is_state_path(file) && isfile(file)) || return "no such state CSV" * (_is_figure_path(file) ? " (a figure manifest is no panel)" : " or TOML")
    parsed = try
        first(_read_state(file))
    catch e
        e isa InterruptException && rethrow()
        return "not readable as a state CSV of the studio (" * _short(sprint(showerror, e), 120) * ")"
    end
    (haskey(parsed, "Simulation") || !isnothing(_csv_opened_runs(parsed))) ||
        return "holds no configuration (no `Simulation` rows, no stored runs): a panel is a state CSV the studio " *
               "exported, not a look"
    return nothing
end

"""
    _read_figure(path) -> _FigureSpec

Reads and checks a figure manifest. All problems are collected and thrown as one `ArgumentError`: unknown tables or
keys, missing or ill-typed values, unsupported versions and units, non-positive sizes, duplicate panel ids, cells
that overlap or leave a row or column empty, absolute CSV paths, and CSVs that are not a state export with a
configuration. Nothing else is read or drawn.
"""
function _read_figure(path::AbstractString)
    file = abspath(path)
    endswith(file, _FIGURE_SUFFIX) ||
        throw(ArgumentError("$(repr(path)): a figure manifest is a TOML file named <name>$(_FIGURE_SUFFIX)"))
    isfile(file) || throw(ArgumentError("figure manifest $(repr(path)) not found"))
    toml = try
        TOML.parsefile(file)
    catch e
        e isa TOML.ParserError || rethrow()
        throw(ArgumentError("$(basename(file)) is no valid TOML: " * sprint(showerror, e)))
    end
    errs = String[]
    bad!(msg) = (push!(errs, msg); nothing)

    for k in keys(toml)
        k in ("figure", "panel") || bad!("unknown top-level key or table `$k` (a manifest has [figure] and [[panel]])")
    end
    fig = get(toml, "figure", nothing)
    fig isa AbstractDict || (bad!("no [figure] table"); fig = Dict{String, Any}())
    for k in keys(fig)
        k in _FIGURE_KEYS || bad!("[figure]: unknown key `$k` (known: $(join(_FIGURE_KEYS, ", ")); plot settings " *
                                  "belong in the panel CSVs)")
    end

    version = get(fig, "version", nothing)
    if isnothing(version)
        bad!("[figure]: `version` is missing (version = 1)")
    elseif !(version isa Integer && version in _FIGURE_VERSIONS)
        bad!("[figure]: version = $(repr(version)) is not supported (supported: $(join(_FIGURE_VERSIONS, ", ")))")
    end
    unit_text = get(fig, "unit", "cm")
    unit = unit_text isa AbstractString ? Symbol(lowercase(unit_text)) : :invalid
    unit in _PAGE_UNITS || (bad!("[figure]: unit = $(repr(unit_text)) is not one of " *
                                 join(repr.(string.(_PAGE_UNITS)), ", ")); unit = :cm)
    function length_value(key, default; positive = false)
        v = get(fig, key, default)
        if isnothing(v)
            bad!("[figure]: `$key` is missing")
            return 1.0
        elseif !_is_real(v) || (positive ? v <= 0 : v < 0)
            bad!("[figure]: $key = $(repr(v)) must be a " * (positive ? "positive" : "non-negative") * " number")
            return 1.0
        end
        return Float64(v)
    end
    width = length_value("width", nothing; positive = true)
    colgap = length_value("colgap", 0.0)
    rowgap = length_value("rowgap", 0.0)
    m = get(fig, "margin", 0.0)
    margin = (0.0, 0.0, 0.0, 0.0)
    if _is_real(m) && m >= 0
        margin = ntuple(_ -> Float64(m), 4)
    elseif m isa AbstractVector && length(m) == 4 && all(x -> _is_real(x) && x >= 0, m)
        margin = Tuple(Float64.(m))
    else
        bad!("[figure]: margin = $(repr(m)) must be a non-negative number or [left, right, bottom, top]")
    end
    dpi = length_value("dpi", 300; positive = true)
    background = get(fig, "background", nothing)
    if !isnothing(background)
        try
            background isa AbstractString || error()
            Makie.to_color(background)
        catch
            bad!("[figure]: background = $(repr(background)) is no colour (a name such as \"white\" or \"#ffffff\")")
            background = nothing
        end
    end
    tag_fontsize = length_value("tag_fontsize", 10; positive = true)
    tf = get(fig, "tag_font", "bold")
    tf isa AbstractString && tf in _TAG_FONTS ||
        (bad!("[figure]: tag_font = $(repr(tf)) is not one of $(join(repr.(_TAG_FONTS), ", "))"); tf = "bold")
    tag_color = get(fig, "tag_color", "black")
    try
        tag_color isa AbstractString || error()
        Makie.to_color(tag_color)
    catch
        bad!("[figure]: tag_color = $(repr(tag_color)) is no colour")
        tag_color = "black"
    end
    min_scale = get(fig, "min_scale", nothing)
    if !isnothing(min_scale)
        if _is_real(min_scale) && 0 < min_scale <= 1
            min_scale = Float64(min_scale)
        else
            bad!("[figure]: min_scale = $(repr(min_scale)) must be a number in (0, 1] (the smallest page scale " *
                 "accepted, e.g. 0.5)")
            min_scale = nothing
        end
    end

    # the panels
    entries = get(toml, "panel", nothing)
    if isnothing(entries) || (entries isa AbstractVector && isempty(entries))
        bad!("no panels: add at least one [[panel]]")
        entries = Any[]
    elseif !(entries isa AbstractVector && all(e -> e isa AbstractDict, entries))
        bad!("`panel` must be an array of tables ([[panel]])")
        entries = Any[]
    end
    dir = dirname(file)
    panels = _FigurePanel[]
    for (i, e) in enumerate(entries)
        id = get(e, "id", nothing)
        name = id isa AbstractString && !isempty(strip(id)) ? "panel \"$id\"" : "panel $i"
        for k in keys(e)
            k in _PANEL_KEYS || bad!("$name: unknown key `$k` (known: $(join(_PANEL_KEYS, ", ")); a manifest " *
                                     "doesn't restyle a panel, edit its CSV in the studio instead)")
        end
        (id isa AbstractString && !isempty(strip(id))) || (bad!("$name: `id` must be a non-empty text"); id = "#$i")
        function position(key, default)
            v = get(e, key, default)
            isnothing(v) && (bad!("$name: `$key` is missing"); return 1)
            (v isa Integer && !(v isa Bool) && v >= 1) || (bad!("$name: $key = $(repr(v)) must be a whole number ≥ 1"); return 1)
            return Int(v)
        end
        row, col = position("row", nothing), position("col", nothing)
        rowspan, colspan = position("rowspan", 1), position("colspan", 1)
        tag = get(e, "tag", "")
        tag isa AbstractString || (bad!("$name: tag = $(repr(tag)) must be a text"); tag = "")
        given = get(e, "csv", nothing)
        csv = ""
        if !(given isa AbstractString) || isempty(strip(given))
            bad!("$name: `csv` (the path of its state file, .csv or .toml, relative to the manifest) is missing")
            given = ""
        elseif isabspath(given)
            bad!("$name: csv = $(repr(given)) must be relative to the manifest's folder (so the tree can move)")
        else
            csv = normpath(joinpath(dir, given))
            problem = _state_csv_problem(csv)
            isnothing(problem) || bad!("$name: $(repr(given)) ($csv): $problem")
        end
        push!(panels, _FigurePanel(String(id), csv, String(given), row, col, rowspan, colspan, String(tag)))
    end
    ids = [p.id for p in panels]
    for id in unique(ids)
        count(==(id), ids) > 1 && bad!("panel id \"$id\" is used $(count(==(id), ids)) times")
    end
    # cells: no overlaps, no empty row or column
    owner = Dict{Tuple{Int, Int}, String}()
    for p in panels, r in p.row:(p.row + p.rowspan - 1), c in p.col:(p.col + p.colspan - 1)
        if haskey(owner, (r, c))
            bad!("panels \"$(owner[(r, c)])\" and \"$(p.id)\" overlap in the cell row $r, col $c")
        else
            owner[(r, c)] = p.id
        end
    end
    if !isempty(owner)
        nrows, ncols = maximum(first, keys(owner)), maximum(last, keys(owner))
        for r in 1:nrows
            any(k -> first(k) == r, keys(owner)) || bad!("row $r has no panel (rows 1…$nrows must all be used)")
        end
        for c in 1:ncols
            any(k -> last(k) == c, keys(owner)) || bad!("column $c has no panel (columns 1…$ncols must all be used)")
        end
    end
    isempty(errs) ||
        throw(ArgumentError("invalid figure manifest $(basename(file)):\n  - " * join(unique(errs), "\n  - ")))
    return _FigureSpec(file, version, unit, width, colgap, rowgap, margin, dpi, background, tag_fontsize,
                       Symbol(tf), tag_color, min_scale, panels)
end

# --- the render -------------------------------------------------------------------------------------------------

# Collects the warnings logged while a panel is loaded and drawn (for the report) and passes every record on
struct _WarnCollector <: Base.CoreLogging.AbstractLogger
    inner::Base.CoreLogging.AbstractLogger
    warnings::Vector{String}
end
Base.CoreLogging.min_enabled_level(l::_WarnCollector) =
    min(Base.CoreLogging.Warn, Base.CoreLogging.min_enabled_level(l.inner))
Base.CoreLogging.shouldlog(l::_WarnCollector, args...) = true
Base.CoreLogging.catch_exceptions(l::_WarnCollector) = Base.CoreLogging.catch_exceptions(l.inner)
function Base.CoreLogging.handle_message(l::_WarnCollector, level, message, _module, group, id, file, line; kwargs...)
    level >= Base.CoreLogging.Warn && push!(l.warnings, _short(string(message), 300))
    if level >= Base.CoreLogging.min_enabled_level(l.inner) && Base.CoreLogging.shouldlog(l.inner, level, _module, group, id)
        Base.CoreLogging.handle_message(l.inner, level, message, _module, group, id, file, line; kwargs...)
    end
    return nothing
end

# What to do about a panel that failed, from its error message
function _panel_repair_hint(msg::AbstractString, store::AbstractString)
    (occursin("not in the store", msg) || occursin("can't be shown", msg)) &&
        return "the runs are looked up in $(joinpath(store, "data")): pass the store that holds them " *
               "(`render_figure(path; save_path = ...)`), or open the CSV in the studio and run it there first"
    occursin("plot style", msg) &&
        return "open the CSV in the studio, choose one of the supported plot styles and export it again"
    occursin("pending", msg) &&
        return "open the CSV in the studio, apply the pending changes (Run Simulation, Apply Layout, Update Plot) " *
               "and export it again"
    occursin("nothing is plotted", msg) &&
        return "open the CSV in the studio, check that it shows plots and export it again"
    return "open the CSV in the studio (Load) to see the problem, fix it there and export it again"
end

_panel_error(spec, p, msg, store) =
    ErrorException("figure $(basename(spec.path)): panel \"$(p.id)\" ($(p.csv)): $msg\n  repair: " *
                   _panel_repair_hint(msg, store))

# The blueprint a panel CSV names (folder and digest of its code), or an empty table
function _panel_blueprint(csv::AbstractString)
    parsed, raw = _read_state(csv)
    bp = _blueprint(parsed, raw, csv)
    isnothing(bp) && return Dict{String, Any}()
    out = Dict{String, Any}("builds" => string(bp.builds))
    isempty(bp.dir) || (out["folder"] = bp.dir)
    isempty(bp.digest) || (out["digest"] = bp.digest)
    return out
end

# The run files the bound configuration resolved in the store (names and sizes)
function _panel_run_files(store::AbstractString)
    names = isempty(manager.opened_files) ? first(_run_files(manager.active_config)) :
            String[basename(f) for f in manager.opened_files]
    data = joinpath(store, "data")
    return [Dict{String, Any}("name" => n, "bytes" => (isfile(joinpath(data, n)) ? filesize(joinpath(data, n)) : -1))
            for n in names]
end

# The versions of the loaded modules (what drew the figure; not the environment's manifest)
function _loaded_versions()
    out = Dict{String, Any}("julia" => string(VERSION))
    for mod in (PDEStudio, PDEStudioCore, Makie, CairoMakie)
        v = pkgversion(mod)
        out[string(nameof(mod))] = Dict{String, Any}("version" => isnothing(v) ? "unknown" : string(v),
                                                     "path" => something(pathof(mod), ""))
    end
    return out
end

# The page's layout at the uniform scale `s` (units of the panels per unit of the page): gaps, margins and the tags
# are page lengths, so they are divided by `s` in the panels' units. Returns the figure's width in units.
function _layout_page!(fig, spec, tags, s)
    u = _LENGTH_UNITS[spec.unit]
    nrows = maximum(p -> p.row + p.rowspan - 1, spec.panels)
    ncols = maximum(p -> p.col + p.colspan - 1, spec.panels)
    ncols > 1 && colgap!(fig.layout, spec.colgap * u / s)
    nrows > 1 && rowgap!(fig.layout, spec.rowgap * u / s)
    fig.layout.alignmode[] = Outside((spec.margin .* (u / s))...)
    fontsize = spec.tag_fontsize * _LENGTH_UNITS[:pt] / s
    for label in tags   # (a little space towards the plot area below and to the right of the tag)
        label.fontsize[] = fontsize
        label.padding[] = (0, 0.3fontsize, 0.3fontsize, 0)
    end
    resize_to_layout!(fig)
    return Float64(size(fig.scene)[1])
end

"""
    render_figure(path; out = <path without .figure.toml>, save_path = get_save_path(), formats = [:png, :pdf])
        -> Vector{String}

Renders the publication figure of the manifest `path` (a `<name>.figure.toml`, see the documentation page
*Publication Figures*): each panel's state file (the manifest's `csv` key: a state CSV or TOML) drawn as the studio's
export draws it, the panels in their cells of
one page, the page scaled uniformly to the manifest's width. Writes `out.png`, `out.pdf` (`formats`: any of `:png`,
`:pdf`, `:svg`) and the render report `out.render.toml`, and returns their paths.

- Not interactive and headless (CairoMakie): the panels are drawn in a studio of its own, which is closed
  afterwards; an open studio window is refused (close it with `reset_plotter!()`, or render in another Julia
  process). The active Makie backend is restored.
- Read-only: computing and PDEStudioCore's conversion cache are off, nothing is written into the store
  `save_path` (the folder holding `data/` with the run files the panels use; by default the configured save path).
- Page width exact: one uniform scale for the whole page (Makie's unit is 1/96 inch); each panel keeps its own
  axis size and fonts. The PNG is the page width at the manifest's `dpi` rounded to whole pixels, the PDF page is
  rounded to whole points (both are in the report). Below the manifest's `min_scale` the render fails ("page scale X
  is below min_scale Y"); without that key a scale below 0.5 is warned about.
- Tags are drawn at the outer top-left corner of their cell, over the y labels and beside the title, never on them.
- All or nothing: the files are written into a temporary folder and moved into place only after every panel
  succeeded. A failure (missing store or runs, an unsupported plot style, pending changes, a blank image) throws an
  error naming the panel id, its CSV and a repair hint, and leaves earlier output untouched.

```julia
render_figure("paper/fig3.figure.toml"; save_path = "/data/runs")   # paper/fig3.png, .pdf, .render.toml
```
"""
function render_figure(path::AbstractString; out::Union{Nothing, AbstractString} = nothing,
                       save_path::AbstractString = get_save_path(), formats = [:png, :pdf])
    spec = _read_figure(path)
    formats isa Union{Symbol, AbstractString} && (formats = [formats])
    fmts = unique(Symbol.(lowercase.(string.(collect(formats)))))
    (!isempty(fmts) && all(in(_FIGURE_FORMATS), fmts)) ||
        throw(ArgumentError("formats = $(repr(formats)): one or more of $(join(repr.(_FIGURE_FORMATS), ", "))"))
    base = isnothing(out) ? spec.path[1:end-length(_FIGURE_SUFFIX)] : abspath(out)
    base = replace(base, r"\.(png|pdf|svg)$"i => "")
    store = abspath(save_path)
    isdir(joinpath(store, "data")) ||
        throw(ArgumentError("save_path = $(repr(save_path)) is no store: it has no data folder with run files " *
                            "(pass the folder the studio's save path points to)"))
    manager.is_open &&
        throw(ArgumentError("render_figure draws its panels in a studio of its own and would replace the open " *
                            "studio: close it first (`reset_plotter!()`), or render in another Julia process"))

    backend = Makie.current_backend()
    old_store = get_save_path()
    report_panels = Dict{String, Any}[]
    fig = nothing
    local s, W
    mkpath(dirname(base))
    stage = mktempdir(dirname(base); prefix = ".render_figure_", cleanup = false)
    try
        studio_headless!()
        _use_store!(store)
        fig = isnothing(spec.background) ? Figure() : Figure(; backgroundcolor = spec.background)
        tags = Label[]
        drawn = Tuple{Vector{Any}, Union{Nothing, Label}}[]   # (the axes and the tag of each panel)
        for p in spec.panels
            cell = fig.layout[p.row:(p.row + p.rowspan - 1), p.col:(p.col + p.colspan - 1)] = GridLayout()
            target = cell
            label = nothing
            if !isempty(p.tag)
                # the tag at the cell's outer top-left corner: the panel in a layout of its own, the tag in the corner
                # beside it, left of the plot area (over the y labels) and above it (beside the title). The corner
                # widens the cell's protrusions where the tag needs more room than the labels and titles, so the tag
                # never overlaps them; the plot areas of a row (and a column) stay aligned across the page.
                target = cell[1, 1] = GridLayout()
                label = Label(cell[1, 1, TopLeft()], p.tag; halign = :left, valign = :top, font = spec.tag_font,
                              color = spec.tag_color)
                push!(tags, label)
            end
            collector = _WarnCollector(Base.CoreLogging.current_logger(), String[])
            axes = try
                Base.CoreLogging.with_logger(collector) do
                    reset_manager!()
                    launch_plotter()
                    _render_panel_csv!(fig, target, p.csv)
                end
            catch e
                e isa InterruptException && rethrow()
                throw(_panel_error(spec, p, _short(sprint(showerror, e), 400), store))
            end
            entry = Dict{String, Any}("id" => p.id, "csv" => p.csv, "csv_in_manifest" => p.given,
                                      "row" => p.row, "col" => p.col, "rowspan" => p.rowspan, "colspan" => p.colspan,
                                      "tag" => p.tag, "style" => string(manager.widgets[:plot_style].selection[]),
                                      "axes" => length(axes), "run_files" => _panel_run_files(store),
                                      "warnings" => unique(collector.warnings))
            push!(drawn, (axes, label))
            bp = _panel_blueprint(p.csv)
            isempty(bp) || (entry["blueprint"] = bp)
            push!(report_panels, entry)
        end

        # one uniform scale s (panel units per page unit) so that the page is `width` wide: the gaps, margins and
        # tags are page lengths, so the layout's width depends on s; a fixed point, reached in a few steps
        Wp = spec.width * _LENGTH_UNITS[spec.unit]          # (the page width in units of 1/96 inch)
        s = 1.0
        W = _layout_page!(fig, spec, tags, s)
        for _ in 1:50
            s_new = Wp / W
            abs(s_new - s) <= 1e-12 * s && break
            s = s_new
            W = _layout_page!(fig, spec, tags, s)
        end
        s = Wp / W
        (W > 0 && isfinite(s) && s > 0) ||
            error("figure $(basename(spec.path)): the page width $(spec.width) $(spec.unit) leaves no room for " *
                  "the panels after the gaps and margins")
        H = Float64(size(fig.scene)[2])
        # where each panel landed: the plot area of its first axis, in units of the page figure (from the bottom left)
        # and its tag (the box of the tag's text with its padding), both in units of the page figure
        for (entry, (axes, label)) in zip(report_panels, drawn)
            box = first(axes).layoutobservables.computedbbox[]
            entry["first_axis_box"] = Float64[box.origin..., box.widths...]
            if !isnothing(label)
                tb = label.layoutobservables.computedbbox[]
                entry["tag_box"] = Float64[tb.origin..., tb.widths...]
            end
        end
        if !isnothing(spec.min_scale) && s < spec.min_scale
            error("figure $(basename(spec.path)): page scale $(round(s; digits = 3)) is below min_scale " *
                  "$(spec.min_scale): widen the page or shrink the panels' window size\n  repair: give the panels a " *
                  "smaller axis size in the studio (Plot Width/Height, or the export setting axis_size, e.g. " *
                  "`axis_size = (7, :cm)` for a two-column page) and export them again, or raise `width` (or lower " *
                  "`min_scale`) in the manifest")
        end

        files = String[]
        for f in fmts
            file = joinpath(stage, basename(base) * ".$f")
            if f === :png
                save(file, fig; backend = CairoMakie, px_per_unit = s * spec.dpi / 96)
                _blank_png(file) && error("figure $(basename(spec.path)): the rendered image is blank\n  repair: " *
                                          "open the panel CSVs in the studio and check that they show plots")
            else
                save(file, fig; backend = CairoMakie, pt_per_unit = s * 0.75)
            end
            push!(files, file)
        end

        pt = s * 0.75
        page = Dict{String, Any}(
            "requested_width" => spec.width, "unit" => string(spec.unit),
            "scale" => s, "panel_units" => [W, H],
            "width_cm" => W * s * 2.54 / 96, "height_cm" => H * s * 2.54 / 96,
            "width_pt" => W * pt, "height_pt" => H * pt,
            "pdf_page_pt" => [round(Int, W * pt), round(Int, H * pt)],
            "png_px" => [round(Int, W * s * spec.dpi / 96), round(Int, H * s * spec.dpi / 96)], "dpi" => spec.dpi,
            "note" => "1 unit = 1/96 inch; the PDF/SVG page is rounded to whole points, the PNG to whole pixels")
        isnothing(spec.min_scale) || (page["min_scale"] = spec.min_scale)
        if isnothing(spec.min_scale) && s < _SCALE_WARNING
            page["warning"] = "the panels are scaled to $(round(100s; digits = 1)) % on the page: their text shrinks " *
                              "accordingly (make their axis_size smaller in the studio, or set min_scale in the " *
                              "manifest to make this an error)"
            @warn "render_figure: $(page["warning"])"
        end
        report = Dict{String, Any}(
            "render" => Dict{String, Any}("manifest" => spec.path, "version" => spec.version,
                                          "time" => string(Dates.now()), "store" => store,
                                          "outputs" => [base * ".$f" for f in fmts],
                                          "operations" => ["uniform page scale $(round(s; sigdigits = 6))",
                                                           "page tags ($(count(p -> !isempty(p.tag), spec.panels)))"],
                                          "loaded" => _loaded_versions(),
                                          "project" => something(Base.active_project(), "")),
            "page" => page, "panel" => report_panels)
        report_file = joinpath(stage, basename(base) * ".render.toml")
        open(io -> TOML.print(io, report; sorted = true), report_file, "w")
        push!(files, report_file)

        # everything succeeded: move the files into place
        targets = String[]
        for f in files
            target = joinpath(dirname(base), basename(f))
            mv(f, target; force = true)
            push!(targets, target)
        end
        return targets
    finally
        rm(stage; recursive = true, force = true)
        try
            manager.is_open && reset_plotter!()
            reset_manager!()
        catch e
            @debug "render_figure: could not close its studio" exception = e
        end
        _use_store!(old_store)
        backend === nothing || backend === CairoMakie || backend.activate!()
    end
end

# Points the save path at `store` without creating folders in it (PDEStudioCore's `set_save_path!` creates `data/`
# and `figures/`; the renderer writes nothing into a store)
function _use_store!(store::AbstractString)
    if isdefined(PDEStudioCore, :_SAVE_ROOT_PATH)
        PDEStudioCore._SAVE_ROOT_PATH[] = store
    else
        set_save_path!(store)
    end
    return nothing
end

# Whether a PNG is one colour only
function _blank_png(file::AbstractString)
    img = Makie.FileIO.load(file)
    return all(==(first(img)), img)
end
