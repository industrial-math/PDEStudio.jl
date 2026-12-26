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
#   [types.<table>.<scope>]      the Julia types TOML can't say, under the values' keys (`cfl = "Float32"`)
#
# Values (the four rules of the docs page *File Operations*, "Values"): TOML's own value; another Julia type where
# `[types]` or the option's default (`_toml_template`) declares one; text rows as strings; else `{ julia = "<literal>" }`.
# The writer adds a `[types]` entry only where the default and TOML's own type don't give the value back, and checks
# the text it writes (`_rows_not_read_back`). A CSV cell that isn't the studio's canonical text (`1e3`) is its value.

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

# Whether a parsed TOML is a state file of the studio ([meta] format = "pdestudio-state")
_is_state_toml(toml::AbstractDict) = (m = get(toml, "meta", nothing); m isa AbstractDict && get(m, "format", nothing) == _STATE_TOML_FORMAT)

"""
    _state_write_problem(path; replace = true) -> Union{Nothing, String}

Why a state file can't be written at `path`, or `nothing`: a name ending in `.figure.toml` (reserved for figure
manifests), a folder, a link or another file that isn't a regular file (never replaced, also not with `force`), an
existing file when `replace` is false, or an existing TOML file that isn't a state file of the studio (a figure manifest,
`Project.toml`: not overwritten). Every state writer checks it before it writes anything.
"""
function _state_write_problem(path::AbstractString; replace::Bool = true)
    _is_figure_path(path) &&
        return "$(repr(path)): a name ending in .figure.toml is a figure manifest's (render_figure), not a state " *
               "file's; choose another name"
    islink(path) && return "$(repr(path)) is a symbolic link; a state file never replaces one"
    (ispath(path) && !isfile(path)) &&
        return "$(repr(path)) is a folder or another file that isn't a regular file; a state file never replaces one"
    isfile(path) || return nothing
    replace || return "$(repr(path)) exists; pass force = true to replace it"
    if _is_toml_path(path)
        toml = try
            TOML.parsefile(path)
        catch
            nothing
        end
        (toml isa AbstractDict && _is_state_toml(toml)) ||
            return "$(repr(path)) exists and is no state file of the studio (a TOML file without [meta] format = " *
                   "\"$_STATE_TOML_FORMAT\"" * (toml isa AbstractDict && _is_figure_toml(toml) ? ": a figure manifest" : "") *
                   "); it isn't overwritten: remove it or choose another name"
    end
    return nothing
end

# Puts the finished file `written` in place of `target` (both in one folder): a rename, which replaces a regular file
# only (`force`) and never deletes a folder or a link; without `force` an existing `target` is never replaced, also one
# that appeared while `written` was written (a hard link fails then).
function _publish_state_file!(written::AbstractString, target::AbstractString; force::Bool)
    problem = _state_write_problem(target; replace = force)
    isnothing(problem) || throw(ArgumentError(problem))
    if force
        Base.Filesystem.rename(written, target)
        return target
    end
    linked = try
        hardlink(written, target)
        true
    catch e
        (e isa Base.IOError && e.code == Base.UV_EEXIST) &&
            throw(ArgumentError("$(repr(target)) exists; pass force = true to replace it"))
        false   # (a file system without hard links: checked just before the rename)
    end
    if linked
        rm(written)
    else
        ispath(target) && throw(ArgumentError("$(repr(target)) exists; pass force = true to replace it"))
        Base.Filesystem.rename(written, target)
    end
    return target
end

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

# Entries (cat, scope, param, …) unique by key in the canonical order; a later entry of the same key replaces an earlier
# one (as when a CSV is read)
function _unique_entries(entries::Vector{T}) where {T}
    seen = Dict{NTuple{3, String}, T}()
    foreach(e -> seen[(e[1], e[2], e[3])] = e, entries)
    return sort!(collect(values(seen)), by = _entry_rank)
end
# Rows as unique entries (cat, scope, param, text) in the canonical order
_canonical_entries(entries) = _unique_entries(NTuple{4, String}[(String(c), String(s), String(p), String(v))
                                                                for (c, s, p, v) in entries])
_canonical_entries(rows::_CSVRows) = _canonical_entries(zip(rows.cats, rows.scopes, rows.params, rows.vals))

_entries_to_rows(entries) = _CSVRows((String[e[i] for e in entries] for i in 1:4)...)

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
    cat == "Scene" && scope == "Value_Labels" && return Dict{Any, String}()   # (value => name of a swept value)
    return get(_TOML_TEMPLATES, (String(cat), String(scope), String(param)), nothing)
