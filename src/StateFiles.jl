# ==============================================================================
# --- State files: TOML next to CSV ---
# ==============================================================================
#
# The studio's state (exports, look presets, simulation presets) is a set of rows `Category, Scope, Parameter, Value`
# (ConfigIO.jl). A file holds them as a CSV table or as TOML; the extension decides (`.toml`, `.csv`). Both formats are
# read into the same `(parsed, raw)` dictionaries (`_read_state`), so everything after reading is shared and a TOML
# file loads exactly like the CSV it converts to.
#
# TOML layout (`version = 1`; docs page *File Operations*):
#   [meta]                       format = "pdestudio-state", version = 1
#   [metadata.General]           export information, blueprint (category Metadata; [metadata.Preset] in presets)
#   [provenance.git.<repo>]      Git rows; [provenance.julia.<scope>] Julia rows
#   [scene.<Plot|Layout|...>]    Scene rows      [ui.<scope>]          UI rows (one table per `manager.ui` scope)
#   [simulation.<scope>]         Simulation rows [object.<scope>]      Object rows
#   [config.<scope>]             Config rows (Dimensions, Resolution_Base, Resolution_Ref)
# A category the studio doesn't know is a top-level table of its own name (and warned about when loading).
#
# A TOML value means what the CSV cell the studio writes for it means: a value is turned into that cell's text (the
# literal `val2str`, for simulation parameters `param_literal`, writes for it) and then read like a CSV cell. Numbers,
# booleans, strings, arrays and tables are TOML's own. TOML has no symbols, tuples or `nothing`: a string is a Symbol
# where the option's default is one (`color_map = "viridis"`), an array a tuple where the default is a tuple; elsewhere
# the tagged forms `{ symbol = "abs" }` and `{ tuple = [1, 2] }` say so. Anything else TOML can't hold exactly (Float32,
# Rational, dictionaries with keys that aren't text, typed empty vectors, the objects of `Object` rows) is written as
# its literal, `{ julia = "1.5f0" }`, read with the same safe parser as a CSV cell. The writer checks every value: what
# it writes reads back as exactly the text the CSV holds, else it writes the literal.

"""
    DEFAULT_STATE_FORMAT

The format of *new* state files: exports (the state file next to a figure), look presets and simulation presets
written without a format of their own. `Ref(:toml)` (TOML, `.toml`) or `Ref(:csv)` (the CSV table of earlier
versions); set `PDEStudio.DEFAULT_STATE_FORMAT[] = :csv` (e.g. in `startup.jl`) to keep writing CSV. Both formats are
always read; a preset that exists as a file keeps the format of its file when it is saved again. See the docs page
*File Operations* and [`convert_state_file`](@ref).
"""
const DEFAULT_STATE_FORMAT = Ref(:toml)

const STATE_FORMATS = (:toml, :csv)
const _STATE_TOML_FORMAT = "pdestudio-state"
const _STATE_TOML_VERSION = 1
const _STATE_TOML_VERSIONS = (1,)

function _default_state_format()
    f = DEFAULT_STATE_FORMAT[]
    f in STATE_FORMATS ||
        throw(ArgumentError("PDEStudio.DEFAULT_STATE_FORMAT[] = $(repr(f)) is not one of $(join(repr.(STATE_FORMATS), ", "))"))
    return f
end

_state_ext(format::Symbol) = "." * string(format)
# The extensions of state files, the default format's first (a name without extension tries them in this order).
_state_exts() = (f = _default_state_format(); (_state_ext(f), _state_ext(f === :toml ? :csv : :toml)))

_is_toml_path(p::AbstractString) = endswith(lowercase(strip(p)), ".toml")
_is_figure_path(p::AbstractString) = endswith(lowercase(strip(p)), ".figure.toml")
# A path a state file can have: `.csv` or `.toml` (not a figure manifest, `.figure.toml`)
_is_state_path(p::AbstractString) = endswith(lowercase(strip(p)), ".csv") || (_is_toml_path(p) && !_is_figure_path(p))
_state_format_of(p::AbstractString) = _is_toml_path(p) ? :toml : :csv

