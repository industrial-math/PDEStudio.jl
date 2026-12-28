# ==============================================================================
# --- PUBLICATION FIGURES: THE FIGURE MANIFEST AND THE PAGE RENDER ---
# ==============================================================================
# A figure is a small versioned TOML file (`<name>.figure.toml`) that points to panel state files (exports of the
# studio, one configuration each, CSV or TOML; the manifest's key stays `csv`) and owns only page-level things: the page width, the panels' cells, gaps, margins
# and the panels' tags. Plot settings stay in the panel CSVs. `render_figure` draws each panel through the private
# panel renderer (`_render_panel_csv!`, UILogic.jl) into a cell of one CairoMakie figure, scales the page uniformly to
# its width, and writes the images and a render report. The glued figure never exists in the interactive studio.
# Opt-in page operations: `[[guide]]` shares a legend or a colourbar of several panels (one drawn copy on the page),
# only after checking that the members' guides agree; it never changes a panel's scales, ranges or styles.
# Plan: plans/2026-12-25-review-publication-plan.md (phases 2 and 3) in the PDEStudioDev project folder.

const _FIGURE_SUFFIX = ".figure.toml"
const _FIGURE_VERSIONS = (1,)
const _FIGURE_KEYS = ("version", "unit", "width", "colgap", "rowgap", "margin", "dpi", "background",
                      "tag_fontsize", "tag_font", "tag_color", "min_scale")
const _PANEL_KEYS = ("id", "csv", "row", "col", "rowspan", "colspan", "tag", "save_path")
const _GUIDE_KEYS = ("id", "kind", "members", "edge", "row", "col", "rowspan", "colspan", "collapse")
const _GUIDE_KINDS = ("legend", "colorbar")
const _GUIDE_EDGES = ("right", "left", "top", "bottom")
const _PAGE_UNITS = (:cm, :mm, :in, :pt)                  # (lengths of the page; `_LENGTH_UNITS` converts them)
const _TAG_FONTS = ("regular", "bold", "italic", "bold_italic")
const _FIGURE_FORMATS = (:png, :pdf, :svg)
const _SCALE_WARNING = 0.5                                # (a page scale below this is warned about without min_scale)
const _MAX_GRID = 100                                     # (the largest row or column of a page grid, spans included)
const _MAX_ERRORS = 20                                    # (problems listed by one manifest error; the rest counted)
const _PAGE_PT_LIMITS = (1.0, 14400.0)                    # (a page side in pt: at least 1 pt, at most 200 inch (PDF))
const _PNG_PX_MAX = 32767                                 # (a PNG side in pixels (Cairo's image surfaces))
const _DPI_LIMITS = (10.0, 10000.0)
const _MIN_PAGE_SCALE = 1e-3                              # (a page scale below this leaves no room for the panels)

struct _FigurePanel
    id::String
    csv::String          # (absolute, resolved against the manifest's folder)
    given::String        # (as written in the manifest)
    row::Int
    col::Int
    rowspan::Int
    colspan::Int
    tag::String
    store::String        # (the panel's own store, absolute, from its `save_path`; "": the render's `save_path`)
    store_given::String  # (its `save_path` as written in the manifest, relative to the manifest's folder)
end
_FigurePanel(id, csv, given, row, col, rowspan, colspan, tag) =
    _FigurePanel(id, csv, given, row, col, rowspan, colspan, tag, "", "")

# A shared guide (`[[guide]]`): one legend or colourbar drawn for its member panels, at an edge of the page (spanning
# the members' rows or columns) or in a cell of its own
struct _FigureGuide
    id::String
    kind::Symbol                 # (:legend or :colorbar)
    members::Vector{String}      # (panel ids; the first one is the source of the drawn guide)
    edge::Symbol                 # (:right, :left, :top, :bottom, or :cell)
    rows::UnitRange{Int}         # (the panel grid's rows (an edge: those the members span; :top/:bottom: 0:0))
    cols::UnitRange{Int}
    collapse::Bool               # (`collapse = true`: the members' hidden guides give their space in the panels back)
end
_FigureGuide(id, kind, members, edge, rows, cols) = _FigureGuide(id, kind, members, edge, rows, cols, false)

struct _FigureSpec
    path::String
    bytes::Vector{UInt8}               # (the manifest's bytes as read once: parsed, and fingerprinted, from these)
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
    guides::Vector{_FigureGuide}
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
    bytes = read(file)   # (read once: what is parsed here is what a report fingerprints)
    toml = try
        TOML.parse(String(copy(bytes)))
    catch e
        e isa TOML.ParserError || rethrow()
        throw(ArgumentError("$(basename(file)) is no valid TOML: " * _short(sprint(showerror, e), 400)))
    end
    errs = String[]
    bad!(msg) = (push!(errs, msg); nothing)

    for k in keys(toml)
        k in ("figure", "panel", "guide") ||
            bad!("unknown top-level key or table `$k` (a manifest has [figure], [[panel]] and optionally [[guide]])")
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
    elseif !(version isa Integer && !(version isa Bool) && version in _FIGURE_VERSIONS)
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
    first(_DPI_LIMITS) <= dpi <= last(_DPI_LIMITS) ||
        bad!("[figure]: dpi = $(repr(get(fig, "dpi", 300))) must be between $(Int(first(_DPI_LIMITS))) and " *
             "$(Int(last(_DPI_LIMITS)))")
    width_pt = width * _LENGTH_UNITS[unit] * 0.75
    first(_PAGE_PT_LIMITS) <= width_pt <= last(_PAGE_PT_LIMITS) ||
        bad!("[figure]: width = $(repr(get(fig, "width", nothing))) $unit is $(round(width_pt; sigdigits = 4)) pt: " *
             "a page is $(Int(first(_PAGE_PT_LIMITS))) to $(Int(last(_PAGE_PT_LIMITS))) pt (200 inch) wide")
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
        row, rowspan = _grid_place(bad!, name, e, "row", "rowspan")
        col, colspan = _grid_place(bad!, name, e, "col", "colspan")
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
        store, store_given = _panel_store(bad!, name, dir, get(e, "save_path", nothing))
        push!(panels, _FigurePanel(String(id), csv, String(given), row, col, rowspan, colspan, String(tag), store,
                                   store_given))
    end
    ids = [p.id for p in panels]
    for id in unique(ids)
        count(==(id), ids) > 1 && bad!("panel id \"$id\" is used $(count(==(id), ids)) times")
    end
    guides = _read_guides!(bad!, get(toml, "guide", nothing), panels)
    # cells: no overlaps, no empty row or column (a guide in a cell takes one as a panel does)
    owner = Dict{Tuple{Int, Int}, String}()
    cells = [[("panel \"$(p.id)\"", p.row:(p.row + p.rowspan - 1), p.col:(p.col + p.colspan - 1)) for p in panels];
             [("guide \"$(g.id)\"", g.rows, g.cols) for g in guides if g.edge === :cell]]
    for (name, rows, cols) in cells, r in rows, c in cols
        if haskey(owner, (r, c))
            bad!("$(owner[(r, c)]) and $name overlap in the cell row $r, col $c")
        else
            owner[(r, c)] = name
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
    isempty(errs) || throw(ArgumentError("invalid figure manifest $(basename(file)):\n  - " * _error_list(errs)))
    return _FigureSpec(file, bytes, version, unit, width, colgap, rowgap, margin, dpi, background, tag_fontsize,
                       Symbol(tf), tag_color, min_scale, panels, guides)
end

# A panel's own store (`[[panel]] save_path`, `nothing`: none), relative to the manifest's folder `dir` like its CSV
# (so the tree can move with its stores): the absolute folder and the path as given, or ("", ""). A path that isn't a
# store (no `data` folder with the run files) goes to `bad!`.
function _panel_store(bad!, name, dir, given)
    isnothing(given) && return "", ""
    if !(given isa AbstractString) || isempty(strip(given))
        bad!("$name: save_path = $(_short(repr(given), 80)) must be a non-empty text (the folder of a store, holding " *
             "`data/` with the run files, relative to the manifest's folder)")
    elseif occursin('\0', given)
        bad!("$name: save_path = $(_short(repr(given), 80)) contains a NUL character (no path can)")
    elseif isabspath(given)
        bad!("$name: save_path = $(repr(given)) must be relative to the manifest's folder (so the tree can move with " *
             "its stores), e.g. \"../runs\"")
    elseif !isnothing(_store_path_ambiguity(dir, given))
        bad!("$name: save_path = $(repr(given)) " * _store_path_ambiguity(dir, given))
    else
        store = normpath(joinpath(dir, given))
        isdir(joinpath(store, "data")) && return _norm_dir(store), String(given)
        bad!("$name: save_path = $(repr(given)) ($store) is no store: " *
             (isdir(store) ? "it has no data folder with run files" : "no such folder") *
             " (give the folder the studio's save path pointed to when the panel's runs were made)")
    end
    return "", ""
end

# Why the folder `given` (relative to `dir`) is ambiguous, or `nothing`: rendering and verification resolve a panel's
# `save_path` lexically (`normpath`: `a/../b` is `b`), the file system follows a link first (`sym/../b` is `b` beside
# the link's target). A path with `..` whose two readings are different folders (or only one of them exists) is
# refused, so the same rule holds everywhere; ordinary links and `../` up from the manifest's folder are fine.
function _store_path_ambiguity(dir::AbstractString, given::AbstractString)
    ".." in splitpath(given) || return nothing
    literal, lexical = joinpath(dir, given), normpath(joinpath(dir, given))
    real(f) = try
        ispath(f) ? realpath(f) : nothing
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    rl, rn = real(literal), real(lexical)
    rl == rn && return nothing
    return "is ambiguous: `..` after a link leads to $(something(rl, "no folder")) on the file system, but to " *
           "$lexical when read as a path (a link in it points elsewhere); give the path without going up through " *
           "the link (e.g. relative to the manifest's folder directly)"
end

# A position in the page grid and its span (`key`, `spankey` of the table `e`), both whole numbers ≥ 1 that end at row
# or column `_MAX_GRID` at most (checked before any range is built, so nothing overflows or enumerates a huge grid);
# problems go to `bad!` and give (1, 1)
function _grid_place(bad!, name, e, key, spankey)
    function whole(k, default)
        v = get(e, k, default)
        isnothing(v) && (bad!("$name: `$k` is missing"); return nothing)
        (v isa Integer && !(v isa Bool) && 1 <= v <= _MAX_GRID) ||
            (bad!("$name: $k = $(_short(repr(v), 40)) must be a whole number from 1 to $_MAX_GRID"); return nothing)
        return Int(v)
    end
    at, span = whole(key, nothing), whole(spankey, 1)
    (isnothing(at) || isnothing(span)) && return 1, 1
    if at + span - 1 > _MAX_GRID
        bad!("$name: $key = $at with $spankey = $span ends at $(at + span - 1), beyond the largest grid position " *
             "$_MAX_GRID")
        return 1, 1
    end
    return at, span
end

# The problems of a manifest as a list, the first `_MAX_ERRORS` of them (and how many more there are)
function _error_list(errs)
    errs = unique(errs)
    shown = join(first(errs, _MAX_ERRORS), "\n  - ")
    return length(errs) <= _MAX_ERRORS ? shown : shown * "\n  - … and $(length(errs) - _MAX_ERRORS) more problems"
end