end

# ------------------------------------------------------------------------------
# Values: Julia value <-> TOML value
# ------------------------------------------------------------------------------

# Whether a row is text, which the loader takes as text: labels, text options (a String default), metadata (but the
# lists above) and objects. A text row is a TOML string; `parsed` and `raw` are those of the CSV cell the studio writes.
function _is_text_row(cat::AbstractString, scope::AbstractString, template)
    cat == "Object" && return true
    cat == "Scene" && return scope == "Labels"
    cat == "UI" && return template isa AbstractString
    return cat == "Metadata" && isnothing(template)
end

# The text a text row's cell stands for (as `_raw_value` reads it; an object's literal as it is), and back the cell the
# studio writes for it (`add_row!`, `_add_param_row!`)
_cell_string(cell::AbstractString, cat) = cell == "<empty>" ? "" : cat == "Object" ? String(cell) : _unquoted_text(String(cell))
_string_cell(s::AbstractString, cat) = isempty(s) ? "<empty>" : cat == "Object" ? String(s) : val2str(String(s))

# The text of the CSV cell that holds the value `v` of the category `cat` (as the writers write it)
_cell_literal(v, cat::AbstractString) =
    cat in ("Simulation", "Object") ? (t = _csv_text(v); isempty(t) ? "<empty>" : t) : val2str(v)

# The same value with the same type, recursively: also the types of the elements, keys and fields (`isequal(1, 1.0)` is
# true; `Any[0xff]` and `Any[255]`, `-0.0` and `0.0` differ)
function _same_typed(a, b)
    typeof(a) === typeof(b) || return false
    if a isa AbstractDict
        length(a) == length(b) || return false
        for (k, v) in a
            kb = getkey(b, k, _NO_VALUE)
            (kb !== _NO_VALUE && _same_typed(k, kb) && _same_typed(v, b[kb])) || return false
        end
        return true
    elseif a isa Union{Tuple, NamedTuple, AbstractArray}
        (a isa AbstractArray ? size(a) == size(b) : length(a) == length(b)) || return false
        return all(((x, y),) -> _same_typed(x, y), zip(a, b))
    elseif a isa Pair
        return _same_typed(first(a), first(b)) && _same_typed(last(a), last(b))
    elseif a isa Union{Number, AbstractString, Symbol, Nothing, Missing, Type}
        return isequal(a, b)
    end
    return isequal(a, b) || _csv_text(a) == _csv_text(b)
end

# A text row of a state TOML whose text no CSV cell of the studio stands for (a text with quotes around `<empty>`): the
# text itself for the code that takes text (`_raw_value`), the cell for a CSV
struct _DecodedText
    text::String
    cell::String
end
_raw_cell(r::AbstractString) = String(r)
_raw_cell(r::_DecodedText) = r.cell

_toml_literal(cell::AbstractString) = Dict{String, Any}("julia" => String(cell))
_is_toml_literal(x) = x isa AbstractDict && length(x) == 1 && haskey(x, "julia")
# The one-key table a reader takes for a literal (`{ julia = … }`): a dictionary of that shape is written as the literal
# of the whole value. (`{ symbol = … }` and `{ tuple = … }`, a development version's tags, are read as dictionaries
# where a type is declared, which the writer does for them.)
_is_reserved_table(d) = d isa AbstractDict && length(d) == 1 && string(first(keys(d))) == "julia"

# The type a `[types]` entry names: a type name as `val2str` writes it, read with `str2val`'s allowlist (nothing runs);
# `nothing` for any other text
function _parse_type(name::AbstractString)
    T = try
        _parse_csv_value(name)
    catch
        nothing
    end
    return T isa Type ? T : nothing
end

# The kind of a value, Julia's or TOML's, to find the matching element of a template
_shape(v) = v isa Union{AbstractString, Symbol} ? :text : v isa Union{Tuple, AbstractVector} ? :array :
            v isa Real ? :number : v isa AbstractDict ? :table : :other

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