# ------------------------------------------------------------------------------
# Categories, templates and the canonical order
# ------------------------------------------------------------------------------

const _TOML_CATEGORIES = ("Metadata" => ("metadata",), "Git" => ("provenance", "git"), "Julia" => ("provenance", "julia"),
                          "Scene" => ("scene",), "UI" => ("ui",), "Simulation" => ("simulation",),
                          "Object" => ("object",), "Config" => ("config",))
const _TOML_TABLE_OF = Dict(_TOML_CATEGORIES)
const _CATEGORY_OF_TABLE = Dict(first(last(p)) => first(p) for p in _TOML_CATEGORIES if length(last(p)) == 1)
const _CATEGORY_ORDER = Dict(first(p) => i for (i, p) in enumerate(_TOML_CATEGORIES))
const _SCOPE_ORDER = Dict("Metadata" => ("General", "Preset"),
                          "Scene" => ("Plot", "Layout", "Camera", "Labels", "Exploration", "Value_Labels"),
                          "Simulation" => ("Shared",), "Config" => ("Dimensions", "Resolution_Base", "Resolution_Ref"))

_toml_table_path(cat::AbstractString) = get(_TOML_TABLE_OF, cat, (cat,))

# The order of the rows in a written file: categories as listed above (others after them, by name), scopes as the CSV
# writer writes them (simulation: Shared, the methods, Config, Sweep), keys by name.
function _scope_rank(cat, scope)
    if cat == "Simulation"
        return scope == "Shared" ? (0, "") : scope == "Config" ? (2, "") : scope == "Sweep" ? (3, "") : (1, scope)
    end
    known = get(_SCOPE_ORDER, cat, ())
    i = findfirst(==(scope), known)
    return isnothing(i) ? (length(known) + 1, scope) : (i, "")
end
_entry_rank(e) = (get(_CATEGORY_ORDER, e[1], length(_TOML_CATEGORIES) + 1), e[1], _scope_rank(e[1], e[2])..., e[3])

# Rows as unique entries (cat, scope, param, text) in the canonical order; a later row of the same key replaces an
# earlier one (as when a CSV is read).
function _canonical_entries(entries)
    seen = Dict{NTuple{3, String}, String}()
    for (c, s, p, v) in entries
        seen[(String(c), String(s), String(p))] = String(v)
    end
    out = NTuple{4, String}[(k..., v) for (k, v) in seen]
    return sort!(out, by = _entry_rank)
end
_canonical_entries(rows::_CSVRows) = _canonical_entries(zip(rows.cats, rows.scopes, rows.params, rows.vals))

function _entries_to_rows(entries)
    rows = _CSVRows()
    for (c, s, p, v) in entries
        push!(rows.cats, c); push!(rows.scopes, s); push!(rows.params, p); push!(rows.vals, v)
    end
    return rows
end

# The type a TOML value takes where TOML can't say it: the default of the option (`MASTER_UI_DICT` for UI rows, the
# table below for the scene, structure, simulation and metadata rows), or `nothing` (strings stay text).
const _TOML_TEMPLATES = Dict{NTuple{3, String}, Any}(
    ("Scene", "Plot", "x_axis") => :none, ("Scene", "Plot", "y_axis") => :none, ("Scene", "Plot", "z_axis") => :none,
    ("Scene", "Plot", "u_axis") => :none,
    ("Scene", "Layout", "plot_style") => :none, ("Scene", "Layout", "compare_target") => :none,
    ("Scene", "Layout", "compare_link") => :none, ("Scene", "Layout", "legend_base") => :none,
    ("Scene", "Layout", "legend_add") => :none, ("Scene", "Layout", "line_target") => :none,
    ("Scene", "Exploration", "anim_target") => :none,
    ("Config", "Dimensions", "allowed_dims") => (:x,),
    ("Simulation", "Config", "methods") => Symbol[], ("Simulation", "Config", "defaults") => Symbol[],
    ("Metadata", "General", "statistics") => String[], ("Metadata", "General", "run_files") => String[],
    ("Metadata", "General", "code_outside_sources") => String[], ("Metadata", "General", "opened_files") => String[],
    ("Metadata", "General", "opened_labels") => String[],
)