# Reads the `[[guide]]` tables (`entries`; `nothing`: none) against the panels; problems go to `bad!`
function _read_guides!(bad!, entries, panels::Vector{_FigurePanel})
    guides = _FigureGuide[]
    isnothing(entries) && return guides
    if !(entries isa AbstractVector && all(e -> e isa AbstractDict, entries))
        bad!("`guide` must be an array of tables ([[guide]])")
        return guides
    end
    byid = Dict(p.id => p for p in panels)
    for (i, e) in enumerate(entries)
        id = get(e, "id", nothing)
        ok_id = id isa AbstractString && !isempty(strip(id))
        name = ok_id ? "guide \"$id\"" : "guide $i"
        for k in keys(e)
            k in _GUIDE_KEYS || bad!("$name: unknown key `$k` (known: $(join(_GUIDE_KEYS, ", ")); a shared guide " *
                                     "is drawn as its panels draw it, restyle it in the panels' CSVs)")
        end
        ok_id || (bad!("$name: `id` must be a non-empty text"); id = "#$i")
        kind = get(e, "kind", nothing)
        kind isa AbstractString && kind in _GUIDE_KINDS ||
            (bad!("$name: kind = $(repr(kind)) must be one of $(join(repr.(_GUIDE_KINDS), ", "))"); kind = "legend")
        members = get(e, "members", nothing)
        if !(members isa AbstractVector && all(m -> m isa AbstractString, members))
            bad!("$name: `members` must be a list of panel ids (members = [\"a\", \"b\"])")
            members = String[]
        end
        members = String.(members)
        length(members) >= 2 || bad!("$name: a shared guide needs at least two member panels (members = " *
                                     "$(repr(members))); a single panel keeps its own guide")
        for m in unique(members)
            count(==(m), members) > 1 && bad!("$name: panel \"$m\" is listed $(count(==(m), members)) times in members")
            haskey(byid, m) || bad!("$name: member \"$m\" is no panel id (panels: $(join(repr.(keys(byid)), ", ")))")
        end
        known = [byid[m] for m in unique(members) if haskey(byid, m)]
        edge_text = get(e, "edge", nothing)
        has_cell = haskey(e, "row") || haskey(e, "col")
        edge, rows, cols = :cell, 1:1, 1:1
        if !isnothing(edge_text) && has_cell
            bad!("$name: give either `edge` or a cell (`row`, `col`), not both")
        elseif !isnothing(edge_text)
            for k in ("rowspan", "colspan")
                haskey(e, k) && bad!("$name: `$k` belongs to a cell (`row`, `col`), not to `edge`")
            end
            if edge_text isa AbstractString && edge_text in _GUIDE_EDGES
                edge = Symbol(edge_text)
            else
                bad!("$name: edge = $(repr(edge_text)) must be one of $(join(repr.(_GUIDE_EDGES), ", "))")
                edge = :right
            end
            # (the members' rows for a guide at the right or left, their columns at the top or bottom)
            if isempty(known)
                rows, cols = 1:1, 1:1
            elseif edge in (:right, :left)
                rows, cols = minimum(p -> p.row, known):maximum(p -> p.row + p.rowspan - 1, known), 0:0
            else
                rows, cols = 0:0, minimum(p -> p.col, known):maximum(p -> p.col + p.colspan - 1, known)
            end
        elseif has_cell
            r, rs = _grid_place(bad!, name, e, "row", "rowspan")
            c, cs = _grid_place(bad!, name, e, "col", "colspan")
            rows, cols = r:(r + rs - 1), c:(c + cs - 1)
        else
            bad!("$name: say where it is drawn: `edge` (\"right\", \"left\", \"top\" or \"bottom\" of the page) " *
                 "or a cell of its own (`row`, `col`)")
        end
        collapse = get(e, "collapse", false)
        collapse isa Bool ||
            (bad!("$name: collapse = $(repr(collapse)) must be true or false (true: the members' hidden guides give " *
                  "their space in the panels back)"); collapse = false)
        push!(guides, _FigureGuide(String(id), Symbol(kind), members, edge, rows, cols, collapse))
    end
    ids = [g.id for g in guides]
    for id in unique(ids)
        count(==(id), ids) > 1 && bad!("guide id \"$id\" is used $(count(==(id), ids)) times")
    end
    # a panel shares at most one guide of a kind; guides at the same edge don't overlap
    for kind in Symbol.(_GUIDE_KINDS), p in panels
        gs = [g.id for g in guides if g.kind === kind && p.id in g.members]
        length(gs) > 1 && bad!("panel \"$(p.id)\" is a member of $(length(gs)) $(kind)s ($(join(repr.(gs), ", "))): " *
                               "a panel has one $kind, so it can be in one shared $kind only")
    end
    for (i, g) in enumerate(guides), h in guides[(i + 1):end]
        g.edge === h.edge !== :cell || continue
        span(x) = x.edge in (:right, :left) ? x.rows : x.cols
        isempty(intersect(span(g), span(h))) ||
            bad!("guides \"$(g.id)\" and \"$(h.id)\" overlap at the $(g.edge) edge (members in the same " *
                 (g.edge in (:right, :left) ? "rows" : "columns") * "): put one into a cell (`row`, `col`) or at " *
                 "another edge")
    end
    return guides
end

# --- the render -------------------------------------------------------------------------------------------------

# Collects the warnings logged while a panel is loaded and drawn (for the report) and passes every record on
struct _WarnCollector <: Base.CoreLogging.AbstractLogger
    inner::Base.CoreLogging.AbstractLogger
    warnings::Vector{String}
    errors::Vector{String}                 # (the records of level Error: a panel during which one is logged fails)
end
_WarnCollector(inner) = _WarnCollector(inner, String[], String[])
Base.CoreLogging.min_enabled_level(l::_WarnCollector) =
    min(Base.CoreLogging.Warn, Base.CoreLogging.min_enabled_level(l.inner))
Base.CoreLogging.shouldlog(l::_WarnCollector, args...) = true
Base.CoreLogging.catch_exceptions(l::_WarnCollector) = Base.CoreLogging.catch_exceptions(l.inner)
function Base.CoreLogging.handle_message(l::_WarnCollector, level, message, _module, group, id, file, line; kwargs...)
    level >= Base.CoreLogging.Warn && push!(l.warnings, _short(string(message), 300))
    level >= Base.CoreLogging.Error && push!(l.errors, _short(string(message), 300))
    if level >= Base.CoreLogging.min_enabled_level(l.inner) && Base.CoreLogging.shouldlog(l.inner, level, _module, group, id)
        Base.CoreLogging.handle_message(l.inner, level, message, _module, group, id, file, line; kwargs...)
    end
    return nothing
end

# What to do about a panel that failed, from its error message
function _panel_repair_hint(msg::AbstractString, store::AbstractString, own::Bool = false)
    (occursin("not in the store", msg) || occursin("can't be shown", msg)) &&
        return "the runs are looked up in $(joinpath(store, "data")): pass the store that holds them " *
               (own ? "(the panel's `save_path` in the manifest)" : "(`render_figure(path; save_path = ...)`, or " *
                      "the panel's `save_path` in the manifest)") * ", or open the CSV in the studio and run it there first"
    occursin("set the save path to", msg) &&
        return "remove `set_save_path!` from the blueprint's code (the panel's runs are taken from " *
               "$(joinpath(store, "data"))), or name the store that holds them as the panel's `save_path` in the manifest"
    occursin("plot style", msg) &&
        return "open the CSV in the studio, choose one of the supported plot styles and export it again"
    occursin("pending", msg) &&
        return "open the CSV in the studio, apply the pending changes (Run Simulation, Apply Layout, Update Plot) " *
               "and export it again"
    occursin("nothing is plotted", msg) &&
        return "open the CSV in the studio, check that it shows plots and export it again"
    occursin("not offered by the data", msg) &&
        return "render in a session in which the data offers the choice (the statistic registered, the reference " *
               "resolvable), or open the CSV in the studio, choose what the data offers and export it again"
    occursin("errors were logged", msg) &&
        return "open the CSV in the studio to see the error (legend, colourbar, statistic or run), fix it there and " *
               "export it again"
    return "open the CSV in the studio (Load) to see the problem, fix it there and export it again"
end

_panel_error(spec, p, msg, store) =
    ErrorException("figure $(basename(spec.path)): panel \"$(p.id)\" ($(p.csv)): $msg\n  repair: " *
                   _panel_repair_hint(msg, isempty(p.store) ? store : p.store, !isempty(p.store)))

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

# The run files the bound configuration resolved in the store (names and sizes): the stored runs it opened, or the
# files of its last run (its summary; another dry run only with a PDEStudioCore whose summary lists no files). Fails
# closed: a file that is gone now, or a list that can't be made, is an error (never a run left out of the report).
function _panel_run_files(store::AbstractString)
    data = joinpath(store, "data")
    # (the paths as resolved: each one must be a file of the panel's store before only its name is kept, so the files
    # checked, fingerprinted and reported are the files the panel read)
    paths = if !isempty(manager.opened_files)
        String.(manager.opened_files)
    elseif !isnothing(manager.run_file_list)
        String.(manager.run_file_list)
    else
        found, why = _run_files(manager.active_config)
        isnothing(why) || error("panel not drawn: its run files can't be listed ($why)")
        String[joinpath(data, n) for n in found]
    end
    elsewhere = filter(f -> !_same_folder(dirname(normpath(abspath(f))), data), paths)
    isempty(elsewhere) ||
        error("panel not drawn: $(length(elsewhere)) of its run files were resolved outside its store's data folder " *
              "$data: " * _short(join(elsewhere, ", "), 300))
    names = String[basename(f) for f in paths]
    # (every panel draws stored data: a reference needs the domain of a stored run)
    isempty(names) && error("panel not drawn: it uses no run file of the store (nothing a report could fingerprint)")
    gone = filter(n -> !isfile(joinpath(data, n)), names)
    isempty(gone) ||
        error("panel not drawn: $(length(gone)) of its run files are gone from $data after it was drawn: " *
              _short(join(gone, ", "), 200))
    return [Dict{String, Any}("name" => n, "bytes" => filesize(joinpath(data, n))) for n in names]
end

# The comparison the panel just drawn shows: its target and the identities of its compared values (`nothing`: none)
function _panel_compare()
    target, _, _, vals = manager.compare_state
    target === :none && return nothing
    return (string(target), _compare_identities(vals))
end

# A verified render shows the comparison its report recorded (reports written before they recorded it aren't checked):
# with `Compare Values` = all, the fields offered (statistics, the error field) decide what is compared
function _check_baseline_compare(spec, p, entry, baseline, store)
    i = findfirst(x -> get(x, "id", nothing) == p.id, baseline.panels)
    isnothing(i) && return nothing
    was = baseline.panels[i]
    haskey(was, "compare") || haskey(was, "compare_target") || return nothing
    now = (get(entry, "compare_target", "none"), get(entry, "compare", String[]))
    old = (string(get(was, "compare_target", "none")), String[string(x) for x in get(was, "compare", String[])])
    now == old && return nothing
    what(t) = t[1] == "none" ? "no comparison" : "a comparison of :$(t[1]) over $(_short(join(t[2], ", "), 120))"
    throw(_panel_error(spec, p, "it shows $(what(now)), its report $(basename(baseline.file)) recorded $(what(old)) " *
                                "(other statistics, another error field setting or other data)", store))