# The TOML value of `v`, or `nothing` where TOML has no form for it: Bool, Int64, Float64, String as they are, integers
# in Int64's range, Float32/Float16 as their shortest decimal (narrowed, the same number), a Symbol as its name, tuples
# and vectors as arrays, dictionaries with text keys as tables, others as arrays of `[key, value]` pairs
function _native(v)
    v isa Union{Bool, Int64, Float64, String} && return v
    v isa Integer && return typemin(Int64) <= v <= typemax(Int64) ? Int64(v) : nothing
    v isa Union{Float32, Float16} && return parse(Float64, string(v))
    v isa Symbol && return String(v)
    if v isa Union{Tuple, Vector}
        xs = Any[_native(e) for e in v]
        return any(isnothing, xs) ? nothing : xs
    end
    (v isa AbstractDict && !_is_reserved_table(v)) || return nothing
    if all(k -> k isa Union{String, Symbol}, keys(v))
        d = Dict{String, Any}(String(k) => _native(x) for (k, x) in v)
        return (length(d) < length(v) || any(isnothing, values(d))) ? nothing : d
    end
    pairs = Any[Any[_native(k), _native(x)] for (k, x) in sort!(collect(v), by = p -> _csv_text(first(p)))]
    return any(p -> any(isnothing, p), pairs) ? nothing : pairs
end

_toml_error(msg) = throw(ArgumentError(msg))

# TOML's own value (no type declared, no default): an integer is an Int64 (Julia's TOML reads hex integers as unsigned
# ones and the limits of Int64 as Int128), an array a vector of its elements' common type, a table a Dict{String, Any}
function _from_toml(x, ::Nothing)
    x isa Union{Bool, Int64, Float64} && return x
    x isa AbstractString && return String(x)
    if x isa Integer
        typemin(Int64) <= x <= typemax(Int64) && return Int64(x)
        _toml_error("the integer $x doesn't fit an Int64 (Julia's TOML reads it as $(typeof(x))); write it as " *
                    "{ julia = \"$x\" }")
    end
    x isa AbstractVector && return _narrow(Any[_from_toml(e, nothing) for e in x], nothing)
    if x isa AbstractDict
        # (`{ symbol = "a" }`, `{ tuple = [1, 2] }`: tags of a development version of the format, not read any more)
        length(x) == 1 && first(keys(x)) in ("symbol", "tuple") &&
            _toml_error("{ $(first(keys(x))) = … } is a form of a development version of this format: re-export the " *
                        "file, or convert it to CSV with that version")
        return Dict{String, Any}(String(k) => _from_toml(e, nothing) for (k, e) in x)
    end
    _toml_error("a TOML value of type $(typeof(x)) (dates and times) has no meaning in a state file; write it as text")
end

# The value with the option's default as template: a string is a Symbol where the default is one, an array a tuple
# where it is a tuple, the elements as the default's elements (`_elem_template`); else TOML's own value
function _from_toml(x, template)
    x isa AbstractString && template isa Symbol && return Symbol(x)
    if x isa AbstractVector && template isa Union{Tuple, AbstractVector}
        es = Any[_from_toml(e, _elem_template(template, i, _shape(e))) for (i, e) in enumerate(x)]
        return template isa Tuple ? Tuple(es) : _narrow(es, template)
    end
    if template isa AbstractDict && (x isa AbstractDict || (x isa AbstractVector && !(keytype(template) <: Union{String, Symbol})))
        return _from_toml(x, typeof(template))
    end
    return _from_toml(x, nothing)
end

# The value as the declared type `T`, element-wise (`Dict{Symbol, Int64}` from a table, `Dict{Int64, String}` from
# `[key, value]` pairs, `Any`: TOML's own). A float is rounded to a narrower float type (`Float32(0.1)`), an integer is
# taken for a float type, a float for an integer type only if whole; anything else that doesn't fit is an error.
function _from_toml(x, T::Type)
    T === Any && return _from_toml(x, nothing)
    bad() = _toml_error("$(x isa Union{Bool, Int64, Float64, AbstractString} ? _toml_value_text(x) : repr(x)) " *
                        "doesn't fit the type $T")
    number = x isa Real && !(x isa Bool)
    if T === Bool
        x isa Bool || bad()
        return x
    elseif T <: Integer && isconcretetype(T)
        (number && (x isa Integer || isinteger(x))) || bad()
        return try
            T(x)
        catch
            bad()
        end
    elseif T <: AbstractFloat && isconcretetype(T)
        number || bad()
        return T(x)
    elseif T === String || T === Symbol
        x isa AbstractString || bad()
        return T(x)
    elseif T <: Tuple && isconcretetype(T)
        (x isa AbstractVector && length(x) == fieldcount(T)) || bad()
        return Tuple(_from_toml(e, fieldtype(T, i)) for (i, e) in enumerate(x))::T
    elseif T <: Vector && isconcretetype(T)
        x isa AbstractVector || bad()
        return eltype(T)[_from_toml(e, eltype(T)) for e in x]
    elseif T <: Dict && isconcretetype(T)
        K, V = keytype(T), valtype(T)
        if x isa AbstractDict
            K in (String, Symbol, Any) || bad()
            return T((K === Symbol ? Symbol(k) : String(k)) => _from_toml(e, V) for (k, e) in x)
        end
        (x isa AbstractVector && all(p -> p isa AbstractVector && length(p) == 2, x)) || bad()
        d = T()
        for p in x
            k = _from_toml(p[1], K)
            if haskey(d, k)
                first_ = _csv_text(getkey(d, k, k))
                _toml_error("the key $(_csv_text(k)) appears twice in the [key, value] pairs" *
                            (first_ == _csv_text(k) ? "" : " (as $first_ and $(_csv_text(k)))") *
                            "; a dictionary holds each key once")
            end
            d[k] = _from_toml(p[2], V)
        end
        return d
    end
    _toml_error("the type $T has no TOML form; write the value as { julia = \"<literal>\" }")