# The MASTER_UI_DICT scope of a UI scope name, without the studio's state (old files' `x_axis` means the 1D variant;
# the types of the variants agree)
_static_ui_scope(s::Symbol) = haskey(STYLE_DEPENDENCIES, s) ? :plot_style : s === :z_axis ? :z_axis_3d :
                              s in (:x_axis, :y_axis) ? Symbol(s, "_1d") : s

function _toml_template(cat::AbstractString, scope::AbstractString, param::AbstractString)
    if cat == "UI"
        d = get(MASTER_UI_DICT, _static_ui_scope(Symbol(scope)), nothing)
        return isnothing(d) ? nothing : get(d, Symbol(param), nothing)
    end
    cat in ("Simulation", "Object") && param == "sim_func_name" && return :none
    return get(_TOML_TEMPLATES, (String(cat), String(scope), String(param)), nothing)
end

# ------------------------------------------------------------------------------
# Values: cell text <-> TOML value
# ------------------------------------------------------------------------------

# A literal (`{ julia = "…" }`): the cell text itself
struct _TOMLLiteral
    text::String
end

# The text of the CSV cell that holds the value `v` of the category `cat` (as the writers write it)
function _cell_literal(v, cat::AbstractString)
    if cat in ("Simulation", "Object")
        t = _csv_text(v)
        return isempty(t) ? "<empty>" : t
    end
    return val2str(v)
end

# The kind of a Julia value or of a TOML value, to find the matching element of a template
_shape(v) = v isa Union{AbstractString, Symbol} ? :text : v isa Union{Tuple, AbstractVector} ? :array :
            v isa Real ? :number : v isa AbstractDict ? :table : :other
function _toml_shape(x)
    if x isa AbstractDict && length(x) == 1
        k = only(keys(x))
        k == "symbol" && return :text
        k == "tuple" && return :array
        k == "julia" && return :other
    end
    return _shape(x)
end

# The template of the `i`-th element (of shape `shape`) of a value whose template is `template`: by position in a
# tuple, the first element of the same kind in a vector (`colors`: a tuple for `(:black, 0.8)`, a symbol for `:blue`)
function _elem_template(template, i::Int, shape::Symbol)
    if template isa Tuple
        isempty(template) && return nothing
        return template[min(i, length(template))]
    end
    template isa AbstractVector || return nothing
    for t in template
        _shape(t) === shape && return t
    end
    eltype(template) === Symbol && shape === :text && return :none
    return nothing
end

# The TOML value of a Julia value (`nothing`: TOML can't hold it; see `_toml_cell`)
function _toml_encode(v, template)
    v isa Union{Bool, Int64, Float64, String} && return v
    v isa Symbol && return template isa Symbol ? String(v) : Dict{String, Any}("symbol" => String(v))
    if v isa Tuple
        xs = Any[_toml_encode_elem(e, _elem_template(template, i, _shape(e))) for (i, e) in enumerate(v)]
        return template isa Tuple ? xs : Dict{String, Any}("tuple" => xs)
    end
    v isa Vector && return Any[_toml_encode_elem(e, _elem_template(template, i, _shape(e))) for (i, e) in enumerate(v)]
    if v isa AbstractDict && all(k -> k isa String, keys(v))
        return Dict{String, Any}(k => _toml_encode_elem(x, nothing) for (k, x) in v)
    end
    return nothing
end
_toml_encode_elem(e, template) = something(_toml_encode(e, template), Dict{String, Any}("julia" => val2str(e)))

# A literal inside an array or table is its value
_literal_value(d) = d isa _TOMLLiteral ? _parse_csv_value(d.text) : d