end

# The session settings a render may change (a panel's CSV, its blueprint or the studio's own load of it), taken at
# its start: the window's mode, dimensions and parameter sliders (kept by `reset_manager!`, set by a CSV), and
# PDEStudioCore's and PDEStudio's process settings (target module, statistic registry, conversion cache, the error
# field, computing, the blueprints confirmed in this session)
function _session_settings()
    reg = PDEStudioCore.get_stat_registry()
    return (mode = manager.mode[], dims = manager.allowed_dims, max_params = manager.max_params,
            target = get_target_module(), registry = reg, registry_entries = deepcopy(reg),
            cache = _conversion_cache_on(), error_field = _ERROR_FIELD[], compute = _compute_setting(),
            confirmed = copy(_CONFIRMED_CODE))
end

# The window's settings back (mode, dimensions, parameter sliders): with the studio closed, before a panel's studio
# is opened (each panel starts from the caller's settings) and at the end
function _restore_window_settings!(st)
    manager.is_open && reset_plotter!()
    manager.mode[] === st.mode || set_mode!(st.mode)
    manager.allowed_dims = st.dims
    manager.max_params = st.max_params
    return nothing
end

# The process settings back, each one also when restoring another fails (the first error is thrown afterwards)
function _restore_process_settings!(st)
    err = nothing
    steps = (() -> get_target_module() === st.target || set_target_module!(st.target),
             () -> begin
                 isdefined(PDEStudioCore, :_ACTIVE_STAT_REGISTRY) && PDEStudioCore._ACTIVE_STAT_REGISTRY[] !== st.registry &&
                     (PDEStudioCore._ACTIVE_STAT_REGISTRY[] = st.registry)
                 reg = PDEStudioCore.get_stat_registry()
                 # (the values too: a hook or blueprint may change a statistic's list in place; the snapshot itself
                 # is never handed out, so it stays the caller's for the next restore)
                 reg == st.registry_entries || (empty!(reg); merge!(reg, deepcopy(st.registry_entries)))
             end,
             () -> _conversion_cache_on() == st.cache || enable_cache!(st.cache),
             () -> (_ERROR_FIELD[] = st.error_field),
             () -> _CONFIRMED_CODE == st.confirmed || (empty!(_CONFIRMED_CODE); union!(_CONFIRMED_CODE, st.confirmed)))
    for step in steps
        try
            step()
        catch e
            isnothing(err) && (err = e)
        end
    end
    isnothing(err) || throw(err)
    return nothing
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
# A tag in `lift` (tag => the height of its panel's top protrusion, in the panel's units) is lifted above that
# protrusion: above the title, which may reach into the corner when it is wider than the plot area. `edge` (left, right,
# bottom, top, in units) widens the margins where text reaches over the page's edge (`_fit_page!`).
function _layout_page!(fig, spec, tags, s, lift = Dict{Label, Float64}(), edge = (0.0, 0.0, 0.0, 0.0))
    u = _LENGTH_UNITS[spec.unit]
    nrows, ncols = size(fig.layout)   # (the panels' cells, and those of shared guides)
    ncols > 1 && colgap!(fig.layout, spec.colgap * u / s)
    nrows > 1 && rowgap!(fig.layout, spec.rowgap * u / s)
    fig.layout.alignmode[] = Outside((spec.margin .* (u / s) .+ edge)...)
    fontsize = spec.tag_fontsize * _LENGTH_UNITS[:pt] / s
    for label in tags   # (a little space towards the plot area below and to the right of the tag)
        label.fontsize[] = fontsize
        label.padding[] = (0, 0.3fontsize, 0.3fontsize + get(lift, label, 0.0), 0)
    end
    resize_to_layout!(fig)
    return Float64(size(fig.scene)[1])
end