end

# The element type of a decoded array: the template's (empty arrays, `Symbol[]`, `Vector{Any}`), else the common type
# of the elements
function _narrow(es::Vector{Any}, template)
    T = template isa AbstractVector ? eltype(template) : Any
    (template isa AbstractVector && (T === Any || all(e -> e isa T, es))) && return Vector{T}(es)
    return isempty(es) ? es : Vector{mapreduce(typeof, typejoin, es)}(es)
end

# Whether `x` decodes to `v` (with type) by the template or type `t`
_decodes_to(x, t, v) = try
    _same_typed(_from_toml(x, t), v)
catch
    false
end

# `(x, type name or nothing)` written for the value `v` of an option with the default `template`: its native form, with
# its type (a `[types]` entry) where neither the default nor TOML's own type gives `v` back; `nothing`: the literal
function _to_toml(v, template)
    x = _native(v)
    isnothing(x) && return nothing
    _decodes_to(x, template, v) && return (x, nothing)
    T = typeof(v)
    name = string(T)
    (_parse_type(name) === T && _decodes_to(x, T, v)) && return (x, name)
    return nothing
end

# The literal of `v` that reads back as `v` with its types (`_same_typed`), or `nothing`: the cell, else `repr(v)`
function _exact_literal(v, cell::AbstractString)
    for lit in (String(cell), repr(v))
        back = try
            _parse_csv_value(lit)
        catch
            continue
        end
        _same_typed(back, v) && return lit
    end
    return nothing
end

# What a row (its cell text and, if known, its value; see `_CSVRows`) is written as: `(x, type name or nothing, kind,
# expected)`, the kind `:text` (a text row: its string, expected back), `:value` (the value, expected back with its type)
# or `:literal` (`{ julia = literal }`, the literal expected back as the cell). A known value is written where its cell
# doesn't give it back (`0.1f0` as `0.1`): natively with its type, else as a literal that keeps it; the fifth element
# says whether the known value is kept.
function _row_to_toml(cat::AbstractString, scope::AbstractString, param::AbstractString, cell::AbstractString,
                      value = _NO_VALUE)
    template = _toml_template(cat, scope, param)
    if _is_text_row(cat, scope, template)
        text = value isa AbstractString ? String(value) : _cell_string(cell, cat)
        return (text, nothing, :text, text, true)
    end
    v = try
        _parse_csv_value(cell)
    catch
        _NO_VALUE
    end
    kept = value === _NO_VALUE || (v !== _NO_VALUE && _same_typed(v, value))
    if !kept
        form = _to_toml(value, template)
        isnothing(form) || return (form..., :value, value, true)
        lit = _exact_literal(value, cell)
        isnothing(lit) || return (_toml_literal(lit), nothing, :literal, lit, true)
    end
    v === _NO_VALUE && return (_toml_literal(cell), nothing, :literal, String(cell), kept)
    form = _to_toml(v, template)
    isnothing(form) && return (_toml_literal(cell), nothing, :literal, String(cell), kept)
    return (form..., :value, v, kept)
end