# The Julia value of a TOML value (with the template of its option; a literal at the top is `_TOMLLiteral`)
function _toml_decode(x, template)
    x isa Union{Bool, Int64, Float64} && return x
    x isa AbstractString && return template isa Symbol ? Symbol(x) : String(x)
    elems(xs, t) = Any[_literal_value(_toml_decode(e, _elem_template(t, i, _toml_shape(e)))) for (i, e) in enumerate(xs)]
    if x isa AbstractVector
        es = elems(x, template)
        template isa Tuple && return Tuple(es)
        return _narrow(es, template)
    end
    if x isa AbstractDict
        if length(x) == 1
            k, v = only(x)
            k == "symbol" && v isa AbstractString && return Symbol(v)
            k == "tuple" && v isa AbstractVector && return Tuple(elems(v, template isa Tuple ? template : nothing))
            k == "julia" && v isa AbstractString && return _TOMLLiteral(String(v))
        end
        return Dict{String, Any}(String(k) => _literal_value(_toml_decode(v, nothing)) for (k, v) in x)
    end
    throw(ArgumentError("a TOML value of type $(typeof(x)) (dates and times) has no meaning in a state file; " *
                        "write it as text"))
end

# The element type of a decoded array: the template's (empty arrays, `Symbol[]`), else the common type of the elements
function _narrow(es::Vector{Any}, template)
    T = template isa AbstractVector ? eltype(template) : Any
    isempty(es) && return Vector{T}()
    T !== Any && all(e -> e isa T, es) && return Vector{T}(es)
    return Vector{mapreduce(typeof, typejoin, es)}(es)
end

# The cell text of a TOML value at `(cat, scope, param)`
function _toml_cell_text(x, cat::AbstractString, scope::AbstractString, param::AbstractString)
    d = _toml_decode(x, _toml_template(cat, scope, param))
    return d isa _TOMLLiteral ? d.text : _cell_literal(d, cat)
end

"""
    _toml_cell(text, cat, scope, param)

The TOML value written for a CSV cell `text` at `(cat, scope, param)`: the value it holds in TOML's own terms (see the
top of this file), or the cell text as a string (text options like a label "1e3"), whichever reads back as exactly
`text`; otherwise the literal `{ julia = text }`. (The text as a string only where the loader takes the text: text
options, labels, metadata; elsewhere a string that reads as a vector would hide the vector.)
"""
function _toml_cell(text::AbstractString, cat::AbstractString, scope::AbstractString, param::AbstractString)
    template = _toml_template(cat, scope, param)
    candidates = Any[]
    try
        push!(candidates, _toml_encode(_parse_csv_value(text), template))
    catch
    end
    (template isa AbstractString || cat == "Metadata" || (cat == "Scene" && scope == "Labels")) &&
        push!(candidates, String(text))
    for c in candidates
        isnothing(c) && continue
        same = try
            _toml_cell_text(c, cat, scope, param) == text
        catch
            false
        end
        same && return c
    end
    return Dict{String, Any}("julia" => String(text))
end

# ------------------------------------------------------------------------------
# Writing TOML
# ------------------------------------------------------------------------------

function _toml_string(s::AbstractString)
    io = IOBuffer()
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\t'
            print(io, "\\t")
        elseif c == '\r'
            print(io, "\\r")
        elseif c < ' ' || c == '\x7f'
            print(io, "\\u", string(UInt32(c); base = 16, pad = 4))
        else
            print(io, c)
        end
    end
    print(io, '"')
    return String(take!(io))
end

_toml_key(k::AbstractString) = occursin(r"^[A-Za-z0-9_-]+$", k) ? String(k) : _toml_string(k)

