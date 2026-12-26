# ==============================================================================
# --- Presets: visual (the look) and simulation (the physics) ---
# ==============================================================================
#
# Visual presets      <save path>/Presets/<name>.toml            everything except the simulation
# Simulation presets  <save path>/Presets/Simulation/<name>.toml the simulation category only
#
# Both are plain state files (see ConfigIO.jl, StateFiles.jl): TOML, or CSV (`<name>.csv`, the format of earlier
# versions), and can be written by hand. New presets take `DEFAULT_STATE_FORMAT`; a preset saved again keeps the
# format of its file. A name with files of both formats means the file of the default format.

# Categories applied by a visual preset; anything else in the file (simulation, structure, sources) is ignored.
const VISUAL_CSV_CATEGORIES = ("Scene", "UI")

"""
    preset_dir()

Folder of the visual presets: `<save path>/Presets`.
"""
preset_dir() = joinpath(get_save_path(), "Presets")

"""
    sim_preset_dir()

Folder of the simulation presets: `<save path>/Presets/Simulation`.
"""
sim_preset_dir() = joinpath(preset_dir(), "Simulation")

# Presets are stored under lower-case, underscore-separated names ("My Preset" -> :my_preset); path separators and
# leading dots are replaced, so a name cannot leave the preset folder ("../x", "/etc/x").
_preset_symbol(name) = Symbol(lowercase(replace(strip(string(name)), r"[\\/]" => "_", r"^\.+" => "", r"\s+" => "_")))

function _preset_file(dir::AbstractString, name)
    for candidate in unique([string(name), string(_preset_symbol(name))]), ext in _state_exts()
        path = joinpath(dir, candidate * ext)
        dirname(abspath(path)) == abspath(dir) || continue   # (a name with a path would leave the preset folder)
        isfile(path) && return path
    end
    return nothing
end

# The format a preset is saved in: the format of its file, else the default (`DEFAULT_STATE_FORMAT`)
function _preset_format(dir::AbstractString, name)
    path = _preset_file(dir, name)
    return isnothing(path) ? _default_state_format() : _state_format_of(path)
end

function _preset_description(raw, default::AbstractString)
    desc = _raw_value(raw, "Metadata", "Preset", "description")
    (isnothing(desc) || isempty(strip(desc))) && return String(default)
    return String(strip(desc))
end

function _clean_description(desc::AbstractString, default::AbstractString)
    d = strip(desc)
    return isempty(d) ? String(default) : String(d)
end

# Registers the presets of `dir` with the description of the file that applying them reads (`_preset_file`: the default
# format's where both exist, also after the default changed); a built-in look keeps its own.
function _scan_presets!(registry::Dict{Symbol, String}, dir::AbstractString)
    isdir(dir) || return registry
    stems = unique(first(splitext(f)) for f in readdir(dir) if _is_state_path(f) && !startswith(f, "."))
    for stem in stems
        sym = Symbol(stem)
        (registry === manager.presets && haskey(PRESET_DESCRIPTIONS, sym)) && continue
        path = _preset_file(dir, stem)
        (isnothing(path) || first(splitext(basename(path))) != stem) && continue
        registry[sym] = try
            _preset_description(last(_read_state(path)), "Custom disk preset")
        catch
            "Custom disk preset"  # unreadable or malformed file
        end
    end
    return registry
end

# The folder and registry of the simulation (`kind = :simulation`) or look (`:visual`) presets.
_preset_kind_dir(kind::Symbol) = kind === :simulation ? sim_preset_dir() : preset_dir()
_preset_kind_registry(kind::Symbol) = kind === :simulation ? manager.sim_presets : manager.presets

"""
    _preset_rows(kind, name) -> Union{Nothing, Vector{Vector{String}}}

The rows `[Category, Scope, Parameter, Value]` of a preset file, as written in a CSV (the values unparsed; the header,
the key cells and unquoted values stripped, as when loading the file; a TOML file's values as the CSV cells they stand
for), or `nothing` if the preset has no file (the built-in look presets). Throws an `ArgumentError` for a file that
isn't a state file.
"""
function _preset_rows(kind::Symbol, name)
    path = _preset_file(_preset_kind_dir(kind), name)
    isnothing(path) && return nothing
    if _is_toml_path(path)
        return [String[e...] for e in _state_entries(path)]
    end
    rows, cols, text = Vector{String}[], nothing, Ref{Union{Nothing, String}}(nothing)
    for row in CSV.Rows(path)
        isnothing(cols) && (cols = _csv_columns(row, path))
        cell(c) = String(coalesce(row[c], ""))
        push!(rows, String[strip(cell(cols[1])), strip(cell(cols[2])), strip(cell(cols[3])), _csv_value_text(cell(cols[4]), path, text)])
    end
    return rows