# `(parsed, cell)` of the TOML value `x` of a row, read with the declared type `T` (`nothing`: none): the value and the
# CSV cell that holds it, as `_read_csv` gives them for that cell
# The raw entry of a text row is its cell, or `_DecodedText` where the cell doesn't stand for the text (`"<empty>"` with
# its quotes). An option whose default is a Bool takes true or false only (also a declared type or a literal can't
# change that; numeric options keep TOML's own numbers, e.g. a fractional frame rate).
function _toml_to_row(x, cat::AbstractString, scope::AbstractString, param::AbstractString, T)
    template = _toml_template(cat, scope, param)
    function checked(v)
        (template isa Bool && !(v isa Bool)) &&
            _toml_error("the option takes true or false (Bool), not $(_csv_text(v)) ($(typeof(v)))")
        return v
    end
    if _is_toml_literal(x)
        t = x["julia"]
        t isa AbstractString || _toml_error("{ julia = … } holds a literal as a string, e.g. { julia = \"1//2\" }")
        isnothing(T) || _toml_error("a literal { julia = … } names its own type; remove its [types] entry")
        return (checked(_parse_csv_value(t)), String(t))
    end
    if _is_text_row(cat, scope, template)
        isnothing(T) || _toml_error("this row is text; remove its [types] entry")
        v = _from_toml(x, nothing)   # (a number is taken as its text; dates are an error)
        v isa Union{String, Real} || _toml_error("this row is text: write it as a string")
        text = v isa String ? v : val2str(v)
        cell = _string_cell(text, cat)
        return (_parse_csv_value(cell), _cell_string(cell, cat) == text ? cell : _DecodedText(text, cell))
    end
    v = checked(isnothing(T) ? _from_toml(x, template) : _from_toml(x, T))
    return (v, _cell_literal(v, cat))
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

# The text of a state TOML holding `entries` (canonical, see `_canonical_entries`) as `forms` (`_row_to_toml`): the
# values, then the `[types]` tables in the same order
function _state_toml_text(entries, forms)
    io = IOBuffer()
    print(io, _STATE_TOML_HEADER)
    println(io, "\n[meta]")
    println(io, "format = ", _toml_string(_STATE_TOML_FORMAT))
    println(io, "version = ", _STATE_TOML_VERSION)
    for types in (false, true)
        current = nothing
        for ((cat, scope, param), (x, type)) in zip(entries, forms)
            types && isnothing(type) && continue
            header = ((types ? ("types",) : ())..., _toml_table_path(cat)..., scope)
            if header != current
                println(io, "\n[", join(map(_toml_key, header), "."), "]")
                current = header
            end
            println(io, _toml_key(param), " = ", _toml_value_text(types ? type : x))
        end
    end
    return String(take!(io))
end

# The text a text row's raw entry stands for (`_DecodedText`: its text)
_raw_text(r, cat) = r isa _DecodedText ? r.text : _cell_string(r, cat)

# The rows whose value doesn't read back from `text` (a text row: its text, a value: the value with its type, a
# literal: its literal as the cell)
function _rows_not_read_back(text, entries, forms, name)
    back = Dict((e[1], e[2], e[3]) => (e[4], e[5]) for e in _toml_values(TOML.parse(text), name))
    return filter(eachindex(entries)) do i
        (cat, scope, param), (_, _, kind, expected) = entries[i], forms[i]
        got = get(back, (cat, scope, param), nothing)
        isnothing(got) && return true
        kind === :text && return _raw_text(got[2], cat) != expected
        kind === :value && return !_same_typed(got[1], expected)
        return _raw_cell(got[2]) != expected
    end
end