function _toml_value_text(x)
    x isa Bool && return x ? "true" : "false"
    x isa Int64 && return string(x)
    if x isa Float64
        isnan(x) && return "nan"
        isinf(x) && return x > 0 ? "inf" : "-inf"
        return repr(x)
    end
    x isa AbstractString && return _toml_string(x)
    x isa AbstractVector && return "[" * join(map(_toml_value_text, x), ", ") * "]"
    if x isa AbstractDict
        isempty(x) && return "{}"
        return "{ " * join([_toml_key(k) * " = " * _toml_value_text(x[k]) for k in sort!(collect(keys(x)))], ", ") * " }"
    end
    throw(ArgumentError("no TOML value for $(typeof(x))"))
end

const _STATE_TOML_HEADER = """
# PDEStudio state file (TOML). Load it with set_sim_config!("<file>"), Load or a drop in the studio;
# convert_state_file converts it to CSV and back. Format: docs page "File Operations".
"""

# The text of a state TOML holding `entries` (canonical, see `_canonical_entries`)
function _state_toml_text(entries)
    io = IOBuffer()
    print(io, _STATE_TOML_HEADER)
    println(io, "\n[meta]")
    println(io, "format = ", _toml_string(_STATE_TOML_FORMAT))
    println(io, "version = ", _STATE_TOML_VERSION)
    current = nothing
    for (cat, scope, param, text) in entries
        header = (_toml_table_path(cat)..., scope)
        if header != current
            println(io, "\n[", join(map(_toml_key, header), "."), "]")
            current = header
        end
        println(io, _toml_key(param), " = ", _toml_value_text(_toml_cell(text, cat, scope, param)))
    end
    return String(take!(io))
end

# Writes rows as a state TOML. The text is read back before it is written: it must hold exactly the rows' texts.
function _write_toml_rows(path::AbstractString, rows::_CSVRows)
    entries = _canonical_entries(rows)
    for (cat, _, _, _) in entries
        reserved = cat in ("meta", "provenance") || haskey(_CATEGORY_OF_TABLE, cat)
        (haskey(_TOML_TABLE_OF, cat) || !reserved) ||
            throw(ArgumentError("the category $(repr(cat)) can't be written to a state TOML (a reserved table name)"))
    end
    text = _state_toml_text(entries)
    back = _toml_entries(TOML.parse(text), basename(path))
    if back != entries
        bad = first(setdiff(entries, back))
        error("writing $(basename(path)): the row $(join(bad[1:3], ", ")) = $(bad[4]) doesn't read back from TOML " *
              "(please report this); write a CSV instead (PDEStudio.DEFAULT_STATE_FORMAT[] = :csv)")
    end
    mkpath(dirname(abspath(path)))
    write(path, text)
    return path
end

# ------------------------------------------------------------------------------
# Reading TOML
# ------------------------------------------------------------------------------

function _parse_toml_file(path::AbstractString)
    isfile(path) || throw(ArgumentError("state file $(repr(path)) not found"))
    return try
        TOML.parsefile(path)
    catch e
        e isa TOML.ParserError || rethrow()
        throw(ArgumentError("$(basename(path)) is no valid TOML: " * sprint(showerror, e)))
    end
end

# Whether a parsed TOML is a figure manifest (`render_figure`): it has a [figure] table and no [meta]
_is_figure_toml(toml::AbstractDict) = haskey(toml, "figure") && !haskey(toml, "meta")

function _check_state_meta(toml::AbstractDict, name::AbstractString)
    _is_figure_toml(toml) &&
        throw(ArgumentError("$name is a figure manifest, not a state file of the studio: draw it with " *
                            "render_figure(\"$name\"); the studio loads state files (.toml with [meta] format = " *
                            "\"$_STATE_TOML_FORMAT\", or .csv)"))
    meta = get(toml, "meta", nothing)
    meta isa AbstractDict ||
        throw(ArgumentError("$name is no state file of the studio: it has no [meta] table with format = " *
                            "\"$_STATE_TOML_FORMAT\" and version = $_STATE_TOML_VERSION"))
    format = get(meta, "format", nothing)
    format == _STATE_TOML_FORMAT ||
        throw(ArgumentError("$name is no state file of the studio: [meta] format = $(repr(format)), not " *
                            "\"$_STATE_TOML_FORMAT\""))
    version = get(meta, "version", nothing)
    if !(version isa Integer && version in _STATE_TOML_VERSIONS)
        newer = version isa Integer && version > maximum(_STATE_TOML_VERSIONS)
        throw(ArgumentError("$name: [meta] version = $(repr(version)) is " *
                            (newer ? "newer than this PDEStudio reads (update PDEStudio)" : "not supported") *
                            " (supported: $(join(_STATE_TOML_VERSIONS, ", ")))"))
    end
    return nothing