end

# `_preset_rows`, or `nothing` (with a warning) if the file can't be read: for drawing the editor, which must not fail.
function _preset_rows_or_nothing(kind::Symbol, name)
    try
        return _preset_rows(kind, name)
    catch e
        @warn "The preset file of '$name' can't be read" exception = e
        return nothing
    end
end

"""
    _write_preset_rows!(kind, name, rows) -> Bool

Writes the rows `[Category, Scope, Parameter, Value]` back to the file of a preset (atomically, in the format of the
file) and refreshes its description in the preset list. Returns `false` if the preset has no file. A row of a TOML
preset whose text is the one `_preset_rows` gave keeps the value of the file with its type (`0.1f0`, not the `0.1` of
its text); a value TOML can't keep is an error, and the preset stays as it was.
"""
function _write_preset_rows!(kind::Symbol, name, rows::AbstractVector)
    path = _preset_file(_preset_kind_dir(kind), name)
    isnothing(path) && return false
    problem = _state_write_problem(path)
    isnothing(problem) || throw(ArgumentError(problem))
    # (the values of the file, by row, where the text is unchanged)
    source = Dict{NTuple{3, String}, Tuple{String, Any}}()
    if _is_toml_path(path)
        src = _state_rows(path)
        for i in eachindex(src.cats)
            source[(src.cats[i], src.scopes[i], src.params[i])] = (src.vals[i], src.values[i])
        end
    end
    out = _CSVRows()
    for r in rows
        key = (String(r[1]), String(r[2]), String(r[3]))
        known = get(source, key, nothing)
        _push_row!(out, key..., String(r[4]), !isnothing(known) && known[1] == r[4] ? known[2] : _NO_VALUE)
    end
    scratch = mktempdir(dirname(abspath(path)); prefix = ".preset_")   # (next to the preset: a rename)
    try
        tmp = joinpath(scratch, basename(path))
        _write_rows(tmp, out; strict = true)
        _publish_state_file!(tmp, path; force = true)   # a failed write leaves the preset as it was
    finally
        rm(scratch; recursive = true, force = true)
    end
    _preset_kind_registry(kind)[Symbol(name)] = _preset_description(last(_read_state(path)), "Custom disk preset")
    return true
end

"""
    refresh_preset_registries!()

Registers the visual and simulation presets found on disk (with their descriptions) in the preset lists of the editor,
and drops the presets whose file was removed (the built-in look presets stay).
"""
function refresh_preset_registries!()
    for (registry, kind) in ((manager.presets, :visual), (manager.sim_presets, :simulation))
        for name in collect(keys(registry))
            (kind === :visual && haskey(PRESET_DESCRIPTIONS, name)) && continue
            isnothing(_preset_file(_preset_kind_dir(kind), name)) && delete!(registry, name)
        end
    end
    _scan_presets!(manager.presets, preset_dir())
    _scan_presets!(manager.sim_presets, sim_preset_dir())
    return nothing
end

# ------------------------------------------------------------------------------
# Visual presets
# ------------------------------------------------------------------------------

"""
    save_plot_preset(name; description = "")

Saves the current look of the studio—layout, axes and slider positions, camera, labels, exploration options and all UI
styles—as the visual preset `<save path>/Presets/<name>.toml` (a state file; `.csv` if a CSV preset of that name
exists or `PDEStudio.DEFAULT_STATE_FORMAT[]` is `:csv`). Simulation parameters are not included, so the preset
can be applied to any simulation with [`set_plot_preset!`](@ref). Returns `true` on success.
"""
function save_plot_preset(name; description::AbstractString = "")
    sym = _preset_symbol(name)
    if isempty(string(sym))
        @warn "Please choose a different preset name."
        return false
    end
    haskey(PRESET_DESCRIPTIONS, sym) && @warn "'$sym' is also the name of a built-in preset, which takes precedence when applying it."
    manager.presets[sym] = _clean_description(description, "User custom preset: $sym")
    saved = save_preset_to_csv(sym, preset_dir())
    # (a preset that couldn't be saved, e.g. under a figure manifest's name, isn't listed)
    (saved || haskey(PRESET_DESCRIPTIONS, sym) || !isnothing(_preset_file(preset_dir(), sym))) || delete!(manager.presets, sym)
    _render_editor!()
    return saved
end

# ------------------------------------------------------------------------------
# Simulation presets
# ------------------------------------------------------------------------------