# Writes rows as a state TOML. The text is read back before it is written: every row must read back (`_rows_not_read_
# back`); a value that doesn't is written as its literal, which reads back as its cell. `strict`: a row whose known
# value (`_CSVRows`) TOML can't keep is an error (nothing is written).
function _write_toml_rows(path::AbstractString, rows::_CSVRows; strict::Bool = false)
    entries = _unique_entries([(rows.cats[i], rows.scopes[i], rows.params[i], rows.vals[i], _row_value(rows, i))
                               for i in eachindex(rows.cats)])
    for (cat, _, _, _) in entries
        reserved = cat in ("meta", "provenance", "types") || haskey(_CATEGORY_OF_TABLE, cat)
        (haskey(_TOML_TABLE_OF, cat) || !reserved) ||
            throw(ArgumentError("the category $(repr(cat)) can't be written to a state TOML (a reserved table name)"))
    end
    forms = Any[_row_to_toml(e...) for e in entries]
    if strict
        i = findfirst(f -> !f[5], forms)
        isnothing(i) || error("writing $(basename(path)): the value of the row $(join(entries[i][1:3], ", ")) " *
                              "($(typeof(entries[i][5]))) can't be kept: its text $(entries[i][4]) reads back as " *
                              "another value or type; nothing was written")
    end
    text = _state_toml_text(entries, forms)
    bad = _rows_not_read_back(text, entries, forms, basename(path))
    if !isempty(bad)
        if strict   # (the literal is the cell: a known value it doesn't give back would be lost)
            gives(cell, v) = try
                _same_typed(_parse_csv_value(cell), v)
            catch
                false
            end
            i = findfirst(i -> entries[i][5] !== _NO_VALUE && !gives(entries[i][4], entries[i][5]), bad)
            isnothing(i) || error("writing $(basename(path)): the value of the row $(join(entries[bad[i]][1:3], ", ")) " *
                                  "can't be kept in TOML; nothing was written")
        end
        foreach(i -> forms[i] = (_toml_literal(entries[i][4]), nothing, :literal, entries[i][4], forms[i][5]), bad)
        text = _state_toml_text(entries, forms)
        bad = _rows_not_read_back(text, entries, forms, basename(path))
        if !isempty(bad)
            e = entries[first(bad)]
            error("writing $(basename(path)): the row $(join(e[1:3], ", ")) = $(e[4]) doesn't read back from TOML " *
                  "(please report this); write a CSV instead (PDEStudio.DEFAULT_STATE_FORMAT[] = :csv)")
        end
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
    integer = version isa Integer && !(version isa Bool)   # (`true == 1`)
    if !(integer && version in _STATE_TOML_VERSIONS)
        newer = integer && version > maximum(_STATE_TOML_VERSIONS)
        throw(ArgumentError("$name: [meta] version = $(repr(version)) is " *
                            (newer ? "newer than this PDEStudio reads (update PDEStudio)" : "not supported") *
                            " (supported: $(join(_STATE_TOML_VERSIONS, ", ")))"))
    end
    return nothing
end

# The rows of a parsed state TOML as `(cat, scope, param, parsed, cell)`, in the canonical order: the value of each
# (by its `[types]` entry, else the default, else TOML's own type) and the CSV cell that holds it. Values outside a
# scope table are warned about and ignored (as unknown scopes are); a `[types]` entry without a value is an error.
function _toml_values(toml::AbstractDict, name::AbstractString)
    _check_state_meta(toml, name)
    types = get(toml, "types", Dict{String, Any}())
    types isa AbstractDict || throw(ArgumentError("$name: `types` must be a table ([types.<table>.<scope>])"))
    used = Set{Vector{String}}()
    rows = Tuple{String, String, String, Any, Any}[]
    origin = Dict{NTuple{3, String}, String}()   # (the table and key of each row, for duplicates)
    function types_of(path)
        t = types
        for k in path
            t = get(t, k, nothing)
            t isa AbstractDict || return nothing
        end
        return t
    end
    function collect_category!(cat, table, path)
        where_ = join(path, ".")
        if !(table isa AbstractDict)
            @warn "$name: `$where_` is not a table of scopes ([$where_.<scope>]); ignored."
            return
        end
        for (scope, params) in table
            if !(params isa AbstractDict)
                @warn "$name: `$where_.$scope` is a value outside a scope table (values belong in [$where_.<scope>]); ignored."
                continue
            end
            declared = types_of([path; scope])
            for (param, x) in params
                tname = isnothing(declared) ? nothing : get(declared, param, nothing)
                v, cell = try
                    T = nothing
                    if !isnothing(tname)
                        push!(used, [path; scope; param])
                        tname isa AbstractString ||
                            _toml_error("its [types] entry must be a type name in quotes, e.g. \"Float32\"")
                        T = _parse_type(tname)
                        isnothing(T) && _toml_error("its [types] entry $(repr(tname)) is no type name this reads " *
                                                    "(e.g. \"Float32\", \"Symbol\", \"Vector{Symbol}\", " *
                                                    "\"Tuple{Int64, Float64}\")")
                    end
                    _toml_to_row(x, cat, scope, param, T)
                catch e
                    e isa InterruptException && rethrow()
                    throw(ArgumentError("$name: [$where_.$(_toml_key(scope))] $(_toml_key(param)): " *
                                        (e isa ArgumentError ? e.msg : sprint(showerror, e))))
                end
                triple = (String(cat), String(scope), String(param))
                here = "[$where_.$(_toml_key(scope))] $(_toml_key(param))"
                haskey(origin, triple) &&
                    throw(ArgumentError("$name: $(origin[triple]) and $here are the same row ($(join(triple, ", "))) " *
                                        "spelled differently; keep one of them"))
                origin[triple] = here
                push!(rows, (triple..., v, cell))
            end
        end
    end
    for (top, table) in toml
        top in ("meta", "types") && continue
        if top == "provenance" && table isa AbstractDict
            for (sub, t) in table
                cat = sub == "git" ? "Git" : sub == "julia" ? "Julia" : "provenance.$sub"
                collect_category!(cat, t, ["provenance", sub])
            end
        else
            collect_category!(get(_CATEGORY_OF_TABLE, top, top), table, [top])
        end
    end
    # every [types] entry names a value: tables down to the scope ([types.<table>.<scope>], [types.provenance.git.
    # <scope>]), a type name at each key
    function check_types(t, path)
        for k in sort!(collect(keys(t)))
            p = [path; k]
            depth = first(p) == "provenance" ? 4 : 3   # (the length of the path of a key)
            where_ = "[types.$(join(map(_toml_key, path), "."))] $(_toml_key(k))"
            if length(p) < depth
                t[k] isa AbstractDict ||
                    throw(ArgumentError("$name: " * (isempty(path) ? "types.$(_toml_key(k))" : where_) * " must be a " *
                                        "table: type names are keys of [types.<table>.<scope>] (e.g. [types." *
                                        "simulation.Shared] cfl = \"Float32\")"))
                check_types(t[k], p)
                continue
            end
            t[k] isa AbstractDict &&
                throw(ArgumentError("$name: $where_ must be a type name in quotes, e.g. \"Float32\", not a table"))
            p in used && continue
            throw(ArgumentError("$name: [types.$(join(map(_toml_key, path), "."))] $(_toml_key(k)) names no value " *
                                "(there is no $(_toml_key(k)) in [$(join(map(_toml_key, path), "."))]): remove the " *
                                "entry, or rename it with its value"))
        end
    end
    check_types(types, String[])
    return _unique_entries(rows)