end

# The entries (cat, scope, param, text) of a parsed state TOML, in the canonical order. Values outside a scope table
# are warned about and ignored (as unknown scopes are).
function _toml_entries(toml::AbstractDict, name::AbstractString)
    _check_state_meta(toml, name)
    entries = NTuple{4, String}[]
    function collect_category!(cat, table, where_)
        if !(table isa AbstractDict)
            @warn "$name: `$where_` is not a table of scopes ([$where_.<scope>]); ignored."
            return
        end
        for (scope, params) in table
            if !(params isa AbstractDict)
                @warn "$name: `$where_.$scope` is a value outside a scope table (values belong in [$where_.<scope>]); ignored."
                continue
            end
            for (param, x) in params
                text = try
                    _toml_cell_text(x, cat, scope, param)
                catch e
                    e isa InterruptException && rethrow()
                    throw(ArgumentError("$name: [$where_.$(_toml_key(scope))] $(_toml_key(param)): " *
                                        (e isa ArgumentError ? e.msg : sprint(showerror, e))))
                end
                push!(entries, (String(cat), String(scope), String(param), text))
            end
        end
    end
    for (top, table) in toml
        top == "meta" && continue
        if top == "provenance" && table isa AbstractDict
            for (sub, t) in table
                cat = sub == "git" ? "Git" : sub == "julia" ? "Julia" : "provenance.$sub"
                collect_category!(cat, t, "provenance.$sub")
            end
        else
            collect_category!(get(_CATEGORY_OF_TABLE, top, top), table, top)
        end
    end
    return _canonical_entries(entries)
end

_toml_entries(path::AbstractString) = _toml_entries(_parse_toml_file(path), basename(path))

# The entries of a studio CSV (keys stripped, values as `_read_csv` reads them), canonical
function _csv_entries(path::AbstractString)
    isfile(path) || throw(ArgumentError("state file $(repr(path)) not found"))
    entries, cols, text = NTuple{4, String}[], nothing, Ref{Union{Nothing, String}}(nothing)
    for row in CSV.Rows(path)
        isnothing(cols) && (cols = _csv_columns(row, path))
        cat, scope, param = (String(strip(String(coalesce(row[c], "")))) for c in cols[1:3])
        (isempty(cat) || isempty(param)) && continue
        push!(entries, (cat, scope, param, _csv_value_text(String(coalesce(row[cols[4]], "")), path, text)))
    end
    isnothing(cols) && throw(ArgumentError("$(basename(path)) is no studio CSV: it is empty"))
    return _canonical_entries(entries)
end

"""
    _state_entries(path) -> Vector{NTuple{4, String}}

The rows `(Category, Scope, Parameter, Value text)` of a state file, CSV or TOML (by extension), unique and in the
canonical order. The texts are the CSV cells' texts (for TOML: the cells the values stand for).
"""
_state_entries(path::AbstractString) = _is_toml_path(path) ? _toml_entries(path) : _csv_entries(path)

# (parsed, raw) of a state TOML, as `_read_csv` gives them for a CSV
function _read_state_toml(path::AbstractString)
    parsed = Dict{String, Dict{String, Dict{String, Any}}}()
    raw = Dict{String, Dict{String, Dict{String, String}}}()
    for (cat, scope, param, text) in _toml_entries(path)
        get!(Dict{String, Any}, get!(Dict{String, Dict{String, Any}}, parsed, cat), scope)[param] = _parse_csv_value(text)
        get!(Dict{String, String}, get!(Dict{String, Dict{String, String}}, raw, cat), scope)[param] = text
    end
    return parsed, raw