"""
    render_figure(path; out = <path without .figure.toml>, save_path = get_save_path(), formats = [:png, :pdf],
                  digests = false, verify = nothing) -> Vector{String}

Renders the publication figure of the manifest `path` (a `<name>.figure.toml`, see the documentation page
*Publication Figures*): each panel's state file (the manifest's `csv` key: a state CSV or TOML) drawn as the studio's
export draws it, the panels in their cells of
one page, the page scaled uniformly to the manifest's width. Writes `out.png`, `out.pdf` (`formats`: any of `:png`,
`:pdf`, `:svg`) and the render report `out.render.toml`, and returns their paths.

- Not interactive and headless (CairoMakie): the panels are drawn in a studio of its own, which is closed
  afterwards; an open studio window is refused (close it with `reset_plotter!()`, or render in another Julia
  process). The active Makie backend is restored.
- Read-only: computing and PDEStudioCore's conversion cache are off, the panels write nothing into the store
  `save_path` (the folder holding `data/` with the run files the panels use; by default the configured save path;
  a panel with `save_path` in the manifest uses that store instead, relative to the manifest's folder, and the report
  names each panel's `store`); the page's files go to `out` (keep it out of stores and source folders). Both stay off
  for the whole load of a panel, also when its blueprint switches them on, and a blueprint that points the save path
  at another folder than the panel's store fails the panel. A blueprint's Julia code runs as on *Load*:
  render only figures whose manifest, CSVs, blueprints, store and reports you trust.
- A panel shows what its CSV chose, or fails: a field or other menu choice the data doesn't offer, a run that is
  missing or can't be read (also one of the stored runs it opened), a reference that can't be evaluated, a comparison
  other than the CSV's (an entry of *Compare Values* that matches nothing, other fields than its export recorded), a
  font file it names that is gone, a plot with only axes (reference slopes don't count), or an error logged while it is
  drawn is an error (the studio would fall back or leave it out). Each panel gets `set_error_field!` from its CSV: on
  where it shows or compares `:reference_error` (or compares all fields and its export had the setting on), off
  otherwise.
- Settings: each panel starts from the caller's window settings (mode, dimensions, parameter sliders); the target
  module, statistic registry, conversion cache, error field, computing and confirmed blueprints are put back after
  every panel and at the end, also after an error or an interrupt (which is rethrown).
- Plot styles: lines (1D), flat heatmaps, heatmap surfaces, and the 1D scatter, 2D scatter and scatter lines of
  particles and tables (`:scatter_1d`, `:scatter_2d`, `:scatter_lines`); other styles are refused. A cloud whose
  particles show no value is a plot with only axes. The report records per panel `rasterize` (the export's resolution
  factor of rasterised plots in the PDF and SVG, 0 for vectors) and, when it is on, `raster_dpi` on the page.
- Page width exact: one uniform scale for the whole page (Makie's unit is 1/96 inch); each panel keeps its own axis size
  and fonts (and pixel marker sizes: they scale with the page; markers in particle spacings are lengths of the data). The PNG is the page width at the manifest's `dpi` rounded to whole pixels, the PDF page is rounded to whole
  points (both are in the report), the SVG's size is given in CSS pixels (4/3 per point), rounded. Below the manifest's
  `min_scale` the render fails ("page scale X is below min_scale Y"); without that key a scale below 0.5 is warned
  about. Margins, gaps or tags that leave no room for the panels are an error.
- Tags are drawn at the outer top-left corner of their cell, over the y labels and beside the title, never on them:
  a tag that a wide title reaches is lifted above it, and one that still lies on text fails the render.
- Shared guides (`[[guide]]`, optional): one legend or colourbar for several panels, a copy of the first member's,
  at an edge of the page or in a cell; the members' own are hidden, their space kept (each panel laid out as
  without sharing), or given back with `collapse = true` (their rows or columns in the panels removed). Only if the members' guides agree as drawn (entries, labels, glyphs; colour range, map, norm,
  clipping, label); otherwise the render fails before writing, naming the guide, panels and property. Nothing of a
  panel's scales, ranges or styles changes. A legend at an edge longer than the columns (or rows) it spans is wrapped
  into more rows (columns) of entries; one that doesn't fit with one entry per row fails the render.
- Text reaching over the page's edge (with the default `margin = 0`, e.g. the half of the last x tick label that
  overhangs the plot area) widens the margin on that side by as much: the page keeps its width, the operation is
  listed in the report.
- All or nothing: the files are written into a temporary folder and renamed into place (the report last) only after
  every panel succeeded; a move that fails puts back the files already moved (only files the render put there); if
  that fails too, the previous files are kept in the temporary folder beside the output and the error names them. A
  failure (missing store or runs, an unsupported plot style, pending changes, a blank image) throws an error naming
  the panel id, its CSV and a repair hint, and leaves earlier output untouched. A folder, link, special file or input file at an output name is refused
  before drawing (nothing is removed); so is a PNG or page size that can't be written.
- `digests = true`: the report also records the SHA-256 and size of every input file (the manifest, panel CSVs,
  blueprint files, font files and the run files the panels resolved; each file once), as file-change fingerprints (a CSV exported
  again or a run file with a cached conversion differs, although nothing plotted changed). The inputs are read before
  and after drawing; a file that changed during the render fails it.
- `verify = report` (a report's path, or `true` for `<out>.render.toml`; implies `digests = true`): first checks the
  inputs against that earlier report as [`verify_figure`](@ref) does, and fails before drawing if anything differs,
  listing the files with their expected and observed digests (and again after drawing, when the input files used
  must also be exactly those the report lists). Accept intended edits by
  rendering with `digests = true` and without `verify`: the new report replaces the old one only once the render
  succeeded.

```julia
render_figure("paper/fig3.figure.toml"; save_path = "/data/runs", digests = true)   # paper/fig3.png, .pdf, .render.toml
render_figure("paper/fig3.figure.toml"; save_path = "/data/runs", verify = true)    # later: a release build checked
                                                                                     # against that report
```
"""
function render_figure(path::AbstractString; out::Union{Nothing, AbstractString} = nothing,
                       save_path::AbstractString = get_save_path(), formats = [:png, :pdf], digests::Bool = false,
                       verify::Union{Nothing, Bool, AbstractString} = nothing)
    spec = _read_figure(path)
    fmts = _figure_formats(formats)
    base = _figure_base(spec.path, out)
    store = _norm_dir(abspath(save_path))   # (as a panel's own store: `runs/` and `runs` are the same folder)
    # (needed by the panels without a store of their own in the manifest)
    any(p -> isempty(p.store), spec.panels) && !isdir(joinpath(store, "data")) &&
        throw(ArgumentError("save_path = $(repr(save_path)) is no store: it has no data folder with run files " *
                            "(pass the folder the studio's save path points to)"))
    manager.is_open &&
        throw(ArgumentError("render_figure draws its panels in a studio of its own and would replace the open " *
                            "studio: close it first (`reset_plotter!()`), or render in another Julia process"))
    # where the files go (checked now, before anything is drawn, and again just before they are moved into place)
    targets = [[base * ".$f" for f in fmts]; base * ".render.toml"]
    inputs = unique(String[spec.path; [p.csv for p in spec.panels]; reduce(vcat, [_blueprint_files(p.csv) for p in spec.panels])])
    _check_destinations(spec, targets, inputs)
    # explicit verification against an earlier report (before anything is drawn), and the inputs' digests. The report
    # is read and checked once: the check after drawing compares with the same baseline.
    vreport = verify === true ? base * ".render.toml" : verify isa AbstractString ? abspath(verify) : nothing
    baseline = isnothing(vreport) ? nothing : _load_report(vreport)
    digests |= !isnothing(vreport)
    hasher = Dict{String, Any}()                       # (file => (sha256, bytes) as read before and while drawing)
    hasher[spec.path] = _fingerprint_bytes(spec.bytes) # (the manifest: the bytes parsed are the bytes fingerprinted)
    if !isnothing(baseline)
        v = _verify(spec.path, baseline, store, f -> _fingerprint!(hasher, f), spec.bytes)
        v.ok || error(_verification_text(v; rendering = true))
    end
    track = _FileTrack(dirname(spec.path), joinpath(store, "data"))
    changed_while = String[]                             # (run files whose time stamp, size or inode changed since the start)
    stats0 = Dict{String, Tuple{Float64, Int, UInt}}()
    if digests
        _track!(track, "manifest", spec.path, nothing)
        for p in spec.panels
            _track!(track, "csv", p.csv, p.id)
            foreach(f -> _track!(track, "blueprint", f, p.id), _blueprint_files(p.csv))
        end
        foreach(t -> _fingerprint!(hasher, t.file), track.order)
        # (the stores the panels use, each once: an unused render store isn't read)
        foreach(st -> merge!(stats0, _store_stats(joinpath(st, "data"))), unique(normpath.(_store_of.(spec.panels, store))))
    end

    backend = Makie.current_backend()
    old_store = get_save_path()
    session = _session_settings()
    report_panels = Dict{String, Any}[]
    fig = nothing
    local s, W
    mkpath(dirname(base))
    stage = mktempdir(dirname(base); prefix = ".render_figure_", cleanup = false)
    keep_stage = Ref(false)   # (set when a failed publication couldn't put back the previous files kept there)
    try
        studio_headless!()
        _use_store!(store)
        fig = isnothing(spec.background) ? Figure() : Figure(; backgroundcolor = spec.background)
        tags = Label[]
        drawn = Tuple{Vector{Any}, Union{Nothing, Label}, Any}[]   # (the axes, the tag and the layout of each panel)
        # (a guide at the top or left edge takes the first row or column of the page: the panels move by one)
        roff = any(g -> g.edge === :top, spec.guides) ? 1 : 0
        coff = any(g -> g.edge === :left, spec.guides) ? 1 : 0
        guide_info = Dict{String, Any}()                    # (the guides of each member panel, as drawn)
        for p in spec.panels
            cell = fig.layout[(p.row + roff):(p.row + p.rowspan - 1 + roff),
                              (p.col + coff):(p.col + p.colspan - 1 + coff)] = GridLayout()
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
            collector = _WarnCollector(Base.CoreLogging.current_logger())
            _forget_font_files!()   # (a font file is read again for each panel: the one drawn is the one fingerprinted)
            # (and fingerprinted before it is drawn: a change while the panel reads it is found after drawing)
            digests && foreach(f -> _fingerprint!(hasher, f), _csv_font_files(p.csv))
            # each panel starts from the caller's settings and gives back what its CSV or code changed (also after an
            # error or an interrupt): the next panel, and the caller, never see them
            axes, run_files, style, compare, raster = try
                try
                    _restore_window_settings!(session)
                    _use_store!(_store_of(p, store))
                    Base.CoreLogging.with_logger(collector) do
                        reset_manager!()
                        launch_plotter()
                        drawn_axes = _render_panel_csv!(fig, target, p.csv)
                        (drawn_axes, _panel_run_files(_store_of(p, store)), string(manager.widgets[:plot_style].selection[]),
                         _panel_compare(), _panel_raster(drawn_axes))
                    end
                finally
                    _restore_process_settings!(session)
                end
            catch e
                e isa InterruptException && rethrow()
                throw(_panel_error(spec, p, _short(sprint(showerror, e), 400), store))
            end
            isempty(collector.errors) ||
                throw(_panel_error(spec, p, "errors were logged while it was drawn: " *
                                            _short(join(unique(collector.errors), "; "), 400), store))
            any(g -> p.id in g.members, spec.guides) && (guide_info[p.id] = _panel_guides(target))
            entry = Dict{String, Any}("id" => p.id, "csv" => p.csv, "csv_in_manifest" => p.given,
                                      "row" => p.row, "col" => p.col, "rowspan" => p.rowspan, "colspan" => p.colspan,
                                      "tag" => p.tag, "style" => style, "rasterize" => raster, "store" => _store_of(p, store),
                                      "axes" => length(axes), "run_files" => run_files,
                                      "font_files" => _panel_font_files(), "warnings" => unique(collector.warnings))
            if !isnothing(compare)
                entry["compare_target"], entry["compare"] = compare
            end
            # (a panel drawn with an equal aspect, `axis_general.aspect`: its height follows its limits)
            any(a -> a isa Axis && a.aspect[] isa DataAspect, axes) && (entry["aspect"] = "equal")
            isempty(p.store) || (entry["save_path_in_manifest"] = p.store_given)
            isnothing(baseline) || _check_baseline_compare(spec, p, entry, baseline, store)
            push!(drawn, (axes, label, target))
            bp = _panel_blueprint(p.csv)
            isempty(bp) || (entry["blueprint"] = bp)
            digests && _panel_digests!(entry, p, track, hasher, stats0, changed_while)
            push!(report_panels, entry)
            isnothing(_FIGURE_PANEL_HOOK[]) || _FIGURE_PANEL_HOOK[](p.id)   # (a test seam: after a panel is drawn)
        end

        # the shared guides: all checked before any is drawn (an error names the guide, panels and property)
        guides_drawn = _share_guides!(fig, spec, guide_info, roff, coff)

        # one uniform scale s (panel units per page unit) so that the page is `width` wide: the gaps, margins and
        # tags are page lengths, so the layout's width depends on s; a fixed point, reached in a few steps
        Wp = spec.width * _LENGTH_UNITS[spec.unit]          # (the page width in units of 1/96 inch)
        # (then the shared legends wrapped and the tags lifted where they need it; the page laid out again)
        s, W, fitted = _fit_page!(fig, spec, tags, Wp, drawn, guides_drawn)
        isnothing(_FIGURE_PAGE_HOOK[]) || _FIGURE_PAGE_HOOK[](fig)   # (a test seam: the page as laid out and fitted)
        H = Float64(size(fig.scene)[2])
        _check_page_size(spec, fmts, W * s * 0.75, H * s * 0.75)
        # where each panel landed: the plot area of its first axis, in units of the page figure (from the bottom left)
        # and its tag (the box of the tag's text with its padding), both in units of the page figure
        for (entry, (axes, label, _)) in zip(report_panels, drawn)
            ax = first(axes)
            box = _drawn_plot_rect(ax)   # (an equal-aspect axis: the part of its cell it fills)
            entry["first_axis_box"] = Float64[box.origin..., box.widths...]
            # (what a shared guide must leave alone: the first axis's limits and the colour range of its colour plot)
            lims = ax.finallimits[]
            entry["first_axis_limits"] = Float64[collect(lims.origin); collect(lims.origin .+ lims.widths)]
            cp = _colour_plot(ax)
            cr = isnothing(cp) ? nothing : _plot_value(cp, :colorrange)
            cr isa Union{Tuple, AbstractVector} && (entry["color_range"] = Float64.(collect(cr)))
            # (a rasterised plot is an image of `rasterize` pixels per panel unit in the PDF and SVG; one panel unit is
            # s/96 inch on the page)
            entry["rasterize"] > 0 && (entry["raster_dpi"] = 96 * entry["rasterize"] / s)
            if !isnothing(label)
                tb = label.layoutobservables.computedbbox[]
                entry["tag_box"] = Float64[tb.origin..., tb.widths...]
            end
        end
        report_guides = [_guide_report(spec, g, block, guide_info) for (g, block) in guides_drawn]
        if !isnothing(spec.min_scale) && s < spec.min_scale
            error("figure $(basename(spec.path)): page scale $(round(s; digits = 3)) is below min_scale " *
                  "$(spec.min_scale): widen the page or shrink the panels' window size\n  repair: give the panels a " *
                  "smaller axis size in the studio (Plot Width/Height, or the export setting axis_size, e.g. " *
                  "`axis_size = (7, :cm)` for a two-column page) and export them again, or raise `width` (or lower " *
                  "`min_scale`) in the manifest")
        end

        files = String[]
        outputs = Dict{String, Any}[]                       # (the images, as written: name, format, size, SHA-256)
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
            sha, bytes = _fingerprint(file)
            push!(outputs, Dict{String, Any}("format" => string(f), "path" => basename(file), "sha256" => sha,
                                             "bytes" => bytes))
        end
        # the inputs read again after drawing: a file that changed during the render fails it (and a verified one must
        # still match its report)
        digests && _check_unchanged(spec, track, hasher, changed_while, baseline, store)

        pt = s * 0.75
        page = Dict{String, Any}(
            "requested_width" => spec.width, "unit" => string(spec.unit),
            "scale" => s, "panel_units" => [W, H],
            "width_cm" => W * s * 2.54 / 96, "height_cm" => H * s * 2.54 / 96,
            "width_pt" => W * pt, "height_pt" => H * pt,
            "pdf_page_pt" => [round(Int, W * pt), round(Int, H * pt)],
            "png_px" => [round(Int, W * s * spec.dpi / 96), round(Int, H * s * spec.dpi / 96)], "dpi" => spec.dpi,
            "note" => "1 unit = 1/96 inch; the PDF page is rounded to whole points, the PNG and the SVG (CSS pixels, " *
                      "4/3 per point) to whole pixels")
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
                                          "outputs" => outputs,
                                          "operations" => vcat(["uniform page scale $(round(s; sigdigits = 6))",
                                                                "page tags ($(count(p -> !isempty(p.tag), spec.panels)))"],
                                                               [r["operation"] for r in report_guides], fitted),
                                          "loaded" => _loaded_versions(),
                                          "project" => something(Base.active_project(), ""),
                                          # (4 only with a panel's own store: its run files have base "manifest")
                                          "report_version" => all(p -> isempty(p.store), spec.panels) ? 3 : 4,
                                          "digests" => digests),
            "page" => page, "panel" => report_panels)
        isempty(report_guides) || (report["guide"] = report_guides)
        digests && (report["digests"] = _digest_report(track, hasher, store))
        report_file = joinpath(stage, basename(base) * ".render.toml")
        open(io -> TOML.print(io, report; sorted = true), report_file, "w")
        push!(files, report_file)

        # everything succeeded: the destinations checked again (now with the run and font files read), then the files
        # moved into place, the report last; a failing move puts back what was there
        used = [joinpath(e["store"], "data", rf["name"]) for e in report_panels for rf in e["run_files"]]
        _check_destinations(spec, targets, unique([inputs; used; [f for e in report_panels for f in e["font_files"]]]))
        _publish!(files, targets, stage, keep_stage)
        return targets
    finally
        # the caller's settings first (each step also when one before it fails), the temporary folder last: the
        # store before `reset_manager!`, which reads the presets of the store it finds
        try
            try
                manager.is_open && reset_plotter!()
            finally
                try
                    _use_store!(old_store)
                    _restore_window_settings!(session)
                finally
                    try
                        _restore_process_settings!(session)
                    finally
                        try
                            reset_manager!()
                            _set_compute_setting!(session.compute)
                        finally
                            backend === nothing || backend === CairoMakie || backend.activate!()
                        end
                    end
                end
            end
        finally
            try
                keep_stage[] || rm(stage; recursive = true, force = true)
            catch e
                e isa InterruptException && rethrow()
                @warn "render_figure: could not remove its temporary folder $stage" exception = e
            end
        end
    end