end

"""
    _state_entries(path) -> Vector{NTuple{4, String}}

The rows `(Category, Scope, Parameter, Value text)` of a state file, CSV or TOML (by extension), unique and in the
canonical order. The texts are the CSV cells' texts (`raw` of `_read_state`; for TOML: the cells the values stand for).
"""
function _state_entries(path::AbstractString)
    isfile(path) || throw(ArgumentError("state file $(repr(path)) not found"))
    entries = [(c, s, p, _raw_cell(v)) for (c, scopes) in last(_read_state(path)) for (s, ps) in scopes for (p, v) in ps]
    (isempty(entries) && !_is_toml_path(path)) && throw(ArgumentError("$(basename(path)) is no studio CSV: it is empty"))
    return _canonical_entries(entries)
end

"""
    _state_rows(path) -> _CSVRows

The rows of a state file as `_state_entries` gives them, with the values of a TOML file (the decoded value of each row,
the text of a text row), so that writing them as TOML again keeps the values the cells would lose (`0.1f0`, an UInt64).
"""
function _state_rows(path::AbstractString)
    entries = _state_entries(path)
    rows = _entries_to_rows(entries)
    _is_toml_path(path) || return rows
    parsed, raw = _read_state(path)
    for (c, s, p, _) in entries
        r = raw[c][s][p]
        push!(rows.values, _is_text_row(c, s, _toml_template(c, s, p)) ? _raw_text(r, c) : parsed[c][s][p])
    end
    return rows
end

# (parsed, raw) of a state TOML, as `_read_csv` gives them for a CSV (a text row no cell stands for: `_DecodedText`)
function _read_state_toml(path::AbstractString)
    parsed = Dict{String, Dict{String, Dict{String, Any}}}()
    raw = Dict{String, Dict{String, Dict{String, Union{String, _DecodedText}}}}()
    for (cat, scope, param, value, text) in _toml_values(_parse_toml_file(path), basename(path))
        get!(Dict{String, Any}, get!(Dict{String, Dict{String, Any}}, parsed, cat), scope)[param] = value
        get!(Dict{String, Union{String, _DecodedText}}, get!(Dict{String, Dict{String, Union{String, _DecodedText}}}, raw, cat),
             scope)[param] = text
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