end

"""
    _read_state(path) -> (parsed, raw)

Reads a state file of the studio, a CSV or (`.toml`) a TOML file, into the nested dictionaries
`[Category][Scope][Parameter]` of the parsed values and of the cell texts (see `_read_csv`). A figure manifest, a TOML
file without `[meta] format = "pdestudio-state"`, or one of a newer version is an `ArgumentError`.
"""
_read_state(path::AbstractString) = _is_toml_path(path) ? _read_state_toml(path) : _read_csv(path)

# Whether `path` is a state file: a studio CSV (its header) or a TOML file with the state's [meta] format
function _is_state_file(path::AbstractString)
    isfile(path) || return false
    _is_toml_path(path) || return endswith(lowercase(path), ".csv") && _is_studio_csv(path)
    toml = try
        TOML.parsefile(path)
    catch
        return false
    end
    meta = get(toml, "meta", nothing)
    return meta isa AbstractDict && get(meta, "format", nothing) == _STATE_TOML_FORMAT
end

# Whether `path` is a figure manifest (by its name, or a TOML file with [figure] and without [meta])
function _is_figure_manifest(path::AbstractString)
    _is_figure_path(path) && return true
    (_is_toml_path(path) && isfile(path)) || return false
    toml = try
        TOML.parsefile(path)
    catch
        return false
    end
    return _is_figure_toml(toml)
end

# ------------------------------------------------------------------------------
# Converting
# ------------------------------------------------------------------------------

"""
    convert_state_file(src; dest = nothing, force = false) -> String

Converts a state file of the studio (an export, a look or simulation preset) between CSV and TOML: `src` ending in
`.csv` becomes TOML, `.toml` becomes CSV. `dest` is the new file's path (default: `src` with the other extension); its
extension chooses the format. An existing `dest` is only replaced with `force = true`. Returns `dest`.

The conversion is lossless: the new file holds the same rows (`Category, Scope, Parameter, Value`) with the same
values, so it loads exactly like `src` (the rows are written in a fixed order: a CSV the studio wrote gets its rows
sorted, a converted file converts back to the same bytes). Nothing else is touched: an export's blueprint folder
(its code) stays where it is, and it must be next to the new file for that to load (a warning says so if `dest` is in
another folder).

```julia
convert_state_file("figures/profile.csv")                      # figures/profile.toml
convert_state_file("figures/profile.toml"; dest = "old.csv")   # back to CSV
```
"""
function convert_state_file(src::AbstractString; dest::Union{Nothing, AbstractString} = nothing, force::Bool = false)
    _is_state_path(src) ||
        throw(ArgumentError("convert_state_file: $(repr(src)) is no state file (.csv or .toml; a figure manifest " *
                            "points to state files and isn't converted)"))
    isfile(src) || throw(ArgumentError("convert_state_file: $(repr(src)) not found"))
    target = something(dest, first(splitext(src)) * (_is_toml_path(src) ? ".csv" : ".toml"))
    _is_state_path(target) ||
        throw(ArgumentError("convert_state_file: dest = $(repr(target)) must end in .csv or .toml"))
    abspath(target) == abspath(src) && throw(ArgumentError("convert_state_file: dest is the source file"))
    (isfile(target) && !force) &&
        throw(ArgumentError("convert_state_file: $(repr(target)) exists; pass force = true to replace it"))
    entries = _state_entries(src)
    _write_rows(target, _entries_to_rows(entries))
    bp = findfirst(e -> e[1] == "Metadata" && e[2] == "General" && e[3] == "blueprint", entries)
    if !isnothing(bp) && dirname(abspath(target)) != dirname(abspath(src))
        @warn "convert_state_file: $(basename(src)) names the blueprint folder $(entries[bp][4]) next to it; copy " *
              "that folder next to $(basename(target)) for it to load."
    end
    return String(target)
end