end

# The uniform page scale s (panel units per page unit) for which the page is `Wp` units wide, and the layout's width
# in units: the gaps, margins and tags are page lengths, so the layout's width depends on s; a fixed point, reached in
# a few steps. A page on which they leave no room for the panels (s would go to 0) is an error, as is one whose layout
# doesn't settle; nothing is written then.
function _page_scale!(fig, spec, tags, Wp, lift = Dict{Label, Float64}(), edge = (0.0, 0.0, 0.0, 0.0))
    name = basename(spec.path)
    u = _LENGTH_UNITS[spec.unit]
    ncols = size(fig.layout)[2]
    fixed = (spec.margin[1] + spec.margin[2] + spec.colgap * (ncols - 1)) * u   # (page lengths across the page)
    fixed < Wp ||
        error("figure $name: the page width $(spec.width) $(spec.unit) leaves no room for the panels: the left and " *
              "right margins ($(spec.margin[1]) + $(spec.margin[2])) and the gaps between the $ncols columns " *
              "($(spec.colgap) each) take $(round(fixed / u; sigdigits = 4)) $(spec.unit)\n  repair: raise `width`, or " *
              "lower `margin` or `colgap` in the manifest")
    noroom() = error("figure $name: the page width $(spec.width) $(spec.unit) leaves no room for the panels after " *
                     "the gaps, margins and tags (the page scale would go to 0)\n  repair: raise `width`, or lower " *
                     "`margin`, `colgap`, `tag_fontsize` or shorten the tags")
    s = 1.0
    W = _layout_page!(fig, spec, tags, s, lift, edge)
    converged = false
    for _ in 1:100
        s_new = Wp / W
        (isfinite(s_new) && s_new >= _MIN_PAGE_SCALE) || noroom()
        if abs(s_new - s) <= 1e-9 * s
            converged = true
            break
        end
        s = s_new
        W = try
            _layout_page!(fig, spec, tags, s, lift, edge)
        catch e
            e isa InterruptException && rethrow()
            e isa InexactError || e isa OverflowError || rethrow()
            noroom()
        end
    end
    # (a layout of Float32 lengths may stop a hair short of 1e-9: accepted when the page is the requested width to a
    # millionth)
    converged || abs(Wp / W - s) <= 1e-6 * s ||
        error("figure $name: the page layout doesn't settle on the width $(spec.width) $(spec.unit) (page scale " *
              "$(round(s; sigdigits = 4)) → $(round(Wp / W; sigdigits = 4)))\n  repair: raise `width`, or lower " *
              "`margin`, `colgap`, `tag_fontsize` or shorten the tags")
    s = Wp / W
    (W > 0 && isfinite(s) && s >= _MIN_PAGE_SCALE) || noroom()
    return s, W
end

const _FIT_STEPS = Ref(1000)

# The page laid out at its scale (`_page_scale!`), then fitted: a shared legend at an edge of the page is as wide (at
# the top or bottom) or as high (at the right or left) as the cells it spans, which don't make room for it, so one that
# overflows them is wrapped into one more row (or column) of entries at a time, and one that doesn't fit with one
# entry per row is an error; a tag that overlaps text (a title wider than its plot area reaches into the tag's corner)
# is lifted above its panel's top protrusion, and one that still overlaps text is an error; text that reaches over the
# page's edge (Makie's layout doesn't count the half of an end tick label that overhangs the plot area sideways, and
# the manifest's margin is 0 by default) widens the page's margin on that side by as much, so it is drawn whole on the
# page of the same width (the panels a little smaller). Nothing is written before. Returns the scale, the layout's width and the operations done (for the report). At most `_FIT_STEPS[]`
# layout steps (a test seam); a legend that still doesn't fit afterwards is an error as well.
function _fit_page!(fig, spec, tags, Wp, drawn, guides_drawn)
    name = basename(spec.path)
    lift = Dict{Label, Float64}()
    edge = zeros(4)                                          # (margin added at the left, right, bottom, top, in units)
    ops = String[]
    s, W = _page_scale!(fig, spec, tags, Wp, lift, Tuple(edge))
    legends = [(g, b) for (g, b) in guides_drawn if b isa Legend && g.edge !== :cell]
    banks0 = Dict(g.id => Int(b.nbanks[]) for (g, b) in legends)
    for _ in 1:_FIT_STEPS[]
        changed = false
        for (g, b) in legends
            across = g.edge in (:top, :bottom) ? 1 : 2           # (the legend's length along its edge)
            _legend_overflows(b, across) || continue
            b.nbanks[] >= max(_legend_entry_count(b), 1) && _legend_misfit(name, g, _legend_need_room(b, across)...)
            b.nbanks[] = Int(b.nbanks[]) + 1
            changed = true
        end
        if !changed
            for (_, label, target) in drawn
                (isnothing(label) || haskey(lift, label) || !_tag_overlaps(fig, label)) && continue
                lift[label] = _top_protrusion(target)
                changed = true
            end
        end
        if !changed
            over = _text_overhang(fig)
            for i in 1:4
                over[i] > _EDGE_SLACK || continue
                edge[i] += over[i]
                changed = true
            end
        end
        changed || break
        s, W = _page_scale!(fig, spec, tags, Wp, lift, Tuple(edge))
    end
    for (g, b) in legends   # (the final layout: a legend still too long, after the last step, fails too)
        across = g.edge in (:top, :bottom) ? 1 : 2
        _legend_overflows(b, across) && _legend_misfit(name, g, _legend_need_room(b, across)...)
    end
    for (g, b) in legends
        k = Int(b.nbanks[])
        k == banks0[g.id] && continue
        push!(ops, "shared legend \"$(g.id)\" wrapped into $k $(g.edge in (:top, :bottom) ? "rows" : "columns") " *
                   "of entries (to fit the cells it spans)")
    end
    for (p, (_, label, _)) in zip(spec.panels, drawn)
        isnothing(label) && continue
        haskey(lift, label) && push!(ops, "tag of panel \"$(p.id)\" lifted above its title (which reaches into " *
                                          "the tag's corner)")
        _tag_overlaps(fig, label) &&
            error("figure $name: the tag of panel \"$(p.id)\" overlaps text of the page (a title or label of " *
                  "another panel); nothing was written\n  repair: shorten the titles in the studio and export the " *
                  "panels again, raise `colgap`/`rowgap`, or shorten the tag")
    end
    if any(>(0), edge)
        side = ("left", "right", "bottom", "top")
        pt = round.(edge .* (s * 0.75); digits = 2)
        push!(ops, "page margin widened for text reaching over the page edge: " *
                   join(["$(side[i]) +$(pt[i]) pt" for i in 1:4 if edge[i] > 0], ", ") *
                   " (the page keeps its width, the panels are scaled to fit)")
    end
    clash = _panel_text_clash(drawn)   # (texts of two panels on each other: e.g. facing end tick labels after a guide
    if !isnothing(clash)               # collapsed and gave its space back)
        i, j, ox, oy = clash
        a, b = spec.panels[i], spec.panels[j]
        side = (a.col + a.colspan - 1 < b.col || b.col + b.colspan - 1 < a.col) ? :col : :row
        gap = side === :col ? spec.colgap : spec.rowgap
        need = (side === :col ? ox : oy) * s / _LENGTH_UNITS[spec.unit]   # (the overlap in the manifest's unit)
        hint = ceil(gap + 1.25 * need; sigdigits = 2)   # (a little more than the overlap: the page scale changes too)
        collapsed = any(g -> g.collapse && (a.id in g.members || b.id in g.members), spec.guides)
        error("figure $name: texts of panels \"$(a.id)\" and \"$(b.id)\" overlap on the page (e.g. their facing tick " *
              "labels" * (collapsed ? ", after a collapsed guide gave its space back" : "") * "); nothing was " *
              "written\n  repair: raise `$(side)gap` in the manifest's [figure] (e.g. $(side)gap = $hint, in " *
              "$(spec.unit))" * (collapsed ? ", keep the guide's space (`collapse = false`)" : "") * ", or shorten " *
              "the facing tick labels in the studio")
    end
    over = _text_overhang(fig)   # (the final layout: text still over the edge, after the last step, fails)
    any(>(_EDGE_SLACK), over) &&
        error("figure $name: text of the page reaches over its edge by $(round(maximum(over); digits = 1)) units " *
              "even after widening the margin; nothing was written\n  repair: set `margin` in the manifest's " *
              "[figure] (e.g. margin = 0.2 cm), or shorten the outermost tick labels or titles in the studio")
    return s, W, ops
end

# The first two panels (indices in the manifest's order) whose texts (each tick label, title or label, also rotated
# ones such as a y label) have glyphs closer than `_INK_CLEARANCE` units to each other on the page, with the shift
# across and along that separates all their glyphs (by the clearance), in units; or `nothing`. Glyphs are measured
# by their ink (FreeType's ink boxes, the glyph's own rotation applied): the font's line height and the advances of
# blanks (trailing spaces, an empty label) don't count, so texts whose boxes overlap only in unused space pass.
function _panel_text_clash(drawn)
    texts = [_ink_boxes(_layout_blocks(target)) for (_, _, target) in drawn]
    c = _INK_CLEARANCE
    xnear(a, b) = min(a[3], b[3]) - max(a[1], b[1]) > -c
    ynear(a, b) = min(a[4], b[4]) - max(a[2], b[2]) > -c
    for i in eachindex(texts), j in (i + 1):lastindex(texts)
        clash = false
        for (ua, ga) in texts[i], (ub, gb) in texts[j]
            xnear(ua, ub) && ynear(ua, ub) || continue   # (strings far apart: their glyphs are, too)
            clash = any(a -> any(b -> xnear(a, b) && ynear(a, b), gb), ga)
            clash && break
        end
        clash || continue
        # (the shift of one panel's texts against the other's that separates all their glyphs by the clearance: across,
        # every pair at the same height must clear, in the cheaper direction; along, every pair side by side)
        right = left = up = down = 0.0
        for (_, ga) in texts[i], (_, gb) in texts[j], a in ga, b in gb
            if ynear(a, b)
                right = max(right, a[3] - b[1] + c); left = max(left, b[3] - a[1] + c)
            end
            if xnear(a, b)
                up = max(up, a[4] - b[2] + c); down = max(down, b[4] - a[2] + c)
            end
        end
        return (i, j, min(right, left), min(up, down))
    end
    return nothing
end

const _INK_CLEARANCE = 0.5   # (units: glyphs of two panels closer than this touch on the page, antialiased)