# Checks that the state file `dest` (shown as `name`) holds the state of `src`: the same rows, every value with its type,
# and the same texts in the text rows; else an error naming the first row that differs
# (The rows are compared as key sets first, then value by value: no value stands for a missing row.)
function _check_same_state(src::AbstractString, dest::AbstractString, name::AbstractString = basename(dest))
    (ps, rs), (pd, rd) = _read_state(src), _read_state(dest)
    rows(p) = Set((c, s, k) for (c, scopes) in p for (s, ks) in scopes for k in keys(ks))
    ka, kb = rows(ps), rows(pd)
    value(p, (c, s, k)) = p[c][s][k]
    for key in sort!(collect(union(ka, kb)))
        c, s, k = key
        text = _is_text_row(c, s, _toml_template(c, s, k))
        has_a, has_b = key in ka, key in kb
        if has_a && has_b
            a, b = value(ps, key), value(pd, key)
            (_same_typed(a, b) && (!text || _raw_value(rs, c, s, k) == _raw_value(rd, c, s, k))) && continue
        end
        # (the same text of different values: with their types, or Julia's text where the types are the same too)
        function shown(has, p, raw, has_other, p_other)
            has || return "nothing (no such row)"
            text && return repr(_raw_value(raw, c, s, k))
            v = value(p, key)
            t = _csv_text(v)
            has_other || return t
            w = value(p_other, key)
            t == _csv_text(w) || return t
            return typeof(v) === typeof(w) ? repr(v) : "$t ($(typeof(v)))"
        end
        throw(ArgumentError("convert_state_file: the row $c, $s, $k reads back from $name as " *
                            "$(shown(has_b, pd, rd, has_a, ps)), not $(shown(has_a, ps, rs, has_b, pd)) as in " *
                            "$(basename(src)); nothing was written (please report this)"))
    end
    return nothing
end

"""
    convert_state_file(src; dest = nothing, force = false) -> String

Converts a state file of the studio (an export, a look or simulation preset) between CSV and TOML: `src` ending in
`.csv` becomes TOML, `.toml` becomes CSV. `dest` is the new file's path (default: `src` with the other extension); its
extension chooses the format. An existing regular file `dest` is only replaced with `force = true`; a folder, a link,
another file that isn't a regular file, a TOML file that isn't a state file and a name ending in `.figure.toml` never
are. Returns `dest`.

The new file holds the same rows (`Category, Scope, Parameter, Value`) with the same values, so it loads exactly like
`src` (the rows are written in a fixed order: a CSV the studio wrote gets its rows sorted, a converted file converts
back to the same bytes). This is checked: the new file is read back before it is put in place, and it must have the
same rows as `src` (none more or less), every value with its type, also the types of its elements, keys and fields,
and the text of the text rows (labels, text options, metadata, objects); else nothing is written and the error names
the row. A value a CSV cell can't hold with its type (a `UInt64`, a `Float32` look option) is such an error: that file
stays TOML. (A hand-written CSV cell that isn't the studio's text, `1e3`,
becomes its value, `1000.0`.) Nothing else is touched: an export's blueprint folder (its code) stays where it is, and
it must be next to the new file for that to load (a warning says so if `dest` is in another folder).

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
    problem = _state_write_problem(target; replace = force)   # (also checked when the new file is put in place)
    isnothing(problem) || throw(ArgumentError("convert_state_file: " * problem))
    entries = _state_entries(src)
    scratch = mktempdir(mkpath(dirname(abspath(target))); prefix = ".convert_")   # (next to dest: a rename)
    try
        written = joinpath(scratch, basename(target))
        _write_rows(written, _entries_to_rows(entries))
        _check_same_state(src, written, basename(target))
        try
            _publish_state_file!(written, target; force)
        catch e
            e isa ArgumentError ? throw(ArgumentError("convert_state_file: " * e.msg)) : rethrow()
        end
    finally
        rm(scratch; recursive = true, force = true)   # (the folder made above, with what is left in it)
    end
    bp = findfirst(e -> e[1] == "Metadata" && e[2] == "General" && e[3] == "blueprint", entries)
    if !isnothing(bp) && dirname(abspath(target)) != dirname(abspath(src))
        @warn "convert_state_file: $(basename(src)) names the blueprint folder $(entries[bp][4]) next to it; copy " *
              "that folder next to $(basename(target)) for it to load."
    end
    return String(target)
end