"""
    save_sim_preset(name; description = "")

Saves the simulation category of the bound configuration—shared parameters, the active methods and their parameters, the parameter sweep and the reference / post-processing functions—as the simulation preset
`<save path>/Presets/Simulation/<name>.toml` (`.csv` as for [`save_plot_preset`](@ref)). Nothing visual is stored.
Returns `true` on success.

Apply it later with [`set_sim_preset!`](@ref).
"""
function save_sim_preset(name; description::AbstractString = "")
    config = manager.active_config
    if isnothing(config)
        @warn "No simulation configuration is bound (see `set_sim_config!`); nothing to save."
        return false
    end
    sym = _preset_symbol(name)
    if isempty(string(sym))
        @warn "Please choose a different preset name."
        return false
    end
    desc = _clean_description(description, "Simulation preset: $sym")
    path = joinpath(sim_preset_dir(), "$(sym)" * _state_ext(_preset_format(sim_preset_dir(), sym)))
    try
        rows = _CSVRows()
        add_row!(rows, "Metadata", "Preset", "description", desc)
        add_row!(rows, "Metadata", "Preset", "type", "simulation")
        add_row!(rows, "Metadata", "Preset", "mode", "replace")
        _add_simulation_rows!(rows, config)
        _write_rows(path, rows)
    catch e
        @error "Simulation preset save failed" exception = (e, catch_backtrace())
        return false
    end
    manager.sim_presets[sym] = desc
    _render_editor!()
    @info "Simulation preset saved to $path"
    return true
end

"""
    set_sim_preset!(name; mode = nothing)

Applies the simulation preset `<save path>/Presets/Simulation/<name>.toml` (or `.csv`) to the studio and flags the simulation for
a re-run. Two modes exist:

- `:replace`: the preset defines the whole simulation (shared parameters, sweep, active methods and their parameters,
  functions); the bound configuration's other methods stay as inactive methods to choose from.
  Presets saved with [`save_sim_preset`](@ref) (or *Files → Simulation → Save*) use this mode.
- `:patch`: only the entries in the file change; everything else of the bound configuration is kept. This is the
  default for hand-written files without a `Metadata, Preset, mode` row, e.g. a two-line "high resolution" preset.

`mode` overrides the mode stored in the file. The code of the bound configuration is always kept (its source files
and its blueprint), and so are its objects: the preset's `Object` rows (structs etc. it holds as text only) take the bound configuration's object
at that parameter, which must have that text, and a `Simulation` row can't replace an object of the bound
configuration (both are an `ArgumentError`).
Returns the new `SimulationConfig` (or `nothing` if the preset was not found).
"""
function set_sim_preset!(name; mode::Union{Nothing, Symbol} = nothing)
    path = _preset_file(sim_preset_dir(), name)
    if isnothing(path)
        @warn "Simulation preset '$name' not found in $(sim_preset_dir())."
        return nothing
    end
    parsed, raw = _read_state(path)
    _warn_unknown_scopes(parsed)
    if !haskey(parsed, "Simulation")
        @warn "The preset '$name' contains no simulation parameters."
        return nothing
    end

    file_mode = Symbol(lowercase(something(_raw_value(raw, "Metadata", "Preset", "mode"), "patch")))
    apply_mode = something(mode, file_mode)
    apply_mode in (:replace, :patch) || (apply_mode = :patch)

    current = manager.active_config
    # (a preset is a realization of the bound configuration, as a loaded export is one of its blueprint's: its objects,
    # e.g. structs, its other methods and its code stay; see `csv_to_simulation_config`)
    config = csv_to_simulation_config(parsed; base = current, mode = apply_mode)
    config = set_sim_config!(config; snapshot = false, copy_config = false, keep_blueprint = true)   # (built here: nothing else holds it)

    manager.sim_presets[Symbol(splitext(basename(path))[1])] = _preset_description(raw, "Custom simulation preset")
    _render_editor!()
    @info "Applied simulation preset '$name' ($apply_mode). Press 'Run Simulation' to compute it."
    return config
end

"""
    reset_sim_config!()

Restores the simulation configuration that was last bound with [`set_sim_config!`](@ref) (or loaded from a project
CSV), discarding simulation presets and editor changes applied since. Flags the simulation for a re-run.
"""
function reset_sim_config!()
    base = manager.base_config
    if isnothing(base)
        @warn "There is no baseline simulation configuration to reset to."
        return nothing
    end
    @info "Simulation configuration reset to its baseline. Press 'Run Simulation' to compute it."
    return set_sim_config!(deepcopy(base); snapshot = false, copy_config = false, keep_blueprint = true)
end