# The visible strings of the texts of `blocks` (units of the page figure), each as (the box around its glyphs, the
# ink box [x0, y0, x1, y1] of each glyph that has ink); blanks have none, a string of only blanks is left out. A text
# whose glyphs can't be read here is measured by its string boxes (advances included).
function _ink_boxes(blocks)
    out = Tuple{NTuple{4, Float64}, Vector{NTuple{4, Float64}}}[]
    for b in blocks
        hasproperty(b, :blockscene) || continue
        sc = b.blockscene
        sc.visible[] || continue
        for p in sc.plots
            p isa Makie.Text && p.visible[] || continue
            strings = try
                _glyph_ink_boxes(p)
            catch e
                e isa InterruptException && rethrow()
                nothing
            end
            if isnothing(strings)
                strings = Vector{NTuple{4, Float64}}[]
                for bb in Makie.string_boundingboxes(p)
                    lo, w = Makie.origin(bb), Makie.widths(bb)
                    (w[1] > 0 && w[2] > 0 && all(isfinite, lo) && all(isfinite, w)) || continue
                    push!(strings, [(lo[1], lo[2], lo[1] + w[1], lo[2] + w[2])])
                end
            end
            for g in strings
                isempty(g) && continue
                push!(out, ((minimum(x[1] for x in g), minimum(x[2] for x in g), maximum(x[3] for x in g),
                             maximum(x[4] for x in g)), g))
            end
        end
    end
    return out
end

# The ink boxes of the glyphs of a text plot, one list per string, in its marker space (as Makie places them: glyph
# origin, rotation, offset and the string's position; cf. `Makie.glyph_boundingboxes`, which uses the advance and the
# font's line height instead of the ink). Lines of LaTeX strings (fraction bars) aren't glyphs and aren't included.
function _glyph_ink_boxes(p)
    Makie.register_markerspace_positions!(p)
    gi, ext, scales = p.glyphindices[], p.glyph_extents[], p.text_scales[]
    offsets, rots, blocks, pos = p.marker_offset[], p.text_rotation[], p.text_blocks[], p.markerspace_positions[]
    perblock = length(pos) == length(blocks)
    return map(enumerate(blocks)) do (k, idxs)
        boxes = NTuple{4, Float64}[]
        for i in idxs
            gi[i] == 0 && continue
            ink = ext[i].ink_bounding_box
            s = scales[i]
            w, o = Makie.widths(ink) .* s, Makie.origin(ink) .* s
            (w[1] > 0 && w[2] > 0) || continue   # (a blank: no ink)
            bb = Makie.rotate_bbox(Rect3d(Point3d(o[1], o[2], 0), Vec3d(w[1], w[2], 0)), rots[i]) +
                 Makie.to_ndim(Point3d, offsets[i], 0) + Makie.to_ndim(Point3d, perblock ? pos[k] : pos[i], 0)
            lo, ww = Makie.origin(bb), Makie.widths(bb)
            all(isfinite, lo) && all(isfinite, ww) || continue
            push!(boxes, (lo[1], lo[2], lo[1] + ww[1], lo[2] + ww[2]))
        end
        boxes
    end
end

const _EDGE_SLACK = 0.5   # (units a glyph box may reach over the page's edge: Makie's text boxes are float32 lengths)

# How far the visible texts of the page (`_text_boxes` of all its blocks) reach over its edges, in units: [left,
# right, bottom, top], each at least 0
function _text_overhang(fig)
    W, H = size(fig.scene)
    over = zeros(4)
    for (x0, y0, x1, y1) in _text_boxes(fig.content)
        over .= max.(over, (-x0, x1 - W, -y0, y1 - H))
    end
    return over
end

# The error of a shared legend at an edge that doesn't fit the cells it spans (an edge guide spans its members' rows
# or columns: more members, a cell or another edge give it more room)
function _legend_misfit(name, g, need, room)
    what, per = g.edge in (:top, :bottom) ? ("width of the columns", "row") : ("height of the rows", "column")
    error("figure $name: the shared legend \"$(g.id)\" doesn't fit the $what it spans at the $(g.edge) edge even " *
          "with one entry per $per ($(round(need; digits = 1)) units, room $(round(room; digits = 1))); nothing was " *
          "written\n  repair: shorten the legend labels or title in the studio and export the panels again, or place " *
          "the guide in a cell of its own (`row`, `col`, `rowspan`, `colspan` instead of `edge`) or at another edge " *
          "(an edge guide spans the rows or columns of its `members`)")
end

# The boxes [x0, y0, x1, y1] (in units of the page figure, from the bottom left) of the visible texts of `blocks`
# (titles, labels, tick labels, legend entries, tags), but those of `except`
function _text_boxes(blocks, except = nothing)
    out = NTuple{4, Float64}[]
    for b in blocks
        (b === except || !hasproperty(b, :blockscene)) && continue
        sc = b.blockscene
        sc.visible[] || continue
        for p in sc.plots
            p isa Makie.Text && p.visible[] || continue
            bb = Makie.boundingbox(p, :data)
            lo, w = Makie.origin(bb), Makie.widths(bb)
            (w[1] > 0 && w[2] > 0 && all(isfinite, lo) && all(isfinite, w)) || continue
            push!(out, (lo[1], lo[2], lo[1] + w[1], lo[2] + w[2]))
        end
    end
    return out
end

# The blocks (axes, legends, colourbars, labels) of a layout and of the layouts in it
function _layout_blocks(gl)
    out = Any[]
    for c in gl.content
        c.content isa GridLayout ? append!(out, _layout_blocks(c.content)) : push!(out, c.content)
    end
    return out
end

# Whether the text of the tag (its box without the padding) overlaps another text of the page (by more than half a
# unit: glyph boxes of neighbours may touch)
function _tag_overlaps(fig, label)
    tb = label.layoutobservables.computedbbox[]
    pad = label.padding[]
    x0, y0 = tb.origin[1] + pad[1], tb.origin[2] + pad[3]
    x1, y1 = tb.origin[1] + tb.widths[1] - pad[2], tb.origin[2] + tb.widths[2] - pad[4]
    return any(_text_boxes(fig.content, label)) do (a0, b0, a1, b1)
        min(x1, a1) - max(x0, a0) > 0.5 && min(y1, b1) - max(y0, b0) > 0.5
    end
end

# How far the texts of a panel (its layout `target`) reach above its plot areas, in units: the tag is lifted by that
# much (besides its usual gap), so it lies above the panel's titles
function _top_protrusion(target)
    bb = target.layoutobservables.computedbbox[]
    top = bb.origin[2] + bb.widths[2]
    return max(0.0, maximum((b[4] for b in _text_boxes(_layout_blocks(target))); init = top) - top)
end

# The store a panel's runs are looked up in: its own (`[[panel]] save_path`) or the render's
_store_of(p::_FigurePanel, store::AbstractString) = isempty(p.store) ? store : p.store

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

# Refuses destinations that can't be replaced by a file safely (before anything is drawn and again before publishing):
# a folder, a link, something that is no regular file, an input of the render, or a parent that is no folder. All
# problems in one error; nothing is written.
function _check_destinations(spec, targets, inputs)
    probs = String[]
    parent = dirname(first(targets))
    ispath(parent) && !isdir(parent) && push!(probs, "$parent (the output folder) exists and is no folder")
    for t in targets
        if islink(t)
            push!(probs, "$t is a symbolic link (to $(readlink(t))): remove it, or choose another `out`")
        elseif isdir(t)
            push!(probs, "$t is a folder: a render never replaces a folder (move it away, or choose another `out`)")
        elseif ispath(t) && !isfile(t)
            push!(probs, "$t exists and is no regular file (a device, a pipe or a socket)")
        elseif isfile(t)
            i = findfirst(f -> ispath(f) && samefile(f, t), inputs)
            isnothing(i) || push!(probs, "$t is an input of the figure ($(inputs[i])): choose another `out`")
        end
    end
    isempty(probs) ||
        throw(ArgumentError("figure $(basename(spec.path)): can't write its output (nothing was written):\n  - " *
                            join(probs, "\n  - ")))
    return nothing
end

# A test seam: called with the page figure once it is laid out and fitted, before it is saved (`nothing`: not called)
const _FIGURE_PAGE_HOOK = Ref{Any}(nothing)

# A test seam: called with the destination before each file is moved into place (`nothing`: not called)
const _FIGURE_PUBLISH_HOOK = Ref{Any}(nothing)

# The file system identity of a file (device and inode), or `nothing`
function _file_id(f::AbstractString)
    st = stat(f)
    return isfile(st) && !islink(f) ? (st.device, st.inode) : nothing
end

# Moves the staged `files` to `targets` (each a rename in the same folder, replacing a file atomically; never a
# recursive removal). The file a target replaces is kept (a hard link, or a copy, in `stage`) until all are in place:
# when a move fails, the targets already moved are put back as they were (or removed if they didn't exist), and the
# error is thrown. Only a target this call installed is touched (checked by its inode): a file another writer put
# there is left alone. If putting back fails, the files kept in `stage` are not removed (`keep[] = true`) and the
# error names them and both errors. (Per file: a crash of the process in between can leave a mixed set.)
function _publish!(files, targets, stage, keep::Ref{Bool} = Ref(false))
    moved = Tuple{String, Union{Nothing, String}, Any}[]   # (target, the old file kept or nothing, the id installed)
    try
        for (i, (f, t)) in enumerate(zip(files, targets))
            old = nothing
            if isfile(t)
                old = joinpath(stage, ".previous_$i")
                try
                    hardlink(t, old)
                catch e
                    e isa InterruptException && rethrow()
                    cp(t, old)
                end
            end
            id = _file_id(f)
            isnothing(_FIGURE_PUBLISH_HOOK[]) || _FIGURE_PUBLISH_HOOK[](t)
            Base.Filesystem.rename(f, t)
            push!(moved, (t, old, id))   # (only after the move: a failed move installed nothing)
        end
    catch e
        failures = String[]
        for (t, old, id) in Iterators.reverse(moved)
            try
                ours = ispath(t) && _file_id(t) == id
                if !ours
                    error("$t is no longer the file this render put there (another writer replaced or removed it)")
                elseif isnothing(old)
                    rm(t)
                else
                    Base.Filesystem.rename(old, t)
                end
            catch e2
                push!(failures, "$t: " * _short(sprint(showerror, e2), 200) *
                                (isnothing(old) ? "" : " (its previous file is kept at $old)"))
            end
        end
        if !isempty(failures)
            keep[] = true
            kept = [x[2] for x in moved if !isnothing(x[2]) && ispath(x[2])]
            msg = "render_figure: moving the files into place failed (" * _short(sprint(showerror, e), 300) *
                  "), and putting back the previous files failed too:\n  - " * join(failures, "\n  - ") *
                  "\n  the previous files are kept in $stage" * (isempty(kept) ? "" : " ($(join(kept, ", ")))") *
                  ": copy them back by hand"
            e isa InterruptException && (@error msg; rethrow())   # (an interrupt stays one; the kept files are named)
            throw(ErrorException(msg))
        end
        e isa InterruptException && rethrow()
        throw(ErrorException("render_figure: moving the files into place failed, the previous files were put back " *
                             "(nothing was written): " * _short(sprint(showerror, e), 300)))
    end
    return nothing
end

# Refuses a page whose images can't be written as asked (before Cairo): sides of `w` × `h` pt
function _check_page_size(spec, fmts, w, h)
    lo, hi = _PAGE_PT_LIMITS
    probs = String[]
    (lo <= w <= hi && lo <= h <= hi) ||
        push!(probs, "the page is $(round(w; sigdigits = 4)) × $(round(h; sigdigits = 4)) pt; each side must be " *
                     "$(Int(lo)) to $(Int(hi)) pt")
    if :png in fmts
        px = (w, h) ./ 72 .* spec.dpi
        all(x -> 1 <= round(x) <= _PNG_PX_MAX, px) ||
            push!(probs, "the PNG would be $(round(Int, px[1])) × $(round(Int, px[2])) pixels at $(spec.dpi) dpi; " *
                         "each side must be 1 to $_PNG_PX_MAX pixels (change `dpi` or `width`)")
    end
    isempty(probs) || error("figure $(basename(spec.path)): " * join(probs, "; ") * " (nothing was written)")
    return nothing
end

# File-backed fonts: the panel's font file (`axis_general.font` naming a file), as an absolute path, or none
function _panel_font_files()
    key = strip(string(get(get(manager.ui, :axis_general, Dict{Symbol, Any}()), :font, "default")))
    (isempty(key) || key == "default" || !isfile(key)) && return String[]
    return [normpath(abspath(key))]
end
# Drops the cached fonts read from files (`_FONT_CACHE` is keyed by the text): the next use reads the file again, and
# one whose file is gone since it was cached isn't drawn from the cache (its origin is kept in `_FONT_FILE_KEYS`)
function _forget_font_files!()
    lock(_FONT_CACHE_LOCK) do
        foreach(k -> (k in _FONT_FILE_KEYS || isfile(k)) && delete!(_FONT_CACHE, k), collect(keys(_FONT_CACHE)))
        empty!(_FONT_FILE_KEYS)
    end
    return nothing
end
# The font file a panel state file (CSV or TOML) names (`axis_general.font` naming an existing file), as an absolute
# path, or none (read before the panel is drawn, so that its first fingerprint comes before the drawing reads it). The
# raw text, as the loader takes a text option (a file named `1e3` is that file, not the number 1000.0).
function _csv_font_files(csv::AbstractString)
    font = try
        _raw_value(last(_read_state(csv)), "UI", "axis_general", "font")
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    font isa AbstractString || return String[]
    key = strip(font)
    (isempty(key) || key == "default" || !isfile(key)) && return String[]
    return [normpath(abspath(key))]
end

# Whether a PNG is one colour only
function _blank_png(file::AbstractString)
    img = Makie.FileIO.load(file)
    return all(==(first(img)), img)
end

# --- shared guides (`[[guide]]`, phase 3) ------------------------------------------------------------------------
# A shared guide is a page operation: the members' own legends (or colourbars) are hidden, their space in the panel's
# layout kept (so every panel is laid out exactly as alone, and its plot areas keep their place and size), and one
# copy of the first member's guide is drawn where the manifest says. Allowed only when the members' guides agree in
# everything they show, read from the drawn panels; it never changes a range, colour map, scale or style.

# Attributes of a legend or colourbar that only place it (not compared, set by the placement of the shared copy)
const _GUIDE_LAYOUT_ATTRS = (:halign, :valign, :width, :height, :tellwidth, :tellheight, :alignmode, :margin,
                             :orientation, :nbanks, :vertical, :flipaxis, :flip_vertical_label, :entrygroups)

_attr_value(b, k) = (v = getproperty(b, k); v isa Observable ? v[] : v)

# The guides of a panel just drawn into `target`, with what the studio knows about them (read before the next panel
# resets the studio)
function _panel_guides(target::GridLayout)
    blocks = [c.content for c in target.content]
    axes = _plot_axes_of(target)
    return (legends = Any[b for b in blocks if b isa Legend], colorbars = Any[b for b in blocks if b isa Colorbar],
            subplots = length(get(manager.layout_dict[], :Plots, ())), axis = isempty(axes) ? nothing : first(axes),
            quantity = (string(manager.widgets[:u_axis].selection[]), _subplot_component(1)),
            legend_ids = copy(manager.legend_ids), categorical = !isempty(manager.categories))
end

# A loaded font (`FTFont`) as compared in guides: by its family, style and the SHA-256 of the font file's bytes, not by
# the object (a font read from a file is read again for each panel, `_forget_font_files!`, so two panels never hold the
# same `FTFont`, and `FTFont` is mutable: `isequal` is identity). `file` (the path, when the font was read from a file
# by the font option) only names it in messages.
struct _FontId
    family::String
    style::String
    digest::String
    file::String
end
function _FontId(f::Makie.FreeTypeAbstraction.FTFont)
    bytes = getfield(f, :mmapped)
    digest = bytes isa AbstractVector{UInt8} ? first(_fingerprint_bytes(bytes)) : ""
    file = lock(() -> get(_FONT_FILE_OF, f, ""), _FONT_CACHE_LOCK)
    return _FontId(something(f.family_name, ""), something(f.style_name, ""), digest, file)
end
_font_same(a::_FontId, b::_FontId) = a.family == b.family && a.style == b.style && a.digest == b.digest
Base.isequal(a::_FontId, b::_FontId) = _font_same(a, b)
Base.:(==)(a::_FontId, b::_FontId) = _font_same(a, b)
Base.hash(a::_FontId, h::UInt) = hash((a.family, a.style, a.digest), hash(:_FontId, h))
Base.show(io::IO, a::_FontId) = print(io, "font \"", strip(a.family * " " * a.style), "\" (",
    isempty(a.file) ? "" : "file $(repr(a.file)), ", isempty(a.digest) ? "no file bytes" : "SHA-256 $(first(a.digest, 12))…", ")")

# Values compared as drawn: colours resolved (`:red` = RGBA(1, 0, 0, 1)), fonts by family, style and file bytes
# (`_FontId`), functions and immutable structs by their type and fields (a formatter or scale built again for each panel)
_guide_value(k::Symbol, v::Makie.FreeTypeAbstraction.FTFont) = _FontId(v)
_guide_value(k::Symbol, v::Union{Tuple, AbstractVector}) =
    any(x -> x isa Makie.FreeTypeAbstraction.FTFont, v) ? map(x -> _guide_value(k, x), v) : _guide_value_any(k, v)
_guide_value(k::Symbol, v) = _guide_value_any(k, v)
function _guide_value_any(k::Symbol, v)
    name = string(k)
    try
        occursin("colormap", name) && v !== nothing && return Makie.to_colormap(v)
        (occursin("color", name) && (v isa Union{Symbol, AbstractString})) && return Makie.to_color(v)
    catch
    end
    return v
end
# A value compared as `value` and shown as `text` in messages (a colour map by its name, not its 256 colours)
struct _Shown
    value::Any
    text::String
end
Base.show(io::IO, x::_Shown) = print(io, x.text)
_shown_colormap(raw) = _Shown(_guide_value(:colormap, raw), raw isa AbstractVector && length(raw) > 4 ?
                              "a colour map of $(length(raw)) colours" : repr(raw))
_same_value(a::_Shown, b::_Shown) = _same_value(a.value, b.value)
function _same_value(a, b)
    isequal(a, b) && return true
    typeof(a) === typeof(b) || return false
    T = typeof(a)
    (a isa Function || (isstructtype(T) && !ismutabletype(T))) && nfields(a) > 0 || return false
    return all(i -> _same_value(getfield(a, i), getfield(b, i)), 1:nfields(a))
end

# The resolution factor the data plots of a panel just drawn are rasterised with in vector images (the export's
# `rasterize`: pixels per panel unit; 0 = drawn as vectors), the largest of its plots
function _panel_raster(axes)
    r = 0
    for p in _panel_data_plots(axes)
        v = try
            to_value(p.rasterize)
        catch e
            e isa InterruptException && rethrow()
            0
        end
        v isa Union{Bool, Integer} && (r = max(r, Int(v)))
    end
    return r
end

# The plot of an axis that carries the colour map (the heatmap or surface, or the scatter of a particle style coloured
# by its values), or `nothing`. A scatter of one colour or of categorical colours (a colour per particle, no colour
# map) carries none.
function _colour_plot(ax)
    isnothing(ax) && return nothing
    plots = ax.scene.plots
    i = findfirst(p -> p isa Union{Heatmap, Surface, Image} || _colour_mapped_scatter(p), plots)
    return isnothing(i) ? nothing : plots[i]
end
_colour_mapped_scatter(p) = p isa Scatter && (c = to_value(p.color); c isa AbstractArray{<:Real})
_plot_value(p, k) = try
    _guide_value(k, to_value(getproperty(p, k)))
catch
    missing
end

# What a guide shows, as an ordered list of property => value (two members agree if the lists are equal)
function _guide_signature(kind::Symbol, info)
    sig = Pair{String, Any}[]
    if kind === :colorbar
        cb = only(info.colorbars)
        lims = _attr_value(cb, :limits)
        lims isa Union{Nothing, Makie.Automatic} && (lims = _attr_value(cb, :colorrange))
        push!(sig, "shown quantity (field, component)" => info.quantity,
                   "colour range" => (lims isa Union{Tuple, AbstractVector} ? Float64.(collect(lims)) : lims),
                   "colour map" => _shown_colormap(_attr_value(cb, :colormap)),
                   "norm (colour scale)" => _attr_value(cb, :scale),
                   "clipping below the range (lowclip)" => _guide_value(:lowclip, _attr_value(cb, :lowclip)),
                   "clipping above the range (highclip)" => _guide_value(:highclip, _attr_value(cb, :highclip)),
                   "label" => _attr_value(cb, :label))
        p = _colour_plot(info.axis)
        if !isnothing(p)
            cr = _plot_value(p, :colorrange)
            push!(sig, "colour range of the drawn plot" => (cr isa Union{Tuple, AbstractVector} ? Float64.(collect(cr)) : cr),
                       "colour map of the drawn plot" => _Shown(_plot_value(p, :colormap), "(the plot's)"),
                       "colour scale of the drawn plot" => _plot_value(p, :colorscale),
                       "clipping of the drawn plot" => (_plot_value(p, :lowclip), _plot_value(p, :highclip)),
                       "colour of missing values (nan_color)" => _plot_value(p, :nan_color))
        end
        block, T = cb, Colorbar
    else
        leg = only(info.legends)
        groups = _attr_value(leg, :entrygroups)
        labels(g) = [string(_attr_value(e, :label)) for e in g[2]]
        push!(sig, "entries (the methods and series they stand for)" => info.legend_ids,
                   "title" => [string(something(g[1], "")) for g in groups],
                   "entry labels" => [labels(g) for g in groups])
        for g in groups, (j, e) in enumerate(g[2])
            glyph = [(nameof(typeof(el)), [k => _guide_value(k, to_value(el.attributes[k]))
                                           for k in sort!(collect(keys(el.attributes)))]) for el in e.elements]
            push!(sig, "glyph of entry $j ($(repr(string(_attr_value(e, :label)))))" => glyph)
        end
        block, T = leg, Legend
    end
    # (everything else it draws with: fonts, sizes, ticks, …)
    for k in sort!(collect(Makie.attribute_names(T)))
        k in _GUIDE_LAYOUT_ATTRS && continue
        kind === :colorbar && k in (:limits, :colorrange, :colormap, :scale, :lowclip, :highclip, :label) && continue
        raw = _attr_value(block, k)
        push!(sig, "`$k`" => (occursin("colormap", string(k)) ? _shown_colormap(raw) : _guide_value(k, raw)))
    end
    return sig
end

# A value as named in a message: a font in full (its file is what tells two fonts apart), anything else cut
_diff_text(v::_FontId) = repr(v)
_diff_text(v) = _short(repr(v), 100)

# Where two glyphs of a legend entry differ (lists of (element type, [attribute => value])): (what, value a, value b)
# naming the element and attribute, or `nothing` if they agree or aren't glyph lists
_is_glyph(g) = g isa AbstractVector && all(e -> e isa Tuple && length(e) == 2 && e[1] isa Symbol &&
                                               e[2] isa AbstractVector && all(x -> x isa Pair, e[2]), g)
function _glyph_difference(k, a, b)
    (_is_glyph(a) && _is_glyph(b)) || return nothing
    length(a) == length(b) || return ("$k: the number of elements", string(length(a)), string(length(b)))
    for (j, ((ta, pa), (tb, pb))) in enumerate(zip(a, b))
        ta === tb || return ("$k: element $j", string(ta), string(tb))
        for (attr, va) in pa
            i = findfirst(x -> first(x) == attr, pb)
            isnothing(i) && return ("$k: attribute `$attr` of its $ta", _diff_text(va), "(none)")
            _same_value(va, last(pb[i])) ||
                return ("$k: attribute `$attr` of its $ta", _diff_text(va), _diff_text(last(pb[i])))
        end
        for (attr, vb) in pb
            any(x -> first(x) == attr, pa) || return ("$k: attribute `$attr` of its $ta", "(none)", _diff_text(vb))
        end
    end
    return nothing
end

# The first property in which two signatures differ: (property, value a, value b), or `nothing`
function _first_difference(a, b)
    for (k, v) in a
        i = findfirst(x -> first(x) == k, b)
        isnothing(i) && return (k, _diff_text(v), "(none)")
        w = last(b[i])
        _same_value(v, w) && continue
        return something(_glyph_difference(k, v, w), (k, _diff_text(v), _diff_text(w)))
    end
    for (k, v) in b
        any(x -> first(x) == k, a) || return (k, "(none)", _diff_text(v))
    end
    return nothing
end

# Why the guide `g` can't be shared (empty: it can)
function _guide_problems(g::_FigureGuide, info)
    what = g.kind === :legend ? "legend" : "colourbar"
    probs = String[]
    for m in g.members
        i = info[m]
        n = length(g.kind === :legend ? i.legends : i.colorbars)
        if i.subplots > 1
            push!(probs, "guide \"$(g.id)\": panel \"$m\" is a comparison grid ($(i.subplots) subplots): its guides " *
                         "belong to its subplots and are not shared (remove it from the members, or export the panel " *
                         "without the comparison)")
        elseif i.categorical
            push!(probs, "guide \"$(g.id)\": panel \"$m\" shows categories: a categorical guide is not shared")
        elseif n != 1
            push!(probs, "guide \"$(g.id)\": panel \"$m\" has " * (n == 0 ? "no $what" : "$n $(what)s") * " (a member " *
                         "draws exactly one; " * (g.kind === :legend ? "turn its legend on in the studio" :
                         "use a plot style with a continuous colourbar") * " and export it again, or remove it from the members)")
        end
    end
    isempty(probs) || return probs
    ref = _guide_signature(g.kind, info[first(g.members)])
    for m in g.members[2:end]
        d = _first_difference(ref, _guide_signature(g.kind, info[m]))
        isnothing(d) && continue
        push!(probs, "guide \"$(g.id)\": the $(what)s of panels \"$(first(g.members))\" and \"$m\" disagree in " *
                     "$(d[1]): $(d[2]) vs $(d[3])")
    end
    return probs
end

"""
    _share_guides!(fig, spec, info, roff, coff) -> Vector{Tuple{_FigureGuide, Any}}

Checks every `[[guide]]` of `spec` against the drawn member panels (`info`: their `_panel_guides`) and throws one
error listing every problem before changing anything. Then, for each guide, hides the members' own guides (their
space in the panel layouts stays, or with `collapse` is given back: `_collapse_guide!`) and draws a copy of the first member's guide at the guide's place in `fig`'s page
grid (`roff`, `coff`: the row and column the panels moved by for a guide at the top or left). Returns the guides with
their drawn copies.
"""
function _share_guides!(fig, spec::_FigureSpec, info, roff::Int, coff::Int)
    out = Tuple{_FigureGuide, Any}[]
    isempty(spec.guides) && return out
    probs = reduce(vcat, [_guide_problems(g, info) for g in spec.guides])
    isempty(probs) ||
        error("figure $(basename(spec.path)): shared guides refused (nothing was written):\n  - " * join(probs, "\n  - ") *
              "\n  repair: make the members' guides agree in the studio (the same colour map, colour range or " *
              "color_range, labels, methods and styles) and export the panels again, or remove the [[guide]] (each " *
              "panel then keeps its own guide)")
    cells = [[(p.row + p.rowspan - 1, p.col + p.colspan - 1) for p in spec.panels];
             [(last(g.rows), last(g.cols)) for g in spec.guides if g.edge === :cell]]
    nrows, ncols = maximum(first, cells) + roff, maximum(last, cells) + coff
    for g in spec.guides
        rows, cols = (first(g.rows) + roff):(last(g.rows) + roff), (first(g.cols) + coff):(last(g.cols) + coff)
        pos = g.edge === :cell ? fig.layout[rows, cols] :
              g.edge === :right ? fig.layout[rows, ncols + 1] :
              g.edge === :left ? fig.layout[rows, 1] :
              g.edge === :top ? fig.layout[1, cols] : fig.layout[nrows + 1, cols]
        source = only(g.kind === :legend ? info[first(g.members)].legends : info[first(g.members)].colorbars)
        gap = 0.0                              # (the widest gap a collapsed member had between its plots and guide)
        for m in g.members
            own = only(g.kind === :legend ? info[m].legends : info[m].colorbars)
            own.blockscene.visible[] = false   # (not drawn; its place in the panel's layout stays ...)
            g.collapse && (gap = max(gap, _collapse_guide!(own)))   # (... unless the guide gives it back)
        end
        # (a collapsed guide's gap stays between the panels and the copy at the edge: no colourbar on a plot area)
        push!(out, (g, _clone_guide(pos, source, g.edge, g.edge === :cell ? 0.0 : gap)))
    end
    return out
end

# Gives the space of a hidden guide back to its panel (`[[guide]] collapse = true`): the guide is taken out of its
# panel's layout, and a row or column of that layout which held nothing else (a detached legend's row or column, a
# colourbar's column) is deleted with the gap beside it. A legend inside the plot area took no space: only taken out.
# The panel's plot areas then fill the space (they grow or move; nothing else of the panel changes). Returns the
# widest fixed gap removed with a row or column (units; 0 when none was removed), which the shared copy keeps.
function _collapse_guide!(block)
    GLB = Makie.GridLayoutBase
    gc = block.layoutobservables.gridcontent[]
    isnothing(gc) && return 0.0
    gl, span = gc.parent, gc.span
    GLB.remove_from_gridlayout!(gc)
    occupied(dim, i) = any(c -> i in (dim === :row ? c.span.rows : c.span.cols), gl.content)
    # (the gap `deleterow!`/`deletecol!` removes with the row or column: the one before it, after the first)
    gapsize(gaps, idx) = (x = gaps[idx == 1 ? 1 : idx - 1]; x isa GLB.Fixed ? Float64(x.x) : 0.0)
    gap = 0.0
    for r in reverse(span.rows)
        GLB.nrows(gl) > 1 && !occupied(:row, r) || continue
        gap = max(gap, gapsize(gl.addedrowgaps, r - GLB.rowoffset(gl)))
        GLB.deleterow!(gl, r)
    end
    for c in reverse(span.cols)
        GLB.ncols(gl) > 1 && !occupied(:col, c) || continue
        gap = max(gap, gapsize(gl.addedcolgaps, c - GLB.coloffset(gl)))
        GLB.deletecol!(gl, c)
    end
    return gap
end

# A copy of a legend or colourbar at `pos`, with all its attributes but the placing ones: at the right or left edge
# vertical, at the top or bottom horizontal, in a cell as the source. `gap` > 0 (units): kept free on the side towards
# the panels (the gap a collapsed member guide had to its plots)
function _clone_guide(pos, source, edge::Symbol, gap::Real = 0.0)
    T = source isa Legend ? Legend : Colorbar
    attrs = Dict{Symbol, Any}(k => _attr_value(source, k) for k in Makie.attribute_names(T) if !(k in _GUIDE_LAYOUT_ATTRS))
    if gap > 0 && edge !== :cell
        facing = Dict(:right => :left, :left => :right, :top => :bottom, :bottom => :top)[edge]
        attrs[:alignmode] = Makie.Mixed(; facing => Float64(gap))
    end
    side = edge in (:right, :left)
    if T === Colorbar
        attrs[:vertical] = edge === :cell ? _attr_value(source, :vertical) : side
        attrs[:flipaxis] = edge === :cell ? _attr_value(source, :flipaxis) : edge in (:right, :top)
        return Colorbar(pos; attrs...)
    end
    attrs[:orientation] = edge === :cell ? _attr_value(source, :orientation) : side ? :vertical : :horizontal
    attrs[:tellwidth] = edge === :cell || side
    attrs[:tellheight] = edge === :cell || !side
    return Legend(pos; entrygroups = copy(_attr_value(source, :entrygroups)), attrs...)
end

# The report's entry of a drawn shared guide (after the page's layout: where it landed)
# The box a legend or colourbar takes with its tick labels and label (its layout box and protrusions), in units of
# the page figure from the bottom left: [x, y, width, height]
function _guide_box(block)
    b = block.layoutobservables.computedbbox[]
    p = block.layoutobservables.protrusions[]
    return Float64[b.origin[1] - p.left, b.origin[2] - p.bottom, b.widths[1] + p.left + p.right,
                   b.widths[2] + p.bottom + p.top]
end

function _guide_report(spec::_FigureSpec, g::_FigureGuide, block, info)
    what = g.kind === :legend ? "legend" : "colorbar"
    box = _guide_box(block)
    span = g.edge === :cell ? "cell row $(first(g.rows))…$(last(g.rows)), col $(first(g.cols))…$(last(g.cols))" :
           g.edge in (:right, :left) ? "$(g.edge) edge, rows $(first(g.rows))…$(last(g.rows))" :
           "$(g.edge) edge, columns $(first(g.cols))…$(last(g.cols))"
    out = Dict{String, Any}(
        "id" => g.id, "kind" => what, "members" => g.members, "source" => first(g.members),
        "placement" => g.edge === :cell ? "cell" : string(g.edge),
        "rows" => (g.edge in (:top, :bottom) ? Int[] : [first(g.rows), last(g.rows)]),
        "cols" => (g.edge in (:right, :left) ? Int[] : [first(g.cols), last(g.cols)]),
        "removed" => ["$what of panel \"$m\" (hidden, $(g.collapse ? "its space in the panel given back" :
                                                                 "its space in the panel kept"))" for m in g.members],
        "box" => box,
        # (a collapsed guide has no place in its panel any more)
        "removed_boxes" => g.collapse ? Vector{Float64}[] :
                           [_guide_box(only(g.kind === :legend ? info[m].legends : info[m].colorbars)) for m in g.members],
        "operation" => "shared $what \"$(g.id)\" of panels $(join(repr.(g.members), ", ")), drawn from " *
                       "\"$(first(g.members))\" at the $span; the members' own $(what)s hidden " *
                       (g.collapse ? "(space given back)" : "(space kept)"))
    g.collapse && (out["collapse"] = true)
    return out
end
