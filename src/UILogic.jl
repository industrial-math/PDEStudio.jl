const _RANK_0 = (:none, :shared, :sweep, :config)   # structural menu entries; also reserved Advanced scope names

"""
    menu_option_rank(opt::Tuple)

Custom sorting algorithm for Makie dropdown menus. 

# Hierarchy
1. **Rank 0:** Structural fallbacks (e.g., `:none`), reserved names (`:shared`, `:sweep`, `:config`), and any keys strictly belonging to the active simulation parameter array (`manager.plot_vars`).
2. **Rank 1:** Mathematical baselines. Strings containing keywords like "analytic", "reference", or "exact" are floated to the top of standard data options.
3. **Rank 2:** Standard alphabetical sorting for everything else.
"""
function menu_option_rank(opt)
    label_str = string(opt[1])
    val = length(opt) > 1 ? opt[2] : nothing
    
    # Rank 0: Main prompts and ":none" fallbacks 
    if val in manager.plot_vars || val in _RANK_0
        return (0, label_str)
    end
    
    # Rank 1: Priority references (same rule as the backend, e.g. "Analytic", "Exact Solution")
    if is_reference_method(label_str)
        return (1, label_str)
    end
    
    # Rank 2: Everything else
    return (2, label_str)
end

"""
    update_menu_safe!(menu_widget, new_options; fallbacks=Any[], force_notify=false, sort=true)

Safely updates the options of a Makie `Menu` widget. 

Because rapidly swapping underlying tuples in a GLMakie backend can trigger WebGL buffer crashes or infinite `onany` recursion loops, this function checks whether an update is necessary. If options do change, it gracefully preserves the user's active selection. If that selection is no longer valid, it attempts to bind to the first available element in the `fallbacks` array before defaulting to index `1`.
The options are sorted with `menu_option_rank` (by label), unless `sort = false`: menus whose order means something
(the components, the compare targets) keep the order of `new_options`.
"""
function update_menu_safe!(menu_widget, new_options; fallbacks=Any[], force_notify=false, sort::Bool=true)
    curr = menu_widget.selection[]
    
    # Ensure options are properly sorted by priority BEFORE comparing state
    new_arr = isempty(new_options) ? Any[menu_opt(:none)] : sort ? Base.sort(new_options, by=menu_option_rank) : collect(Any, new_options)
    # an empty display name (`<empty>` on a Labels page) is shown by its key: Makie's Menu overflows the stack when
    # it opens with an empty option label
    new_arr = Any[_menu_label_ok(o) for o in new_arr]
    
    old_arr = menu_widget.options[]
    options_changed = false
    
    # 1. Compare underlying option labels AND values
    is_eq = length(old_arr) == length(new_arr)
    if is_eq
        for (o, n) in zip(old_arr, new_arr)
            if o[1] != n[1] || o[2] != n[2]
                is_eq = false
                break
            end
        end
    end
    
    # 2. Update options and force WebGL sync if changed
    if !is_eq
        menu_widget.options[] = new_arr
        menu_widget.is_open[] = true
        menu_widget.is_open[] = false
        options_changed = true
    end

    # 3. Extract purely the values (2nd element of every tuple)
    opt_values = [opt[2] for opt in new_arr]

    # 4. Resolve the target selection index: a choice of a loaded file the menu didn't offer then (`apply_options!`)
    #    first, then the current selection, then the fallbacks
    target_idx = 1
    pending_idx = _pending_menu_index(menu_widget, opt_values)
    if !isnothing(pending_idx)
        target_idx = pending_idx
    elseif curr === :none || isnothing(curr) || curr ∉ opt_values
        for f in fallbacks
            idx = findfirst(isequal(f), opt_values)
            if !isnothing(idx)
                target_idx = idx
                break
            end
        end
    else
        target_idx = findfirst(isequal(curr), opt_values)
    end
    
    # 5. Apply selection and notify
    selection_changed = menu_widget.i_selected[] != target_idx
    if selection_changed
        menu_widget.i_selected[] = target_idx
    end
    
    if (options_changed && !selection_changed) || force_notify
        notify(menu_widget.selection)
    end
end

# Menus whose options come from the shown data (the menu chains build them): a loaded choice they don't offer waits
# in `manager.pending_menus` for the data of the loaded configuration
const _DATA_MENUS = (:x_axis, :y_axis, :z_axis, :u_axis, :component, :anim_target, :compare_target, :line_target)

# The index of the pending loaded choice of `menu_widget` in `opt_values` (the choice is taken: no longer pending), or
# `nothing`
function _pending_menu_index(menu_widget, opt_values)
    isempty(manager.pending_menus) && return nothing
    key = findfirst(w -> w === menu_widget, manager.widgets)
    pending = isnothing(key) ? nothing : get(manager.pending_menus, key, nothing)
    isnothing(pending) && return nothing
    idx = findfirst(v -> string(v) == string(first(pending)), opt_values)
    isnothing(idx) || delete!(manager.pending_menus, key)
    return idx
end

# Drops the loaded menu choices that the data of a newer run doesn't offer (called after its menus were built)
function _drop_stale_menu_choices!()
    filter!(p -> last(last(p)) >= manager.data_generation, manager.pending_menus)
    return nothing
end

"""
    apply_options!(cache::AbstractDict, option_keys::Tuple, new_options::Dict)

Orchestrates the massive state synchronization that occurs when a CSV preset is loaded.

1. **Persistent Update:** Unconditionally overwrites the persistent `cache` (`manager.layout_cache`, `manager.plot_cache` or `manager.exploration_cache`) with the loaded values.
2. **Widget Synchronization:** If the corresponding Makie widget currently exists in the layout, it safely updates its observable. It uses a three-tier matching system to resolve loaded UI strings (e.g., `"Contour Filled"`) back to their functional backend `Symbol`s (e.g., `:contour_f`).
   A choice a menu doesn't offer is added to it, except in the menus built from the shown data (axes, field,
   component, animation, compare and line targets) of an open window that shows data: there it is kept in
   `manager.pending_menus` until the data of the next run builds the menus, which take it if they offer it.
"""
function apply_options!(cache::AbstractDict, option_keys::Tuple, new_options::Dict)
    isempty(new_options) && return

    # 1. ALWAYS update the central source of truth
    for (k, v) in new_options
        cache[k] = v
    end

    # 2. Sync the widgets ONLY if they currently exist
    for k in option_keys
        val = get(new_options, k, get(new_options, string(k), nothing))
        if !isnothing(val) && haskey(manager.widgets, k)
            widget = manager.widgets[k]
            if widget isa NumberBox
                _set_number!(widget, val)
                continue
            elseif widget isa ValuesBox
                _set_values_text!(widget, val)
                continue
            elseif widget isa StyleChoice
                _set_public_style!(widget, val)   # a particle style switches to the Lagrangian data
                continue
            end
            opts = widget.options[]
            isempty(opts) && continue
            
            valid_vals = (!isempty(opts) && opts[1] isa Tuple) ? [o[2] for o in opts] : opts
            
            idx = findfirst(v -> string(v) == string(val), valid_vals)
            
            # Setting `i_selected` notifies `selection` by itself (an extra notify ran every listener twice).
            if !isnothing(idx)
                delete!(manager.pending_menus, k)
                widget.i_selected[] = idx
            elseif k in _DATA_MENUS && manager.is_open && !isempty(manager.plot_data[])
                # A choice the shown data doesn't offer (a file of another configuration loaded into the window): the
                # menu chains would build the menu from the shown data again and fall back to another entry. It waits
                # for the data of the next run, whose menus take it if they offer it (`update_menu_safe!`).
                manager.pending_menus[k] = (val, manager.data_generation)
            else
                # Fallback for dynamic menus (like Axis targets) pushing new options
                new_opts = copy(opts)
                push!(new_opts, opts[1] isa Tuple ? (string(val), val) : val)
                widget.options[] = new_opts
                widget.i_selected[] = length(widget.options[])
            end
        end
    end
end

"""
    extract_options(option_keys::Tuple)

Scrapes the current `selection[]` observables from all widgets matching the provided `option_keys` tuple. Returns a strongly typed `Dict{Symbol, Any}`.
"""
function extract_options(option_keys::Tuple)
    opts = Dict{Symbol, Any}()
    for k in option_keys
        if haskey(manager.widgets, k)
            sel = manager.widgets[k].selection[]
            opts[k] = k === :plot_style ? _public_style(sel) : sel   # files store the user-facing style name
        end
    end
    return opts
end

"""
    apply_slider_options!(slider_options::Dict)

Specifically manages the application of loaded parameter constraints to Makie `Slider`s. 
Because sliders automatically trigger data-fetching loops, this function safely clamps the target values to the sliders' natively allowable ranges and bypasses updates if the slider is holding a dummy `[0.0]` state.
A value outside the slider's current range (e.g. a CSV loaded while other data is shown) is kept in
`manager.pending_sliders` and applied once by the slider step that brings a range containing it, a new range or newly
run data (clamped); moving the slider drops it.
"""
function apply_slider_options!(slider_options::Dict)
    isempty(slider_options) && return
    
    rev_map = manager.reverse_map
    for (key, desired_val) in slider_options
        # Skip standard dropdown keys if a mixed dictionary is passed in
        if key in PLOT_AXIS_OPTIONS || key in LAYOUT_OPTIONS || key in EXPLORATION_OPTIONS || key === :reset
            continue
        end
        
        base_sym = key
        w_key = haskey(rev_map, base_sym) ? rev_map[base_sym] : base_sym
        
        if haskey(manager.widgets, w_key)
            widget = manager.widgets[w_key]
            if widget isa Makie.Slider && desired_val isa Real
                # Safely cache the desired CSV value
                manager.slider_cache[w_key] = Float64(desired_val)
                manager.plot_cache[key] = desired_val
                delete!(manager.pending_sliders, w_key)
                
                rng = widget.range[]
                
                # If the range is a dummy placeholder, do not touch the widget (the cached value is applied when the
                # slider gets a range)
                if isempty(rng) || rng == [0.0]
                    continue
                end
                
                val = clamp(Float64(desired_val), Float64(rng[1]), Float64(rng[end]))
                val == desired_val || (manager.pending_sliders[w_key] = (Float64(desired_val), manager.data_generation))
                set_close_to!(widget, val) 
                # (a slider drag syncs the clamped position into the cache; the loaded value stays the one to restore)
                manager.slider_cache[w_key] = Float64(desired_val)
            end
        end
    end
end

"""
    extract_slider_options()

Extracts the exact numeric floating-point values from every dynamic parameter slider currently rendered in the UI. 
Maps the internal UI widget keys back to their core physics variable symbols via `manager.reverse_map`.
"""
function extract_slider_options()
    opts = Dict{Symbol, Any}()
    rev_map = manager.reverse_map
    for k in manager.plot_vars
        w_key = haskey(rev_map, k) ? rev_map[k] : k 
        if haskey(manager.widgets, w_key)
            widget = manager.widgets[w_key]
            if widget isa Makie.Slider
                opts[k] = widget.value[] 
            end
        end
    end
    return opts
end

# ==============================================================================
# --- ALIASES FOR COMPATIBILITY ---
# ==============================================================================
apply_layout_options!(opts::Dict)      = apply_options!(manager.layout_cache, LAYOUT_OPTIONS, opts)
apply_exploration_options!(opts::Dict) = apply_options!(manager.exploration_cache, EXPLORATION_OPTIONS, opts)

function apply_plot_options!(opts::Dict)
    apply_options!(manager.plot_cache, PLOT_AXIS_OPTIONS, opts)
    apply_slider_options!(opts)
end

extract_layout_options()      = extract_options(LAYOUT_OPTIONS)
extract_exploration_options() = extract_options(EXPLORATION_OPTIONS)

function extract_plot_options()
    opts = extract_options(PLOT_AXIS_OPTIONS)
    merge!(opts, extract_slider_options())
    return opts
end

# ==============================================================================
# --- INTERACTION CONTROLLER ---
# ==============================================================================

"""
    setup_ui_interactions!(master_fig::Figure, plot_layout::GridLayout, mode::Val{T}) where T

The master conductor for the reactive UI. 
It establishes the state machine watching for structural or numeric changes, binds the physical button clicks, sets up the editor pages, and configures the dependent dropdown chains (Chains A, B, and C) that automatically prune invalid options when users change visualization paradigms.
"""
function setup_ui_interactions!(master_fig::Figure, plot_layout::GridLayout, mode::Val{T}) where T
    _setup_run_and_drop_interactions!(master_fig)
    _setup_editor_interactions!()
    _setup_export_interactions!(master_fig, plot_layout)
    _setup_button_state_machine!()
    
    # Unified UI Data Sync Pipeline driven by Dispatch
    _setup_chain_A!(mode)
    _setup_chain_B!(mode)
    _setup_chain_C!(mode)
    
    notify(manager.methods)
    _setup_tab_interactions!()
end

"""
    _setup_button_state_machine!()

Wires up the global traffic lights of the UI. 
It constantly monitors the `:Layout` and `:Plot` caches. When it detects a discrepancy between the cache and the currently rendered scene, it flags the corresponding boolean observables and turns the "Update Plot" or "Apply Layout" buttons bright yellow, signaling to the user that a manual synchronization click is required.
"""
function _setup_button_state_machine!()
    w = manager.widgets
    
    f_sim = manager.flags[:Simulation]
    f_lay = manager.flags[:Layout]
    f_plot = manager.flags[:Plot]

    # --- DYNAMIC WATCHERS ---
    # 1. Layout Watcher
    layout_obs = [w[k].selection for k in LAYOUT_OPTIONS if haskey(w, k)]
    manager.listeners[:Watch_Layout] = onany(layout_obs...) do _...
        merge!(manager.layout_cache, extract_layout_options())
        if !manager.locks[:Layout] && !manager.locks[:Simulation]
            f_lay[] = true
        end
    end

    # 2. Plot Watcher
    plot_obs = [w[k].selection for k in PLOT_AXIS_OPTIONS if haskey(w, k)]
    manager.listeners[:Watch_Plot] = onany(plot_obs...) do _...
        merge!(manager.plot_cache, extract_plot_options())
        if !manager.locks[:Plot] && !manager.locks[:Layout] && !manager.locks[:Simulation]
            f_plot[] = true
        end
    end
    
    # 3. Exploration Watcher (Updates Cache, but doesn't flag a hard reset)
    exp_obs = [w[k].selection for k in EXPLORATION_OPTIONS if haskey(w, k)]
    manager.listeners[:Watch_Exploration] = onany(exp_obs...) do _...
        merge!(manager.exploration_cache, extract_exploration_options())
    end

    # --- MASTER HIERARCHY RESOLVER ---
    manager.listeners[:Button_Hierarchy] = onany(f_sim, f_lay, f_plot) do sim_needed, lay_needed, plot_needed
        c_sim = :lightgreen;  l_sim = "Run Simulation"
        c_lay = :lightgreen;  l_lay = "Apply Layout"
        c_plot = :lightgreen; l_plot = "Update Plot"

        if sim_needed
            c_sim = :lightyellow; l_sim = "Run Simulation *"
            c_lay = :lightcoral;  l_lay = "Locked (Sim)"
            c_plot = :lightcoral; l_plot = "Locked (Sim)"
        elseif lay_needed
            c_lay = :lightyellow; l_lay = "Apply Layout *"
            c_plot = :lightcoral; l_plot = "Locked (Layout)"
        elseif plot_needed
            c_plot = :lightyellow; l_plot = "Update Plot *"
        end

        if haskey(w, :run_button)
            w[:run_button].buttoncolor[] = c_sim
            w[:run_button].label[] = l_sim
        end
        if haskey(w, :layout_apply)
            w[:layout_apply].buttoncolor[] = c_lay
            w[:layout_apply].label[] = l_lay
        end
        if haskey(w, :plot_button)
            w[:plot_button].buttoncolor[] = c_plot
            w[:plot_button].label[] = l_plot
        end
    end
end

"""
    _request_load(path)

Loads a configuration file from the Files tab (Load, drop, Browse…). A file that runs code (a Julia file, or a CSV
that names a blueprint) needs a second request for the same file: the first one only shows a warning in the status
line.
"""
function _request_load(path::AbstractString)
    _is_run_file(path) && return _handle_open_runs([path])   # (a stored run: opened, nothing runs)
    key = _load_key(path)
    if _load_runs_code(path) && !_code_confirmed(path) && manager.pending_code_load != key
        manager.pending_code_load = key
        what = endswith(lowercase(path), ".jl") ? "is Julia code that will be executed" :
               "names a blueprint (code that builds its configuration), which will be executed"
        _status!("$(basename(path)) $what. Only load files you trust: click Load again to load it.", :warn)
        haskey(manager.widgets, :load_config_button) && (manager.widgets[:load_config_button].buttoncolor[] = :orange)
        return nothing
    end
    manager.pending_code_load = ""
    _handle_load(path)
end

# Whether a CSV file has the studio's header (`Category, Scope, Parameter, Value`)
function _is_studio_csv(path::AbstractString)
    first_line = try
        first(eachline(path))
    catch
        return false
    end
    return occursin("Category", first_line) && occursin("Parameter", first_line)
end

# The numeric columns `x, y` of a plain CSV file: one point per line, its first two numbers, separated by a comma, a
# semicolon, a tab or spaces (with a semicolon or tab a decimal comma is read, `0,25;2e-3`); quotes, a header line
# and other text are skipped. `nothing` if it is not one: a studio CSV, fewer than two points, or a Julia file.
function _series_csv_points(path::AbstractString)
    (isfile(path) && endswith(lowercase(path), ".csv") && !_is_studio_csv(path)) || return nothing
    lines = try
        readlines(path)
    catch
        return nothing
    end
    x, y = Float64[], Float64[]
    for line in lines
        cells = _csv_cells(line)
        length(cells) >= 2 || continue
        a, b = tryparse(Float64, strip(cells[1])), tryparse(Float64, strip(cells[2]))
        (isnothing(a) || isnothing(b)) && continue
        push!(x, a); push!(y, b)
    end
    return length(x) >= 2 ? (x, y) : nothing
end

# The cells of a line of a plain CSV file: separated by a semicolon or tab (then a decimal comma is read), else by
# commas, else by spaces; quotes removed, cells stripped (empty for an empty line)
function _csv_cells(line::AbstractString)
    line = strip(replace(line, '"' => "", '\'' => ""))
    isempty(line) && return String[]
    cells = occursin(r"[;\t]", line) ? replace.(split(line, r"[;\t]"), ',' => '.') :
            occursin(',', line) ? split(line, ',') : split(line)
    return String[strip(c) for c in cells]
end

# The columns of a CSV table with a header line, chosen by name, as External Series: a vector of `group => (; x, y,
# errors)` (`group`: the value of the `group` column, `nothing` without one; `errors`: `nothing` or `(down, up)`).
# `x`, `y`: column names (Symbol or text), default the first two numeric columns (of the first data line) that are not
# named otherwise; `errors`: one name or two (`(:lo, :hi)`, or "lo, hi"); rows with a missing or non-numeric value
# are left out. Throws an `ArgumentError` naming the columns there are if a name isn't one.
function _series_csv_table(path::AbstractString; x = nothing, y = nothing, errors = nothing, group = nothing)
    isfile(path) || throw(ArgumentError("studio_add_series!: no file $path"))
    _is_studio_csv(path) && throw(ArgumentError("studio_add_series!: $(basename(path)) is a studio CSV (load it with set_sim_config! or Load)"))
    names(v) = isnothing(v) ? String[] : v isa AbstractString ? _csv_column_names(v) :
               v isa Symbol ? [String(v)] : v isa Union{Tuple, AbstractVector} ? String[string(c) for c in v] :
               throw(ArgumentError("studio_add_series!: $(repr(v)) is no column name"))
    xn, yn, en, gn = names(x), names(y), names(errors), names(group)
    (length(xn) <= 1 && length(yn) <= 1 && length(gn) <= 1 && length(en) <= 2) ||
        throw(ArgumentError("studio_add_series!: x, y and group name one column each, errors one or two"))
    rows = filter(!isempty, _csv_cells.(readlines(path)))
    isempty(rows) && throw(ArgumentError("studio_add_series!: $(basename(path)) is empty"))
    numeric(c) = !isnothing(tryparse(Float64, c))
    has_header = !all(numeric, first(rows))
    header = has_header ? popfirst!(rows) : String[]
    function column(name)
        i = findfirst(==(name), header)
        isnothing(i) && throw(ArgumentError("studio_add_series!: $(basename(path)) has no column \"$name\" " *
                                            (isempty(header) ? "(it has no header line)" : "(columns: $(join(header, ", ")))")))
        return i
    end
    ei, gi = column.(en), column.(gn)
    taken = Set([ei; gi])
    xi = isempty(xn) ? nothing : column(only(xn))
    yi = isempty(yn) ? nothing : column(only(yn))
    isnothing(xi) || push!(taken, xi)
    isnothing(yi) || push!(taken, yi)
    if isnothing(xi) || isnothing(yi)   # (the first numeric columns not taken)
        free = isempty(rows) ? Int[] : [i for (i, c) in enumerate(first(rows)) if numeric(c) && !(i in taken)]
        isnothing(xi) && !isempty(free) && (xi = popfirst!(free))
        isnothing(yi) && !isempty(free) && (yi = popfirst!(free))
    end
    (isnothing(xi) || isnothing(yi)) && throw(ArgumentError("studio_add_series!: $(basename(path)) has no two numeric columns for x and y"))
    out = Pair{Union{Nothing, String}, Any}[]
    order, acc = Union{Nothing, String}[], Dict{Union{Nothing, String}, Any}()
    for r in rows
        cell(i) = i <= length(r) ? r[i] : ""
        a, b = tryparse(Float64, cell(xi)), tryparse(Float64, cell(yi))
        e = [tryparse(Float64, cell(i)) for i in ei]
        (isnothing(a) || isnothing(b) || any(isnothing, e)) && continue
        (isfinite(a) && isfinite(b)) || continue
        g = isempty(gi) ? nothing : cell(only(gi))
        haskey(acc, g) || (push!(order, g); acc[g] = (; x = Float64[], y = Float64[], lo = Float64[], hi = Float64[]))
        t = acc[g]
        push!(t.x, a); push!(t.y, b)
        isempty(e) || (push!(t.lo, abs(e[1])); push!(t.hi, abs(e[end])))
    end
    isempty(order) && throw(ArgumentError("studio_add_series!: $(basename(path)) has no row with numbers in the columns read"))
    for g in order
        t = acc[g]
        push!(out, g => (; x = t.x, y = t.y, errors = isempty(ei) ? nothing : (t.lo, t.hi)))
    end
    return out
end

# Whether the `csv_*` options of the External Series name columns (Load / a drop then reads them by name)
function _series_csv_options()
    ui = get(manager.ui, :series, Dict{Symbol, Any}())
    opts = (; x = get(ui, :csv_x, ""), y = get(ui, :csv_y, ""), errors = get(ui, :csv_errors, ""), group = get(ui, :csv_group, ""))
    named = any(v -> v isa AbstractString && !isempty(strip(v)), values(opts))
    return named, map(v -> v isa AbstractString && !isempty(strip(v)) ? v : nothing, opts)
end

# Loads a plain CSV as an External Series named after the file (`studio_add_series!`: in the plotted x variable and
# field): the columns named by the options `csv_x`, `csv_y`, `csv_errors` and `csv_group` of *UI → External Series*,
# else the first two numbers of each line; `true` if `path` was one
function _load_series_csv!(path::AbstractString)
    named, opts = _series_csv_options()
    pts = _series_csv_points(path)
    (isnothing(pts) && !(named && isfile(path) && endswith(lowercase(path), ".csv") && !_is_studio_csv(path))) && return false
    label = first(splitext(basename(path)))
    try
        n = if named
            studio_add_series!(isnothing(opts.group) ? label : "", path; opts...)
        else
            studio_add_series!(label, pts[1], pts[2])
        end
        npts = named ? sum(t -> length(last(t).x), _series_csv_table(path; opts...)) : length(pts[1])
        ui = manager.ui[:series]
        _status!("Added $(basename(path)) ($npts points$(named ? ", columns by name" : "")) as the external series '$label' (UI → External " *
                 "Series, $n): drawn while the plot shows x = $(ui[:x_axis]) and $(ui[:y_axis]) vertically; loading it " *
                 "again replaces it.", :ok)
        haskey(manager.widgets, :load_config_button) && (manager.widgets[:load_config_button].buttoncolor[] = :lightgreen)
    catch e
        e isa InterruptException && rethrow()
        _status!("Not loaded: $(_short(sprint(showerror, e), 120))", :error)
        haskey(manager.widgets, :load_config_button) && (manager.widgets[:load_config_button].buttoncolor[] = :lightcoral)
    end
    return true
end

# The blueprint a CSV file names, as it is on disk now (checked, nothing runs), or `nothing` (none, or one that
# can't be read: loading the file reports that)
function _blueprint_of_file(path::AbstractString)
    return try
        parsed, raw = _read_state(path)
        _blueprint(parsed, raw, path)
    catch
        nothing
    end
end

# What a confirmation (the second Load) is for: the path and the content of the file and the code a CSV runs (its
# blueprint: the digest of its files, or its function), so another file under the same name (a new upload, a file
# changed on disk) needs its own confirmation.
function _load_key(path::AbstractString)
    h = hash(abspath(path))
    h = isfile(path) ? hash(read(path), h) : h
    if !endswith(lowercase(path), ".jl")
        bp = _blueprint_of_file(path)
        isnothing(bp) || (h = hash(_code_key(bp), h))
    end
    return "$(abspath(path))#$(string(h; base = 16))"
end

# Whether the code a file runs was confirmed in this session already: a CSV whose blueprint ran before (the same
# digest, i.e. the same files; or the same function). Julia files always ask.
function _code_confirmed(path::AbstractString)
    endswith(lowercase(path), ".jl") && return false
    bp = _blueprint_of_file(path)
    return !isnothing(bp) && _code_key(bp) in _CONFIRMED_CODE
end

# Loads a state file (TOML, CSV) or a Julia configuration file and reports the result (status line, colour of the
# load button).
function _handle_load(path::AbstractString)
    w = manager.widgets
    load_btn, run_btn = w[:load_config_button], w[:run_button]
    if _is_figure_manifest(path)   # (a publication page: it points to state files, render_figure draws it)
        _status!("$(basename(path)) is a figure manifest, not a state file: draw it with render_figure(path) " *
                 "(Julia); Load takes its panels' state files (.toml, .csv).", :error)
        load_btn.buttoncolor[] = :lightcoral
        return nothing
    end
    _load_series_csv!(path) && return nothing   # (a plain two-column CSV: data from outside)
    if endswith(lowercase(path), ".csv") && !_is_studio_csv(path)
        _status!("$(basename(path)) is neither a studio CSV (header Category, Scope, Parameter, Value) nor a table of " *
                 "two numeric columns (x, y per line; comma, semicolon, tab or spaces between them).", :error)
        load_btn.buttoncolor[] = :lightcoral
        return nothing
    end
    local structural
    try
        structural = endswith(lowercase(path), ".jl") ? load_config_file!(path) : load_and_apply_csv!(path)
    catch e
        @error "Failed to load $path" exception = (e, catch_backtrace())
        msg = e isa LoadError ? sprint(showerror, e.error) : sprint(showerror, e)
        _status!("Loading $(basename(path)) failed: $(_short(first(split(msg, '\n')), 90))", :error)
        load_btn.buttoncolor[] = :lightcoral
        return nothing
    end
    note = manager.source_note
    if structural
        load_btn.buttoncolor[] = :orange
        run_btn.buttoncolor[] = :orange
        # (the note of a loaded export first: it would be cut off after this text)
        _status!(isempty(note) ?
            "$(basename(path)) changes the dimensions or slider count: Run Simulation rebuilds the window " *
            "(save a preset first to keep the current settings)." :
            "Loaded $(basename(path)) ($note). Run Simulation rebuilds the window for it.", :warn)
    else
        _status!("Loaded $(basename(path))" * (isempty(note) ? "" : " ($note)") * ". Run Simulation to apply it.",
                 isempty(note) ? :ok : :warn)
        load_btn.buttoncolor[] = :lightgreen
        notify(manager.flags[:Simulation])  # recolours the Run button (it may still be orange from a staged file)
    end
    return nothing
end

# The message of an error from opening stored runs for the status line: PDEStudioCore's text (with the remedy), the
# given paths shortened to their file names so that it fits
function _open_error_text(e, paths)
    msg = e isa ArgumentError || e isa ErrorException ? e.msg : sprint(showerror, e)
    msg = replace(first(split(msg, '\n')), "config_from_files: " => "")
    for p in sort!(unique(String[String(x) for x in paths]), by = length, rev = true)
        length(basename(p)) < length(p) && (msg = replace(msg, p => basename(p)))
    end
    data_dir = joinpath(get_save_path(), "data")
    msg = replace(msg, " ($data_dir)" => "", " ($(abspath(data_dir)))" => "")   # ("the data folder of the save path")
    return replace(msg, r"\b([0-9a-f]{8})[0-9a-f]{56}\.jld2" => s"\1….jld2")   # (hash names: their first digits)
end

"""
    _handle_open_runs(paths)

Opens stored runs from the Files tab (Load, drop, Browse…, a browser upload): run files (`.jld2`) become one
configuration (`set_sim_config!(files)`: one method per file, computing off) and are shown at once (nothing is
computed); one exported CSV of a studio of stored runs with run files loads the CSV (the run files must be runs of
the store). Refused files (e.g. outside the data folder of the save path) leave the studio as it was, and the status
line says what to do (PDEStudioCore's message); nothing is copied.
"""
function _handle_open_runs(paths::AbstractVector{<:AbstractString})
    w = manager.widgets
    load_btn = w[:load_config_button]
    runs = filter(_is_run_file, paths)
    csvs = filter(_is_state_path, paths)
    if length(runs) + length(csvs) != length(paths) || length(csvs) > 1
        _report(:warn, "Load run files (.jld2), or one exported state file (.toml, .csv) of stored runs together with its run files; got " *
                       join(basename.(paths), ", ") * ".")
        load_btn.buttoncolor[] = :lightcoral
        return nothing
    end
    if !isempty(csvs)
        try
            _check_runs_with_csv(only(csvs), runs)
        catch e
            e isa InterruptException && rethrow()
            @error "Not loaded: $(join(paths, ", "))" exception = (e, catch_backtrace())
            _status!("Not loaded: " * _open_error_text(e, paths), :error)
            load_btn.buttoncolor[] = :lightcoral
            return nothing
        end
        manager.pending_code_load = ""
        return _handle_load(only(csvs))
    end
    try
        set_sim_config!(runs)
    catch e
        e isa InterruptException && rethrow()
        @error "Not opened: $(join(runs, ", "))" exception = (e, catch_backtrace())
        _status!("Not opened: " * _open_error_text(e, runs), :error)
        load_btn.buttoncolor[] = :lightcoral
        return nothing
    end
    load_btn.buttoncolor[] = :lightgreen
    force_simulation()   # (nothing is computed: the stored runs are shown)
    # (a run or drawing that reported a problem keeps its message)
    if w[:status_color][] == STATUS_COLORS[:ok]
        names = isempty(manager.opened_labels) ? "" : " (" * _short(join(string.(manager.opened_labels), ", "), 60) * ")"
        _status!("Opened $(length(runs)) stored run$(length(runs) == 1 ? "" : "s") as one configuration$names; " *
                 "computing is off for them.", :ok)
    end
    return nothing
end

"""
    FILE_DIALOG

The function *Browse…* calls to choose a file when the window isn't shown in a browser: it returns a path, `""` if
nothing was chosen, or `nothing` if no dialog could be shown. By default `_system_file_dialog`; replaceable, e.g. in
tests or for another dialog package. In a browser (WGLMakie) *Browse…* opens the browser's file picker instead and
uploads the file (`receive_upload!`).
"""
const FILE_DIALOG = Ref{Function}(() -> _system_file_dialog())

_has_desktop() = Sys.isapple() || Sys.iswindows() || haskey(ENV, "DISPLAY") || haskey(ENV, "WAYLAND_DISPLAY")

"""
    _system_file_dialog() -> Union{String, Nothing}

Opens the operating system's file dialog with the command-line tools it brings: `osascript` on macOS, PowerShell on
Windows, `zenity` or `kdialog` on Linux. Returns the chosen path, `""` if the dialog was cancelled, or `nothing` (with
a status message) if there is no dialog: no desktop or no tool found.
"""
function _system_file_dialog()
    if !_has_desktop()
        _status!("No file dialog: the computer running Julia has no desktop. Type the path, or open the studio in a " *
                 "browser (WGLMakie) to upload the file.", :warn)
        return nothing
    end
    prompt = "Open a PDEStudio configuration (state file .toml/.csv, or Julia file) or a stored run (.jld2)"
    cmd = if Sys.isapple()
        `osascript -e "POSIX path of (choose file with prompt \"$prompt\")"`
    elseif Sys.iswindows()
        `powershell -NoProfile -STA -Command "Add-Type -AssemblyName System.Windows.Forms; \$d = New-Object System.Windows.Forms.OpenFileDialog; \$d.Title = '$prompt'; \$d.Filter = 'Configurations and runs (*.toml;*.csv;*.jl;*.jld2)|*.toml;*.csv;*.jl;*.jld2|All files (*.*)|*.*'; if (\$d.ShowDialog() -eq 'OK') { \$d.FileName }"`
    elseif !isnothing(Sys.which("zenity"))
        `zenity --file-selection --title=$prompt --file-filter=$("Configurations and runs | *.toml *.csv *.jl *.jld2") --file-filter=$("All files | *")`
    elseif !isnothing(Sys.which("kdialog"))
        `kdialog --title $prompt --getopenfilename $(pwd()) $("*.toml *.csv *.jl *.jld2")`
    else
        _status!("No file dialog found (on Linux it needs zenity or kdialog): type the path or drop the file.", :warn)
        return nothing
    end
    return String(strip(read(ignorestatus(cmd), String)))   # cancelling exits with an error status and no output
end

# Implemented by the WGLMakie extension for its screens (one per browser session showing the window):
# `_open_upload_picker` opens the browser's file picker (`false` if the screen can't), `_connect_browser_upload!`
# connects the picker and drag & drop to `receive_upload!` once per session.
_open_upload_picker(screen) = false
_connect_browser_upload!(screen) = nothing

"""
    upload_dir() -> String

Folder for files uploaded from a browser (`<save path>/Uploads`).
"""
upload_dir() = joinpath(get_save_path(), "Uploads")

const MAX_UPLOAD_BYTES = 20 * 1024^2

"""
    receive_upload!(files) -> Union{String, Nothing}

Stores files uploaded from a browser (*Browse…* or drag & drop with WGLMakie; `files` are `name => bytes` pairs) on
the computer running Julia and loads the configuration among them like the *Load* button: the CSV, or without a CSV
the Julia file that none of the other files mentions by name (the others are the helpers it includes). The files go together into `upload_dir()/<configuration name>/` (files of an earlier upload with
the same name are replaced): the files of the blueprint a CSV names (its source files and its `blueprint.csv`) into
the blueprint's folder there, where the loader looks for them, and the helpers a Julia file includes relative to
`@__DIR__` next to it. Returns the stored path of the configuration, or `nothing` (with a status message)
if the files contain no single configuration.

Run files (`.jld2`, stored runs) are not stored: the studio opens runs of its store only (`<save path>/data`), so an
uploaded run is opened from the store if the store holds the same file (same name and content), alone or together
with an exported CSV of stored runs (see `_handle_open_runs`); otherwise nothing is opened and the status line says
what to do on the computer running Julia. Returns the path of the first run in the store when only runs were uploaded.
"""
function receive_upload!(files::AbstractVector)
    names = [basename(replace(String(first(f)), '\\' => '/')) for f in files]   # never a path from the browser
    # (no names that are folders or drives, nor a configuration whose name has no stem: its folder would be the
    # uploads folder's parent)
    bad(n) = n in ("", ".", "..") || occursin(':', n) || first(splitext(n)) in ("", ".", "..")
    if isempty(files) || any(bad, names)
        _report(:warn, "Nothing was uploaded.")
        return nothing
    end
    big = findall(f -> length(last(f)) > MAX_UPLOAD_BYTES, files)
    if !isempty(big)   # (the page checks the size too; the server must not rely on it)
        _report(:warn, "Not uploaded: $(join(names[big], ", ")) exceeds $(MAX_UPLOAD_BYTES ÷ 2^20) MiB.")
        return nothing
    end
    ext(n) = lowercase(splitext(n)[2])
    # Run files (.jld2): the studio opens runs of its store only, and an upload doesn't become one (nothing is copied
    # into the data folder). A run the store holds with the same content is opened from the store.
    run_idx = findall(n -> ext(n) == ".jld2", names)
    stored_runs = String[]
    if !isempty(run_idx)
        data_dir = joinpath(get_save_path(), "data")
        for i in run_idx
            f = joinpath(data_dir, names[i])
            if isfile(f) && !islink(f) && filesize(f) == length(last(files[i])) && read(f) == last(files[i])
                push!(stored_runs, f)
            else
                @warn "Not opened: $(names[i]) is not a run of the store ($data_dir), and an upload doesn't become " *
                      "one (nothing is copied). On the computer running Julia set the save path to its store " *
                      "(set_save_path!) or bring it in with import_sim_data, then load it by its path."
                short = replace(names[i], r"^([0-9a-f]{8})[0-9a-f]{56}\.jld2$" => s"\1….jld2")
                _status!("Not opened: $short isn't a run of the store (uploads aren't copied in): import_sim_data or " *
                         "set_save_path! on the Julia computer, then load its path.", :warn)
                return nothing
            end
        end
        keep = setdiff(eachindex(files), run_idx)
        if isempty(keep)
            manager.pending_code_load = ""
            _show_editor_text!(manager.widgets[:export_text], join(stored_runs, "; "))
            _handle_open_runs(stored_runs)
            return first(stored_runs)
        end
        files, names = files[keep], names[keep]
    end
    # (state files; `blueprint.csv` belongs to a blueprint folder)
    csvs = findall(n -> _is_state_path(n) && n != _BLUEPRINT_FILE, names)
    # without a CSV: the Julia file none of the other files mentions (those are the helpers it includes)
    mentioned(i) = any(j -> j != i && occursin(names[i], String(copy(last(files[j])))), eachindex(files))
    jls = filter(i -> ext(names[i]) == ".jl" && !mentioned(i), eachindex(names))
    main = length(csvs) == 1 ? only(csvs) : isempty(csvs) && length(jls) == 1 ? only(jls) : nothing
    if isnothing(main)
        _report(:warn, "Upload one configuration: a state file, .toml or .csv (with its source files, if any) or a Julia file (with the " *
                       "files it includes); got $(join(names, ", ")).")
        return nothing
    end
    dir = joinpath(upload_dir(), splitext(names[main])[1])
    mkpath(dir)
    path = joinpath(dir, names[main])
    write(path, last(files[main]))
    # the files of the blueprint a CSV names go into its folder, where the loader looks (a browser sends file names
    # without their folders: the uploaded `blueprint.csv` says where each file belongs); other files next to the CSV
    placed = Dict{String, String}()
    if _is_state_path(names[main])
        folder = try
            _text_cell(last(_read_state(path)), "Metadata", "General", "blueprint")
        catch
            nothing
        end
        manifest = findfirst(==(_BLUEPRINT_FILE), names)
        if !isnothing(folder) && !isnothing(manifest) && !isabspath(folder) && !startswith(normpath(folder), "..") &&
           !occursin(':', folder) && !occursin(r"[/\\]", normpath(folder))
            target = joinpath(dir, normpath(folder), _BLUEPRINT_FILE)
            mkpath(dirname(target))
            write(target, last(files[manifest]))
            placed[_BLUEPRINT_FILE] = joinpath(normpath(folder), _BLUEPRINT_FILE)
            general = try
                get(get(first(_read_csv(target)), "Blueprint", Dict()), "General", Dict())
            catch
                Dict{String, Any}()
            end
            for key in ("sources", "files")
                listed = get(general, key, String[])
                for b in (listed isa AbstractVector ? listed : [listed])
                    rel = normpath(string(b))
                    (isabspath(rel) || startswith(rel, "..") || occursin(':', rel)) && continue
                    where_ = joinpath(normpath(folder), rel)
                    if haskey(placed, basename(rel)) && placed[basename(rel)] != where_
                        _report(:warn, "Not uploaded: the blueprint of $(names[main]) has two files named " *
                                       "$(basename(rel)) (in different folders), which an upload can't tell apart. " *
                                       "Copy the export and its blueprint folder to the computer running Julia instead.")
                        return nothing
                    end
                    placed[basename(rel)] = where_
                end
            end
        end
    end
    inside(p) = startswith(normpath(abspath(p)), normpath(abspath(dir)) * Base.Filesystem.path_separator)
    targets = [joinpath(dir, get(placed, name, name)) for name in names]
    if !all(inside, targets)
        _report(:warn, "Not uploaded: a file of $(names[main]) would be stored outside $(dir).")
        return nothing
    end
    for (i, f) in enumerate(files)
        i == main && continue
        mkpath(dirname(targets[i]))
        write(targets[i], last(f))
    end
    manager.pending_code_load = ""   # every upload asks for its own confirmation
    @info "Uploaded $(join(names, ", ")) to $dir"
    _show_editor_text!(manager.widgets[:export_text], path)
    isempty(stored_runs) ? _request_load(path) : _handle_open_runs(String[path; stored_runs])
    return path
end

# Browse…: chooses a file with `FILE_DIALOG` (in a task, so the window keeps drawing) and loads it like the Load button.
function _browse_for_config()
    fig = manager.master_fig
    if !isnothing(fig)   # shown in a browser: its file picker uploads the file (the newest session first)
        any(_open_upload_picker, Iterators.reverse(fig.scene.current_screens)) && return nothing
    end
    path = try
        FILE_DIALOG[]()
    catch e
        @error "The file dialog failed" exception = (e, catch_backtrace())
        _status!("The file dialog failed: $(_short(sprint(showerror, e), 80))", :error)
        nothing
    end
    isnothing(path) && return nothing
    if isempty(path)
        _status!("No file chosen.", :info)
        return nothing
    end
    _show_editor_text!(manager.widgets[:export_text], path)
    _request_load(path)
end

"""
    _setup_run_and_drop_interactions!(master_fig::Figure)

Connects the drag-and-drop file listener, the *Load* button (a path, or a file name searched for in the usual
folders) and *Browse…* (the file dialog) to the loaders (`_request_load`: CSV or Julia configuration files; files that
run code need a second click).
Also handles the staging logic: if a loaded file contains structural changes (like an increase in allowed dimensions or
parameter sliders), it temporarily stores the configuration, turns the execution buttons orange, and completely
rebuilds the UI via `launch_plotter()` upon the next "Run" click.
"""
function _setup_run_and_drop_interactions!(master_fig::Figure)
    load_btn = manager.widgets[:load_config_button]
    run_btn  = manager.widgets[:run_button]
    path_box = manager.widgets[:export_text]

    manager.listeners[:Drag_Drop] = on(events(master_fig.scene).dropped_files) do files
        isempty(files) && return
        if any(_is_run_file, files)   # stored runs (with the exported CSV that shows them)
            _show_editor_text!(path_box, join(files, "; "))
            _handle_open_runs(String[String(f) for f in files])
            return
        end
        path = files[1]
        if !any(ext -> endswith(lowercase(path), ext), (".toml", ".csv", ".jl"))
            _report(:warn, "Only state files (.toml, .csv), Julia (.jl) configuration files and stored runs (.jld2) " *
                           "can be loaded, not $(basename(path)).")
            return
        end
        _show_editor_text!(path_box, path)
        _request_load(path)
    end

    # Browsers showing the window (WGLMakie) get the upload picker and drag & drop once their session is ready.
    manager.listeners[:Browser_Upload] = on(events(master_fig.scene).tick) do _
        foreach(_connect_browser_upload!, master_fig.scene.current_screens)
    end

    manager.listeners[:Load_Click] = on(load_btn.clicks) do _
        path = _box_text(path_box)
        if isempty(path)
            _report(:warn, "Enter a path or file name in the Name / path box first (or use Browse…).")
            return
        end
        # (stored runs: run files by path or by name in the store, separated by `;`, with an exported CSV of them)
        items = filter(!isempty, String.(strip.(split(path, ';'))))
        if any(_is_run_file, items)
            _handle_open_runs(String[_is_run_file(p) ? _run_file_path(p) : something(find_config_csv(p), p) for p in items])
            return
        end
        found = find_config_csv(path)
        if isnothing(found)
            _report(:warn, "Configuration file '$path' not found.")
            return
        end
        _request_load(found)
    end

    manager.listeners[:Browse_Click] = on(_ -> (@async _browse_for_config()), manager.widgets[:browse_button].clicks)

    manager.listeners[:Run_Click] = on(run_btn.clicks) do _
        if !isnothing(manager.pending_domain)
            # The data needs more dimensions (see `simulation_trigger`): rebuild the window with them and run again.
            domain, config = manager.pending_domain, manager.active_config
            manager.pending_domain = nothing
            Base.invokelatest() do
                _allow_dims_of!(domain)
                fig = launch_plotter()
                _in_browser() || display(fig)   # (a served window is shown by the page)
                set_sim_config!(config; snapshot = false, copy_config = false, keep_blueprint = true)   # (the studio's own configuration again)
                force_simulation()
            end
            return
        end

        if !isnothing(manager.csv_cache)
            @info "Structural rebuild initiated. Relaunching UI..."
            
            # 1. Extract the staging area
            staged = manager.csv_cache
            manager.csv_cache = nothing
            
            # 2. Apply structural limits globally
            manager.allowed_dims = staged.dims
            manager.max_params = staged.max_params
            _sync_resolution_dims!()
            
            # 3. Physically relaunch UI (and display it safely if using GLMakie),
            #    then apply the cached configuration to the NEW widgets and run it.
            Base.invokelatest() do
                fig = launch_plotter()
                _in_browser() || display(fig)   # (a served window is shown by the page)
                load_and_apply_csv!(staged.parsed, staged.raw; config = staged.config, sources = staged.sources,
                                    blueprint = get(staged, :blueprint, nothing))
                force_simulation()
            end
            return
        end
        
        manager.flags[:Simulation][] = false
        manager.flags[:Layout][] = false
        manager.flags[:Plot][] = false
        manager.triggers[:Simulation][] += 1
        return
    end
end

# ------------------------------------------------------------------------------
# The data behind the plot styles (Eulerian grids or Lagrangian particles), switched live
# ------------------------------------------------------------------------------

# The plot styles of a mode
_mode_styles(mode::Symbol) = Symbol[o[2] for opts in values(mode === :eulerian ? EULERIAN_PLOT_STYLE_OPTIONS :
                                                                                  LAGRANGIAN_PLOT_STYLE_OPTIONS) for o in opts]

const _MODE_LISTENERS = (:Eulerian_Chain_A, :Eulerian_Chain_B, :Eulerian_Style_Change,
                         :Lagrangian_Chain_A, :Lagrangian_Chain_B, :Lagrangian_Style_Change, :Chain_C)

"""
    _switch_mode!(mode)

Applies a new mode (the listener of `manager.mode`): choosing a particle style or another style switches between
Lagrangian and Eulerian data (`_set_public_style!`, [`set_mode!`](@ref)). Works on the open window: drops the data,
plot caches and allowed styles of the old mode, takes the plot style from the layout options if the new mode has it
(otherwise its default), rewires the menu cascades of the mode on the existing widgets and runs the bound
configuration again if its plots were shown (cached), which loads the data for the new mode and rebuilds them.
"""
function _switch_mode!(mode::Symbol)
    shown = !isempty(manager.plot_data[])
    empty!(manager.plot_data[])
    empty!(manager.caches)
    empty!(manager.allowed_styles)
    style = get(manager.layout_cache, :plot_style, :none)
    style isa Symbol && _style_mode(style) === mode && _base_style(style) in _mode_styles(mode) ||
        (style = get_base_layout_options()[:plot_style])
    manager.layout_cache[:plot_style] = style
    style = _base_style(style)
    manager.is_open || return nothing

    for k in _MODE_LISTENERS
        haskey(manager.listeners, k) || continue
        l = manager.listeners[k]
        l isa Vector ? foreach(off, l) : off(l)
        delete!(manager.listeners, k)
    end
    w = manager.widgets
    _set_style!(w[:plot_style], style)
    _setup_chain_A!(Val(mode))
    _setup_chain_B!(Val(mode))
    _setup_chain_C!(Val(mode))
    _render_editor!()

    name = mode === :eulerian ? "grid styles: the data is shown on a grid" : "particle styles: the data is shown as particles"
    config = manager.active_config
    if !shown || isnothing(config) || isnothing(_template_data(config))
        _status!("$(uppercasefirst(name)).", :ok)
    else
        force_simulation()   # cached: reloads the data for the new mode
        isempty(manager.plot_data[]) || _status!("$(uppercasefirst(name)) (converted where needed).", :ok)
    end
    return nothing
end

# ------------------------------------------------------------------------------
# Status line
# ------------------------------------------------------------------------------

const STATUS_COLORS = Dict(:info => RGBf(0.25, 0.25, 0.25), :ok => RGBf(0.0, 0.45, 0.15),
                           :warn => RGBf(0.8, 0.4, 0.0), :error => RGBf(0.8, 0.1, 0.1))
const STATUS_LINE_CHARS = 76   # characters per line of the status line (two lines)

"""
    _status!(msg, level = :info)

Shows `msg` in the status line below the tabs (`level`: `:info`, `:ok`, `:warn` or `:error`, which sets the colour).
Long messages are wrapped at a space and shortened to two lines. A no-op without an open window.
"""
function _status!(msg::AbstractString, level::Symbol = :info)
    w = manager.widgets
    haskey(w, :status) || return nothing
    w[:status_color][] = get(STATUS_COLORS, level, STATUS_COLORS[:info])
    w[:status][] = _wrap_status(replace(String(msg), '\n' => ' '))
    return nothing
end

# Breaks a message into at most two lines of `STATUS_LINE_CHARS` (Makie's own word wrap centres the text).
function _wrap_status(text::String)
    n = STATUS_LINE_CHARS
    length(text) <= n && return text
    # a character index (`findlast` on the string gives a byte index, wrong after multibyte characters such as → or ü)
    cut = something(findlast(==(' '), collect(first(text, n + 1))), n + 1)
    line1, rest = rstrip(first(text, cut - 1)), lstrip(text[nextind(text, 0, cut):end])
    length(rest) > n && (rest = first(rest, n - 1) * "…")
    return line1 * "\n" * rest
end

# Logs a message and shows it in the status line.
function _report(level::Symbol, msg::AbstractString)
    if level === :error
        @error msg
    elseif level === :warn
        @warn msg
    else
        @info msg
    end
    _status!(msg, level)
    return nothing
end

# Writes the state file that belongs to an export (its state and provenance; TOML or CSV by `DEFAULT_STATE_FORMAT`).
# If that fails, the export is incomplete: the files written so far stay, the status line is an error that names them
# and the reason (`manager.export_error` holds it for `studio_export`). Returns whether the state file was written.
function _export_csv!(base_name::AbstractString, dir::AbstractString, metadata::Dict)
    save_params_to_csv(base_name, dir, metadata) && (push!(manager.last_export, _LAST_STATE_FILE[]); return true)
    written = join(basename.(manager.last_export), ", ")
    manager.export_error = "Export incomplete: $written written, but its state file ($(uppercase(string(_default_state_format()))): " *
                           "the configuration) was not: " *
                           _LAST_CSV_ERROR[]
    _report(:error, manager.export_error)
    return false
end

# Shortens a value for a status message.
_short(s::AbstractString, n::Int = 40) = length(s) > n ? first(s, n - 1) * "…" : s

# The Data buttons of the Files tab show the session settings (`set_compute!`, `set_error_field!`)
function _sync_data_buttons!()
    w = manager.widgets
    if haskey(w, :compute_button)
        w[:compute_button].label[] = "Compute: " * (_COMPUTE[] ? "on" : "off")
        w[:compute_button].buttoncolor[] = _COMPUTE[] ? RGBf(0.94, 0.94, 0.94) : :lightyellow
    end
    haskey(w, :error_field_button) && (w[:error_field_button].label[] = "u − u_ref: " * (_ERROR_FIELD[] ? "on" : "off"))
    return nothing
end

# The status line after a run, `(message, level)`: what ran, was cached or failed, from the `RunSummary` of PDEStudioCore
# (older versions return nothing: then only the time)
# A run by its swept values (and method): `N = 640, ε = 1e-3`
function _run_label(p::AbstractDict)
    config = manager.active_config
    keys_ = isnothing(config) ? Symbol[] : sort!([k for k in keys(config.varied) if haskey(p, k)], by = string)
    text = join(("$(frontend_key(k)) = $(_fmt_value(p[k]))" for k in keys_), ", ")
    # (the method: the one whose own parameters the run has)
    m = isnothing(config) ? nothing : findfirst(mp -> !isempty(mp) && all(k -> haskey(p, k) && isequal(p[k], mp[k]), keys(mp)), config.methods)
    isempty(text) && (text = _short(join(("$k = $(_fmt_value(v))" for (k, v) in sort!(collect(p), by = first)), ", "), 60))
    return isnothing(m) ? text : "$text ($(frontend_key(m)))"
end

function _run_status(summary, elapsed::Real, n_methods::Integer)
    if hasproperty(summary, :dry_run) && summary.dry_run   # (set_compute!(false))
        missing_runs = length(summary.ran)
        msg = isempty(manager.opened_files) ?
              "Not computed (set_compute!(false)): $(length(summary.tasks)) runs, $(length(summary.cached)) stored" :
              "Stored runs, computing off: $(length(summary.tasks)) runs, $(length(summary.cached)) shown"
        missing_runs == 0 && return (msg * ".", :ok)
        return (msg * ", $missing_runs missing (gaps in the plots): " * _short(join(_run_label.(summary.ran), "; "), 120) *
                " (studio_state().missing_runs)", :warn)
    end
    head = "Simulation finished in $(round(elapsed, digits = 1)) s"
    all(p -> hasproperty(summary, p), (:tasks, :ran, :cached, :failed)) || return ("$head ($n_methods methods).", :ok)
    n(field) = hasproperty(summary, field) ? length(getproperty(summary, field)) : 0
    n(:tasks) == 0 && return ("$head: no numerical runs (references only).", :ok)
    parts = ["$(n(:ran)) ran", "$(n(:cached)) cached"]
    n(:empty) > 0 && push!(parts, "$(n(:empty)) without output")
    n(:failed) > 0 && push!(parts, "$(n(:failed)) failed")
    msg = "$head: $(n(:tasks)) runs, $(join(parts, ", "))"
    n(:changed) > 0 && (msg *= "; $(n(:changed)) made with earlier source code (kept)")
    later = n(:stats_failed) + n(:postprocessing_failed)
    later > 0 && (msg *= "; $later statistics / post-processing step(s) failed")
    outdated = hasproperty(summary, :postprocessing) ? get(summary.postprocessing, :outdated, 0) : 0
    outdated > 0 && (msg *= "; $outdated post-processed by another version of the post-processor (kept, see the log)")
    first_error = n(:failed) > 0 ? last(first(summary.failed)) :
                  n(:stats_failed) > 0 ? last(first(summary.stats_failed)) :
                  n(:postprocessing_failed) > 0 ? last(first(summary.postprocessing_failed)) : nothing
    isnothing(first_error) || (msg *= ". First error: $(_short(string(first_error), 90))")
    # (results of earlier source code are kept on purpose, e.g. after editing a config: noted, not a warning)
    return msg * ".", (n(:failed) + n(:empty) + later + outdated == 0 ? :ok : :warn)
end

# ------------------------------------------------------------------------------
# Fixed widgets: placing, hiding and parking
# ------------------------------------------------------------------------------

# Draws or hides a block, or every block of a layout. Hidden Makie blocks still react to the mouse where they were
# (buttons, sliders and toggles hit-test their bounding box), which is why `_park!` also moves them off-screen.
function _set_item_visible!(gl::GridLayout, visible::Bool)
    for c in Makie.GridLayoutBase.contents(gl)
        _set_item_visible!(c, visible)
    end
    return nothing
end
function _set_item_visible!(b::Makie.Block, visible::Bool)
    visible || _release_block!(b)
    b.blockscene.visible[] == visible || (b.blockscene.visible[] = visible)
    return nothing
end
_set_item_visible!(_, ::Bool) = nothing

# Closes an open dropdown and drops the keyboard focus, so nothing hidden keeps listening.
_release_block!(b) = nothing
_release_block!(m::Menu) = (m.is_open[] && (m.is_open[] = false); nothing)
_release_block!(t::Textbox) = (t.focused[] && Makie.defocus!(t); nothing)

# Whether a block or layout sits exactly in `parent[row, cols]`.
function _is_at(item, parent::GridLayout, row::Int, cols)
    gc = Makie.GridLayoutBase.gridcontent(item)
    return !isnothing(gc) && gc.parent === parent && gc.span.rows == row:row && gc.span.cols == (cols isa Int ? (cols:cols) : cols)
end

# Places a block or layout in `parent[row, cols]` (moving it only if it isn't there yet) and draws it.
function _place!(item, parent::GridLayout, row::Int, cols)
    _is_at(item, parent, row, cols) || (parent[row, cols] = item)
    _set_item_visible!(item, true)
    return nothing
end

# Hides a block or layout and moves it to the layout outside the figure, where it can't be seen or clicked. Every
# item has its own slot there, so parking it again doesn't move anything.
function _park!(item)
    park = manager.panel_park
    isnothing(park) && return nothing
    _set_item_visible!(item, false)
    slot = get!(manager.park_slots, objectid(item), length(manager.park_slots) + 1)
    _is_at(item, park, 1, slot) || (park[1, slot] = item)
    return nothing
end

# Removes empty rows at the end of a layout. An empty row has no natural height, so the layout would give it a
# share of the space and squeeze the others.
function _trim_rows!(gl::GridLayout)
    GLB = Makie.GridLayoutBase
    while GLB.nrows(gl) > 1 && !any(c -> GLB.lastrow(gl) in c.span.rows, gl.content)
        GLB.deleterow!(gl, GLB.lastrow(gl))
    end
    return nothing
end

# Places the shown `items` in the cells 1, 2, … of `gl` (row by row, `ncols` per row), parks the others and drops
# the empty rows at the end.
function _pack!(gl::GridLayout, items, shown; ncols::Int = 1, gap = nothing)
    n = 0
    for (item, s) in zip(items, shown)
        if s
            n += 1
            _place!(item, gl, (n - 1) ÷ ncols + 1, (n - 1) % ncols + 1)
        else
            _park!(item)
        end
    end
    _trim_rows!(gl)
    !isnothing(gap) && size(gl)[1] > 1 && rowgap!(gl, gap)
    return nothing
end

"""
    _sync_slider_rows!()

Shows the slider rows that have a choice to make (more than one position) and parks the others: unused parameter
sliders, dimensions on a plot axis or not present in the data. The shown rows are packed to the top of the slider
area, which keeps its height.
"""
function _sync_slider_rows!()
    haskey(manager.panels, :sliders) || return nothing
    keys = filter(k -> haskey(manager.widgets, k), _slider_keys())
    rows = [manager.panels[Symbol("slider_row_", k)] for k in keys]
    _pack!(manager.panels[:sliders], rows, [length(manager.widgets[k].range[]) > 1 for k in keys]; gap = SLIDER_ROWGAP)
    return nothing
end

# ------------------------------------------------------------------------------
# Control tabs
# ------------------------------------------------------------------------------

"""
    show_tab!(tab::Symbol)

Selects a tab of the control panel (`:plot`, `:methods`, `:shared`, `:ui`, `:files`, `:advanced`). The panels of
the tab (`TAB_PANELS`) are placed in the tab area and drawn; every other panel is hidden and parked in a layout
outside the figure, where it can't be clicked. Widgets are never deleted or recreated. The editor tabs show the
editor page last opened in their category (see `show_editor_page!`). A no-op
without an open window.
"""
function show_tab!(tab::Symbol)
    haskey(TAB_PANELS, tab) || throw(ArgumentError("unknown tab :$tab (tabs: $(join(CONTROL_TABS, ", ")))"))
    area = manager.tab_area
    (isnothing(area) || isnothing(manager.panel_park)) && return nothing

    shown = _tab_panels(tab)
    names = [shown...; [n for n in TAB_PANEL_NAMES if !(n in shown)]]
    _pack!(area, [manager.panels[n] for n in names], [n in shown for n in names]; gap = TAB_ROWGAP)

    for t in CONTROL_TABS
        btn = get(manager.widgets, Symbol("tab_", t), nothing)
        isnothing(btn) && continue
        active = t === tab
        btn.buttoncolor[]        = active ? RGBf(0.25, 0.41, 0.88) : RGBf(0.92, 0.92, 0.92)
        btn.buttoncolor_hover[]  = active ? RGBf(0.39, 0.58, 0.93) : RGBf(0.85, 0.85, 0.85)
        btn.buttoncolor_active[] = active ? RGBf(0.25, 0.41, 0.88) : RGBf(0.75, 0.75, 0.75)
        btn.labelcolor[] = btn.labelcolor_hover[] = btn.labelcolor_active[] = active ? :white : :black
    end

    manager.active_tab[] === tab || (manager.active_tab[] = tab)
    _render_editor!()
    return nothing
end

# The panels a tab shows: the Files and Plot tabs show the editor while one of their pages is open.
_tab_panels(tab) = haskey(TAB_EDITOR_PAGES, tab) && _editor_tab(tab) ? (:editor,) : TAB_PANELS[tab]

# Whether a tab shows the editor: the editor tabs, and the Files / Plot tab with a page open (`TAB_EDITOR_PAGES`).
_editor_tab(tab) = tab in EDITOR_TABS ||
                   (haskey(TAB_EDITOR_PAGES, tab) && first(get(manager.editor_view, tab, (nothing, 1))) in TAB_EDITOR_PAGES[tab])

# The mode of the editor page shown in the active tab (see `_editor_mode`), or `nothing`.
function _active_editor_mode()
    tab = manager.active_tab[]
    _editor_tab(tab) || return nothing
    return _editor_mode(tab, first(_view(tab)))
end

# The page (scope, page number) shown in a tab; the Shared tab has only one page.
_default_scope(tab) = tab === :shared ? :shared : nothing
_view(tab) = get(manager.editor_view, tab, (_default_scope(tab), 1))

"""
    _setup_tab_interactions!()

Connects the tab buttons to `show_tab!`.
"""
function _setup_tab_interactions!()
    for tab in CONTROL_TABS
        btn = manager.widgets[Symbol("tab_", tab)]
        manager.listeners[Symbol("Tab_", tab)] = on(_ -> show_tab!(tab), btn.clicks)
    end
    return nothing
end

# ------------------------------------------------------------------------------
# Editor pages
# ------------------------------------------------------------------------------

# The dictionary (or dictionary-like view) the editor edits for a category and scope.
function _editor_target(cat, scope)
    if cat === :simulation   # the Shared tab and the method pages of the Methods tab
        config = manager.active_config
        isnothing(config) && return nothing
        scope === :shared && return config.shared
        return get(config.methods, scope, nothing)
    elseif cat === :ui
        return get(manager.ui, _ui_template_scope(scope), nothing)   # a plot type's page edits `plot_style`
    elseif cat === :labels
        return scope === :values ? _value_label_target() : manager.labels
    end
    return nothing
end

# The names of the swept values (`set_value_label!`) as an editor target: `(parameter => value) => name` for the named
# ones; the page lists every swept value (see `_editor_keys`), unnamed ones show `<empty>`
function _value_label_target()
    target = Dict{Pair{Symbol, Any}, String}((Pair{Symbol, Any}(p, v) => n) for (p, names) in manager.value_labels for (v, n) in names)
    for row in _editor_keys(:labels, :values)   # (a joint sweep's row shows its first entry: the name is stored under the tuple)
        name = _value_label(row.first, row.second)
        isnothing(name) || (target[row] = name)
    end
    return target
end

# The key under which the name of the swept value `v` of `p` is stored: for a joint sweep its tuple (as
# `set_value_label!` is documented to take it), also when the row shows its first entry
function _value_name_key(p::Symbol, v)
    _is_joint_key(p) || return v
    raw = _joint_raw(p, v)
    return isnothing(raw) ? v : raw
end

# Names the swept value `key` (`parameter => value`, a row of Labels → Swept Values) as `set_value_label!` does; an
# empty `name` removes its name (`default` and `<empty>` in the editor)
function _set_value_name!(key::Pair, name::AbstractString)
    p, v = key
    k = _value_name_key(p, v)
    if isempty(name)
        names = get(manager.value_labels, p, nothing)
        isnothing(names) || (delete!(names, k); delete!(names, v); isempty(names) && delete!(manager.value_labels, p))
    else
        names = get(manager.value_labels, p, nothing)
        isnothing(names) || k == v || delete!(names, v)   # (a name once stored under the shown entry)
        set_value_label!(p, k => name)
    end
    return nothing
end

_editor_display(v) = isnothing(v) ? "none" : val2str(v)

# The text the editor shows for `target[key]`.
function _editor_text(target, key)
    v = target[key]
    # a text that applying its shown form would change (surrounding spaces or quotes) is shown in quotes, which the
    # parser takes off again (`_parse_editor_input`); the labels pages take their text as typed
    (v isa AbstractString && !(valtype(target) <: AbstractString) && !isempty(v) && (strip(v) != v || (startswith(v, '"') && endswith(v, '"')) ||
                                                                                       strip(v) == "<empty>")) && return "\"" * v * "\""
    return _editor_display(v)
end

# The size of the exported axes in the status line, when `axis_size` sets it: " (axis 8.50 × 6.00 cm)"
function _axis_size_note()
    isempty(get(manager.ui[:export], :axis_size, Any[])) && return ""
    isempty(manager.last_export_axes) && return ""
    w, h = first(manager.last_export_axes)
    return " (axis $(_fmt_cm(w)) × $(_fmt_cm(h)) cm)"
end

# Shows `s` in the editor's text box as its current (stored) value. Makie draws a displayed string that differs
# from the stored one in the placeholder colour, so values set only through `displayed_string` looked like
# placeholders. `stored_string.val` is set without notifying, so the text is not re-applied as an edit.
function _show_editor_text!(tb, s::AbstractString)
    tb.stored_string.val = String(s)
    tb.displayed_string[] = String(s)
    return nothing
end

# UI options the renderer can't draw with every value are validated when edited: an invalid colour, an empty list of
# colours / markers / line styles, a colour range that isn't `[]` or `[lo, hi]` or fewer than 2 contour levels would
# only fail later, inside the render loop. Returns `nothing` for a valid value, otherwise what a valid one is.
const _COLOR_UI_KEYS = (:color, :colors)
function _invalid_ui_reason(key::Symbol, val)
    key in _COLOR_UI_KEYS && !_valid_color(val) && return "colour (e.g. :red, \"#1f77b4\" or (:blue, 0.5))"
    key === :colors && (val isa AbstractVector && isempty(val)) && return "list of colours (at least one)"
    key === :color_map && !_valid_colormap(val) && return "colormap (e.g. :viridis)"
    key in (:markers, :line_styles) && !(val isa AbstractVector && !isempty(val)) &&
        return "list of $(key === :markers ? "markers" : "line styles") (at least one, e.g. [:circle, :rect])"
    key === :line_styles && val isa AbstractVector && !all(_valid_line_style, val) &&
        return "list of line styles (:solid, :dash, :dot, :dashdot, :dashdotdot, optionally with :dense or :loose as (:dash, :dense))"
    key === :line_style && !_valid_line_style(val) &&
        return "line style (:solid, :dash, :dot, :dashdot, :dashdotdot, optionally with :dense or :loose as (:dash, :dense))"
    key in (:line_width, :marker_size) && !(val isa Real && isfinite(val) && val >= 0) &&
        return "$(key === :line_width ? "line width" : "marker size") (a number ≥ 0)"
    key === :color_range && !(val isa Union{AbstractVector, Tuple} && (isempty(val) || (length(val) == 2 &&
                               all(v -> v isa Real && isfinite(v), val) && val[1] < val[2]))) &&
        return "colour range: [] (automatic) or [lo, hi] with lo < hi"
    key === :levels && !(val isa Integer && val >= 2) && return "number of contour levels (an integer ≥ 2)"
    key === :marker_unit && !(val in (:px, :spacing)) && return "marker unit: :px (pixels) or :spacing (particle spacings)"
    key === :clip_axis && !(val isa Symbol) && return "clip axis: :none or a dimension of the particles (e.g. :x, :y, :z)"
    key === :clip_side && !(val in (:below, :above)) && return "clip side: :below or :above (the particles kept)"
    key === :clip_value && !(val isa Real && !(val isa Bool) && isfinite(val)) && return "clip position (a number)"
    key === :clip_thickness && !(val isa Real && !(val isa Bool) && isfinite(val) && val >= 0) &&
        return "slab thickness (a number ≥ 0; 0: a plane, the side is kept)"
    key in (:x_lims, :y_lims) && !(val isa Union{AbstractVector, Tuple} && (isempty(val) || (length(val) == 2 &&
                                   all(v -> v isa Real && isfinite(v), val) && val[1] < val[2]))) &&
        return "range of the inset: [] (none) or [lo, hi] with lo < hi"
    key === :lims && !(val isa Union{AbstractVector, Tuple} && (isempty(val) || _valid_lims(val))) &&
        return "range of the axis: [] (automatic) or [lo, hi] with two different finite numbers"
    key === :transform && !(val isa Symbol && val in CURVE_TRANSFORMS) &&
        return "transform of the 1D curves: " * join(repr.(CURVE_TRANSFORMS), ", ")
    key === :transform_reference && !(val isa Symbol) && return "method of :ratio_to (a name, e.g. :upwind; :none for none)"
    key === :linthresh && !(val isa Real && !(val isa Bool) && isfinite(val) && val >= 0) &&
        return "linear range of the symlog scale (a number > 0, or 0 for automatic: the smallest non-zero magnitude drawn)"
    key === :log_floor && !(val isa Real && !(val isa Bool) && isfinite(val) && val >= 0) &&
        return "floor of the log scale (a number > 0, or 0 for none)"
    key === :aspect && !(val in ASPECT_MODES) && return "aspect of the 2D plots: :auto or :equal"
    key === :tick_format && !_valid_tick_format(val) &&
        return "tick format: \"default\" or a format string for numbers, e.g. \"{:.2f}\" or \"{:.1e}\" (a brace " *
               "opens a field, written {} or {:spec}; whole-number specs such as {:d} fail on fractional ticks)"
    key === :ticks && !(val isa Union{AbstractVector, Tuple} && all(_finite_tick, val)) &&
        return "list of tick values: [] (automatic) or finite numbers, e.g. [0.01, 0.1, 1, 1000]"
    key === :tick_labels && !(val isa AbstractDict && all(kv -> _finite_tick(first(kv)) && last(kv) isa AbstractString, val)) &&
        return "texts of tick values: Dict(value => \"text\"), e.g. Dict(1000 => \"∞\") (math in dollar signs; empty: none)"
    key === :position && !(val in keys(_INSET_ALIGN)) && return "corner of the inset: :rt, :lt, :rb or :lb"
    key === :size && !(val isa Real && 0.1 <= val <= 0.9) && return "size of the inset: a fraction of the subplot from 0.1 to 0.9"
    key === :plot && !(val isa Integer && val >= 1) && return "subplot number (1, 2, …)"
    key === :more_insets && !_valid_insets(val) &&
        return "list of insets: (x_lo, x_hi, y_lo, y_hi), optionally followed by the corner, size and subplot, e.g. [(0.1, 0.3, 2.0, 3.0, :lt)]"
    key === :data && !_valid_series_data(val) && return "series: Dict(\"label\" => [(x, u), …]) with numbers"
    key === :series_colors && !(val isa AbstractDict && all(v -> v isa Symbol || _valid_color(v), values(val))) &&
        return "colours of series: Dict(\"label\" => colour or method name), e.g. Dict(\"Euler\" => :upwind, \"paper\" => :black)"
    key === :series_styles && !_valid_series_styles(val) &&
        return "looks of series: Dict(\"label\" => Dict(:style => :markers, :marker => :rect, :marker_size => 12, " *
               ":line_style => :solid, :line_width => 1.5)), each entry optional (:style: :lines, :markers or :markers_lines)"
    key === :series_errors && !_valid_series_errors(val) &&
        return "error bars of series: Dict(\"label\" => [(down, up), …]), one pair of numbers ≥ 0 per point"
    key === :series_order && !_valid_series_order(val) &&
        return "order of series: a list of labels, e.g. [\"paper\", \"fit\"] (series it doesn't list follow alphabetically)"
    key in (:csv_x, :csv_y, :csv_group) && !(val isa AbstractString) && return "column name (text; empty: the first numbers)"
    key === :csv_errors && !(val isa AbstractString && length(_csv_column_names(val)) <= 2) &&
        return "error column(s): one column name, or two (\"low, high\"); empty: none"
    if key === :font
        val isa AbstractString || return "font (a name in quotes, the path of a font file, or \"default\")"
        fonts = _resolve_font(val)
        return fonts isa AbstractString ? fonts : nothing
    end
    key === :axis_size && isnothing(_axis_size_units(val)) &&
        return "axis size: [] (the window's Plot Width and Height), (width, height, unit) or (width, unit) with " *
               "positive numbers and a unit of $(join(repr.(_LENGTH_UNIT_ORDER), ", ")), e.g. (8.5, 6.0, :cm)"
    key in (:animation_FPS, :animation_time, :dpi) && !(val isa Real && isfinite(val) && val > 0) &&
        return "$(key === :animation_FPS ? "frame rate" : key === :dpi ? "resolution" : "duration") (a positive number)"
    return nothing
end
# Whether Makie draws `x` as a line style (an unknown name, e.g. `:wavy`, makes every snapshot and export fail)
function _valid_line_style(x)
    x isa AbstractVector && isempty(x) && return false
    try
        Base.CoreLogging.with_logger(() -> Makie.convert_attribute(x, Makie.key"linestyle"()), Base.CoreLogging.NullLogger())
        return true
    catch
        return false
    end
end
_valid_ui_value(key::Symbol, val) = isnothing(_invalid_ui_reason(key, val))

# Lengths of the export (`export.axis_size`): Makie's unit is the pixel of a 96-dpi screen, 1/96 inch; CairoMakie writes
# it as 0.75 pt in PDF/SVG/EPS (its `pt_per_unit`) and as `dpi / 96` pixels in PNG/JPEG (`px_per_unit`).
const _LENGTH_UNITS = Dict{Symbol, Float64}(:cm => 96 / 2.54, :mm => 96 / 25.4, :in => 96.0, :pt => 96 / 72, :px => 1.0)
const _LENGTH_UNIT_ORDER = (:cm, :mm, :in, :pt, :px)

# `axis_size` in units: `()` for [] (the window's size), `(width, height)` or `(width, nothing)` (the height keeps the
# window's ratio); `nothing` for an invalid value
function _axis_size_units(val)
    val isa Union{AbstractVector, Tuple} || return nothing
    isempty(val) && return ()
    length(val) in (2, 3) || return nothing
    unit = val[end] isa AbstractString ? Symbol(lowercase(val[end])) : val[end]
    (unit isa Symbol && haskey(_LENGTH_UNITS, unit)) || return nothing
    nums = val[1:end-1]
    all(v -> v isa Real && !(v isa Bool) && isfinite(v) && v > 0, nums) || return nothing
    f = _LENGTH_UNITS[unit]
    return (Float64(nums[1]) * f, length(nums) == 2 ? Float64(nums[2]) * f : nothing)
end

# The size of each axis (plot area) in units: the export's `axis_size` while an export figure is built, else the
# window's Plot Width and Height
function _plot_size()
    isnothing(manager.export_axis_px) || return manager.export_axis_px
    w = manager.widgets
    pw = haskey(w, :plot_width) ? w[:plot_width].selection[] : get(manager.layout_cache, :plot_width, 500)
    ph = haskey(w, :plot_height) ? w[:plot_height].selection[] : get(manager.layout_cache, :plot_height, 400)
    return Float64(pw), Float64(ph)
end

# The export's axis size in units for the window's axis size `(pw, ph)`, or `nothing` for the window's size
function _export_axis_px(val, (pw, ph) = _plot_size())
    s = _axis_size_units(val)
    (isnothing(s) || isempty(s)) && return nothing
    w, h = s
    return (w, something(h, w * ph / pw))
end

_fmt_cm(u) = @sprintf("%.2f", u / _LENGTH_UNITS[:cm])

# `more_insets` of the Zoom Inset page: each `(x_lo, x_hi, y_lo, y_hi)`, optionally followed by the corner, the size and
# the subplot (the page's `position`, `size` and `plot` otherwise)
function _valid_inset_entry(e)
    (e isa Union{Tuple, AbstractVector} && 4 <= length(e) <= 7) || return false
    (all(v -> v isa Real && isfinite(v), e[1:4]) && e[1] < e[2] && e[3] < e[4]) || return false
    return (length(e) < 5 || e[5] in keys(_INSET_ALIGN)) && (length(e) < 6 || (e[6] isa Real && 0.1 <= e[6] <= 0.9)) &&
           (length(e) < 7 || (e[7] isa Integer && e[7] >= 1))
end
_valid_insets(val) = val isa AbstractVector && all(_valid_inset_entry, val)

# `data` of the External Series: labels => points `[(x, u), …]` (tuples or 2-vectors of finite numbers, at least one)
_valid_series_data(val) = val isa AbstractDict && all(kv -> (first(kv) isa Union{AbstractString, Symbol}) &&
                                                             _valid_series_points(last(kv)), val)
_valid_series_points(pts) = pts isa Union{AbstractVector, Tuple} && !isempty(pts) &&
                            all(p -> p isa Union{Tuple, AbstractVector} && length(p) == 2 &&
                                     all(v -> v isa Real && isfinite(v), p), pts)

# `series_order` of the External Series: labels (the order added; labels of `data` it doesn't list follow alphabetically)
_valid_series_order(val) = val isa Union{AbstractVector, Tuple} && all(v -> v isa Union{AbstractString, Symbol}, val)

# `series_styles` of the External Series: labels => Dict of the optional entries below (Symbol keys)
const _SERIES_STYLE_KEYS = (:style, :marker, :marker_size, :line_style, :line_width)
const _SERIES_STYLES = (:lines, :markers, :markers_lines)
_valid_series_styles(val) = val isa AbstractDict && all(kv -> first(kv) isa Union{AbstractString, Symbol} &&
                                                              _valid_series_style(last(kv)), val)
function _valid_series_style(st)
    st isa AbstractDict || return false
    for (k, v) in st
        k = Symbol(k)
        k in _SERIES_STYLE_KEYS || return false
        ok = k === :style ? v in _SERIES_STYLES :
             k === :marker ? _valid_marker(v) :
             k === :line_style ? _valid_line_style(v) :
             (v isa Real && isfinite(v) && v >= 0)
        ok || return false
    end
    return true
end
# Whether Makie draws `m` as a marker (`:none`: no marker)
function _valid_marker(m)
    _no_marker(m) && return true
    m isa AbstractChar && return true
    return m isa Symbol && haskey(Makie.default_marker_map(), m)   # (Makie draws an unknown name as a circle, with a warning)
end
# `series_errors`: labels => one `(down, up)` per point (lengths below and above the value, finite and ≥ 0)
_valid_series_errors(val) = val isa AbstractDict && all(kv -> first(kv) isa Union{AbstractString, Symbol} &&
                                                              _valid_error_pairs(last(kv)), val)
_valid_error_pairs(e) = e isa Union{AbstractVector, Tuple} &&
                        all(p -> p isa Union{Tuple, AbstractVector} && length(p) == 2 &&
                                 all(v -> v isa Real && isfinite(v) && v >= 0, p), e)
# The column names of a `csv_*` option: "a" -> ["a"], "lo, hi" -> ["lo", "hi"], "" -> []
_csv_column_names(s::AbstractString) = String[strip(c) for c in split(s, ',') if !isempty(strip(c))]

# Value restored by typing `default` into the editor: the built-in default of a UI option, the baseline configuration
# (see `reset_sim_config!`) of a simulation entry. Returns `missing` if there is none.
function _editor_default(cat, scope, key)
    if cat === :ui
        template = _ui_template_scope(scope)
        haskey(MASTER_UI_DICT, template) && haskey(MASTER_UI_DICT[template], key) && return deepcopy(MASTER_UI_DICT[template][key])
    elseif cat === :simulation
        base = manager.base_config
        isnothing(base) && return missing
        target = scope === :shared ? base.shared : get(base.methods, scope, nothing)
        (!isnothing(target) && haskey(target, key)) && return deepcopy(target[key])
    elseif cat === :labels
        key isa Pair && return ""   # a swept value: no name, i.e. `parameter = value`
        # the built-in display name, i.e. the name without the custom label
        custom = pop!(manager.labels, key, nothing)
        default = frontend_key(key)
        isnothing(custom) || (manager.labels[key] = custom)
        return default
    end
    return missing
end

"""
    _parse_editor_input(s, old)

Parses text typed into the editor. Text values stay text (quotes are optional), everything else is parsed with the
safe literal parser `str2val` (numbers, symbols, vectors, tuples, …).
"""
function _parse_editor_input(s::AbstractString, old)
    txt = strip(s)
    txt == "<empty>" && return ""
    isnothing(old) && lowercase(txt) in ("none", "nothing") && return nothing  # `nothing` is displayed as "none"
    if old isa AbstractString
        m = match(r"^\"(.*)\"$"s, txt)
        return isnothing(m) ? String(txt) : String(m.captures[1])
    end
    return str2val(_empty_literals(txt))
end

"""
    _empty_literals(s)

`s` with every `<empty>` outside quoted text replaced by `""`: `val2str` writes an empty text inside a vector or tuple
as `<empty>` (`String[<empty>, "a"]`), which the editors show, so the shown text can be applied again.
"""
function _empty_literals(s::AbstractString)
    occursin("<empty>", s) || return String(s)
    out = IOBuffer()
    quoted, escaped = false, false
    i = firstindex(s)
    while i <= lastindex(s)
        c = s[i]
        if !quoted && startswith(SubString(s, i), "<empty>")
            print(out, "\"\"")
            i = nextind(s, i, 7)
            continue
        end
        if !quoted && c == '\'' && _char_literal_start(s, i)
            # a Char literal (`'"'`, `'\''`): copied as it is, its quote doesn't open a text
            j = nextind(s, i)
            j <= lastindex(s) && s[j] == '\\' && (j = nextind(s, j))   # an escaped character
            j = j <= lastindex(s) ? something(findnext(==('\''), s, nextind(s, j)), lastindex(s)) : lastindex(s)
            print(out, SubString(s, i, j))
            i = nextind(s, j)
            continue
        end
        if quoted && escaped
            escaped = false
        elseif quoted && c == '\\'
            escaped = true
        elseif c == '"'
            quoted = !quoted
        end
        print(out, c)
        i = nextind(s, i)
    end
    return String(take!(out))
end

# Whether the `'` at `i` opens a Char literal (after an identifier, a closing bracket or a quote it is an adjoint,
# after a keyword such as `in` a Char).
function _char_literal_start(s::AbstractString, i::Int)
    k = prevind(s, i)
    while k >= firstindex(s) && isspace(s[k])
        k = prevind(s, k)
    end
    k < firstindex(s) && return true
    _ident_char(c) = isletter(c) || isdigit(c) || c in ('_', '!')
    if _ident_char(s[k])
        j = k
        while prevind(s, j) >= firstindex(s) && _ident_char(s[prevind(s, j)])
            j = prevind(s, j)
        end
        return SubString(s, j, k) in _KEYWORDS_BEFORE_VALUES
    end
    return !(s[k] in (')', ']', '}', '\''))
end
const _KEYWORDS_BEFORE_VALUES = ("in", "isa", "return", "where", "if", "elseif", "while", "do", "else", "for", "begin",
                                 "let", "try", "global", "local", "const")

# Flags or triggers whatever an editor change requires.
function _after_editor_change!(cat, scope, key, target)
    if cat === :simulation
        manager.flags[:Simulation][] = true
    elseif cat === :ui
        # (an axis is either logarithmic or symlog: switching one on switches the other off)
        key === :symlog && target[key] === true && haskey(target, :log_scale) && (target[:log_scale] = false)
        key === :log_scale && target[key] === true && haskey(target, :symlog) && (target[:symlog] = false)
        # (a marker size in particle spacings also moves the axis limits, which include the half marker at the border)
        if key in REPLOT_OPTIONS || (key === :marker_size && scope === :plot_style && _marker_in_spacings(target))
            manager.triggers[:Plot][] += 1
        else
            manager.triggers[:UI][] += 1
        end
    elseif cat === :labels
        if scope === :values
            # titles, compared subplots and lines show the name (the plot update runs the slider chain, which
            # redraws the titles); the slider labels are lifted from the slider values
            manager.triggers[:Plot][] += 1
            _relabel_menus!(() -> foreach(k -> haskey(manager.widgets, k) && notify(manager.widgets[k].value), keys(manager.param_map)))
        elseif scope === :variables
            w_key = get(manager.reverse_map, key, key)
            lbl_key = Symbol("$(w_key)_label")
            haskey(manager.widgets, lbl_key) && (manager.widgets[lbl_key][] = manager.labels[key] * ":")
            _relabel_menus!(() -> notify(manager.plot_data))   # Chain A relabels the axis, animation and compare menus
        elseif scope === :components
            _relabel_menus!(() -> notify(manager.widgets[:u_axis].selection))   # Chain C: the component menu
        end
        manager.triggers[:UI][] += 1
    end
    return nothing
end

# Runs the menu chains to relabel their menus after a display name changed. Nothing structural changed, so the layout
# lock is held meanwhile: the watchers that flag *Apply Layout* / *Update Plot* skip the selection notifications.
function _relabel_menus!(f)
    was_locked = manager.locks[:Layout]
    manager.locks[:Layout] = true
    try
        f()
    finally
        manager.locks[:Layout] = was_locked
    end
    return nothing
end

# The editor category of a tab: the Methods and Shared tabs edit the simulation configuration, the Files tab the
# export settings.
_data_cat(tab) = tab in (:methods, :shared) ? :simulation : tab === :files ? :ui : tab   # (:plot: the plot styles)


# Display names of the fixed scopes; UI scopes and keys use their frontend names, simulation keys their exact names.
const _SCOPE_LABELS = Dict(:shared => "Shared", :sweep => "Sweep", :config => "Config",
                           :components => "Components", :variables => "Variables", :methods => "Methods",
                           :values => "Swept Values",
                           :export => "Export settings",
                           :x_axis_1d => "X Axis (1D)", :y_axis_1d => "Y Axis (1D)", :x_axis_nd => "X Axis (2D/3D)",
                           :y_axis_nd => "Y Axis (2D/3D)", :z_axis_3d => "Z Axis (3D)",
                           :heatmap_flat => "Heatmap Flat", :heatmap_surface => "Heatmap Surface",
                           :scatter_surface => "Scatter Surface", :volume_3d => "Volume")

"""
    _editor_sections(cat)

The overview of an editor category: titled groups of pages (scopes). UI: *General* (fonts, HUD, outliers), *Labels*
(the titles and axis labels of the plot, the display names of components, variables and methods), *Axes* (every axis variant: 1D, 2D/3D, Z) and *Plot styles* (one page per plot type
of the mode, each with the options that type uses). Advanced: the raw scopes of the `SimulationConfig` (`shared`,
`varied`, the fields) and the list of all methods.
"""
function _editor_sections(cat)
    if cat === :ui
        general = Symbol[s for s in UI_GENERAL_SCOPES if s !== :labels]
        return Pair{String, Vector{Symbol}}["General" => general,
                                            "Labels" => Symbol[:labels, _LABEL_SCOPES...],
                                            "Axes" => Symbol[UI_AXIS_SCOPES...],
                                            "Plot styles" => _plot_style_scopes()]
    elseif cat === :plot
        return _plot_style_sections()
    elseif cat === :advanced
        config = manager.active_config
        isnothing(config) && return Pair{String, Vector{Symbol}}[]
        return Pair{String, Vector{Symbol}}["" => Symbol[:shared, :sweep, :config, ADV_METHODS]]
    end
    return Pair{String, Vector{Symbol}}[]
end

# The page of all plot styles (user-facing names): one titled group per base plot of the grid styles, and the particle
# styles matching the dimension of the particles (all of them before there is data).
function _plot_style_sections()
    sections = Pair{String, Vector{Symbol}}[]
    for b in (:lines, :scatter, :contour, :heatmap, :volume)
        push!(sections, frontend_key(b) => Symbol[o[2] for o in EULERIAN_PLOT_STYLE_OPTIONS[b]])
    end
    push!(sections, frontend_key(:particles) => _particle_styles_for_data())
    return sections
end

# The particle styles for the spatial dimension of the bound data (all of them before there is data)
function _particle_styles_for_data()
    data = manager.plot_data[]
    sim = isempty(data) ? nothing : _get_first_valid(_primary_sweep(data))
    isnothing(sim) && return sort(collect(keys(PARTICLE_STYLES)); by = s -> PLOT_DIM_MAP[PARTICLE_STYLES[s]])
    D = count(!=(sim.domain.time_dim), sim.domain.dim_keys)
    return get(PARTICLE_STYLES_BY_DIM, D, PARTICLE_STYLES_BY_DIM[3])
end

# The display name of a plot type (the menu names of some only make sense next to their base plot, e.g. "Flat").
_style_label(style::Symbol) = get(_SCOPE_LABELS, style, frontend_key(style))

"""
    _choose_plot_style!(style)

Selects a plot style from the page of all plot styles and returns to the Plot tab: within the grid or the particle
styles it flags *Apply Layout*; between them it switches the data (Eulerian / Lagrangian) and redraws.
"""
function _choose_plot_style!(style::Symbol)
    sc = manager.widgets[:plot_style]
    changed = _public_style(sc.selection[]) != style
    switches = _style_mode(style) !== manager.mode[]
    _set_public_style!(sc, style)   # particle <-> grid styles: the data is reloaded and redrawn right away
    show_editor_page!(:plot)
    changed && !switches && _status!("Plot style: $(_style_label(style)). Apply Layout to redraw.", :ok)
    return nothing
end

"""
    _set_allowed_styles!(styles)

Limits the plot styles offered by the Plot tab to `styles` (e.g. the scatter styles matching the dimension of
Lagrangian data); the plot style falls back to the first one if the current one isn't among them.
"""
function _set_allowed_styles!(styles::Vector{Symbol})
    manager.allowed_styles = styles
    sc = manager.widgets[:plot_style]
    sc.selection[] in styles || _set_style!(sc, first(styles))
    _render_editor!()
    return nothing
end

# Every page of the overview of an editor category.
_editor_scopes(cat) = reduce(vcat, last.(_editor_sections(cat)); init = Symbol[])

# The UI pages of the plot types: one per internal type (a particle style shares the page of its scatter style).
function _plot_style_scopes()
    scopes = Symbol[o[2] for b in (:lines, :scatter, :contour, :heatmap, :volume) for o in EULERIAN_PLOT_STYLE_OPTIONS[b]]
    return unique!(push!(scopes, :scatter_surface))
end

# Whether the page of a UI scope belongs to the active plot (the active plot type and its axis variants).
function _ui_scope_active(scope)
    ptype = manager.active_plot_type
    scope === ptype && return true
    scope in UI_AXIS_SCOPES || return false
    scope === :z_axis_3d && return get(PLOT_DIM_MAP, ptype, 1) == 3 || is_surface(ptype)
    return scope in (_ui_template_scope(:x_axis), _ui_template_scope(:y_axis))
end

"""
    _editor_keys(cat, scope)

The keys of an editor page, in row order (sorted). The page of a plot type lists the options that type uses
(`STYLE_DEPENDENCIES`). Labels get their built-in display name if they have none yet.
"""
function _editor_keys(cat, scope)
    if cat === :labels
        if scope === :values   # every value of every swept parameter, `parameter => value` (named or not)
            data = manager.plot_data[]
            vals = isempty(data) ? Vector{Any}[] : _primary_sweep(data).active_param_values
            return Any[Pair{Symbol, Any}(manager.plot_vars[i], v) for i in 1:min(length(vals), length(manager.plot_vars)) for v in vals[i]]
        end
        raw_keys = Symbol[]
        if scope === :components
            c_max = 1
            if !isempty(manager.plot_data[])
                sim_data = _get_first_valid(_primary_sweep(manager.plot_data[]))
                if !isnothing(sim_data) && haskey(manager.widgets, :u_axis)
                    u_val = manager.widgets[:u_axis].selection[]
                    target_field = (isnothing(u_val) || u_val === :none) ? :Solution : u_val
                    target_tensor = get(sim_data.stats, target_field, sim_data.stats[:Solution])
                    c_max = _get_component_num_plots(Val(manager.mode[]), target_tensor)
                end
            end
            raw_keys = [Symbol("component_$i") for i in 1:c_max]
        elseif scope === :variables
            raw_keys = copy(manager.plot_vars)
        elseif scope === :methods
            raw_keys = copy(manager.methods[])
        end
        for k in raw_keys
            haskey(manager.labels, k) || set_label!(k, frontend_key(k))
        end
        return Any[raw_keys...]
    end
    target = _editor_target(cat, scope)
    isnothing(target) && return Any[]
    ks = sort!(collect(keys(target)))
    cat === :ui && haskey(STYLE_DEPENDENCIES, scope) && filter!(in(STYLE_DEPENDENCIES[scope]), ks)
    return Any[ks...]
end

_scope_label(cat, scope) = cat === :ui && scope === :labels ? "Plot" :   # the titles and axis labels of the plot
                          get(_SCOPE_LABELS, scope, cat === :simulation ? string(scope) : menu_opt(scope)[1])

# The editor category of a page: the UI tab also shows the display names (Labels: components, variables, methods).
_scope_cat(tab, scope) = tab === :ui && scope in _LABEL_SCOPES ? :labels : _data_cat(tab)
const _LABEL_SCOPES = (:components, :variables, :methods, :values)
# (a swept value's row (Labels → Swept Values) is headed by its built-in text, `parameter = value`)
_key_label(cat, scope, key) = key isa Pair ? _value_text(key.first, key.second) :
                              cat === :ui && key isa Symbol ? menu_opt(key)[1] : string(key)

# The label of a page button: the scope and (except in the static UI overview) its number of entries.
function _scope_button_label(cat, scope)
    cat === :plot && return _style_label(scope)
    if cat === :advanced
        scope === ADV_METHODS && return "Methods ($(isnothing(manager.active_config) ? 0 : length(manager.active_config.methods))) ›"
        return "$(_scope_label(:simulation, scope)) ($(length(_raw_keys(scope))))"
    end
    cat === :ui && return _scope_label(cat, scope)
    return "$(_scope_label(cat, scope)) ($(length(_editor_keys(cat, scope))))"
end

# What the button of a row does: toggle a Bool, step through the choices of an option with a fixed list (`_row_choices`),
# or restore the default.
function _row_action(cat, scope, target, key)
    haskey(target, key) && target[key] isa Bool && return :toggle
    cat === :ui && key isa Symbol && !isnothing(_row_choices(key)) && return :cycle
    return :reset
end

# The choices the button of a UI row steps through (`nothing`: the row has no fixed list): the display transforms of
# the 1D curves, the aspect of the 2D plots, and the method of `:ratio_to` (none, or one of the drawn methods)
function _row_choices(key::Symbol)
    key === :transform && return collect(Symbol, CURVE_TRANSFORMS)
    key === :aspect && return collect(Symbol, ASPECT_MODES)
    key === :transform_reference && return Symbol[:none; filter(!is_reference_method, manager.methods[]); filter(is_reference_method, manager.methods[])]
    return nothing
end

function _style_row_button!(btn, action, target, key)
    if action === :toggle
        on_ = target[key]::Bool
        btn.label[] = on_ ? "on" : "off"
        btn.buttoncolor[] = on_ ? RGBf(0.56, 0.93, 0.56) : RGBf(0.83, 0.83, 0.83)
    elseif action === :apply
        btn.label[] = "Apply"
        btn.buttoncolor[] = RGBf(0.56, 0.93, 0.56)
    elseif action === :cycle
        btn.label[] = "›"
        btn.buttoncolor[] = RGBf(0.80, 0.88, 0.97)
    elseif action === :reset
        btn.label[] = "↺"
        btn.buttoncolor[] = RGBf(0.92, 0.92, 0.92)
    else
        btn.label[] = " "
        btn.buttoncolor[] = RGBf(0.96, 0.96, 0.96)
    end
    return nothing
end

# Binds row `i` of the editor page to `target[key]`: name, value and action button.
function _bind_editor_row!(i::Int, cat, scope, target, key)
    w = manager.widgets
    w[Symbol("editor_row_", i, "_label")][] = _key_label(cat, scope, key)
    val_str = haskey(target, key) ? _editor_text(target, key) : ""
    _show_editor_text!(w[Symbol("editor_row_", i, "_text")], isempty(val_str) ? "<empty>" : val_str)
    _style_row_button!(w[Symbol("editor_row_", i, "_button")], _row_action(cat, scope, target, key), target, key)
    return nothing
end

# What the editor shows for a tab and scope: the overview, the rows of a page, the method list / drawing order of the
# Methods tab, the preset list / a preset file of the Files tab, or the raw rows of the Advanced tab.
function _editor_mode(tab, scope)
    if tab === :files
        scope === PRESET_LIST && return :preset_list
        scope === PRESET_FILE && return :preset_file
        scope === RESOLUTION_SETTINGS && return :resolution
        return :rows                     # the export settings
    end
    tab === :plot && return :overview    # the plot styles
    tab === :shared && return :rows      # the one page of the Shared tab
    if tab === :advanced
        isnothing(scope) && return :overview
        scope === ADV_METHODS && return :adv_method_list
        return :raw_rows
    end
    if tab === :methods
        isnothing(scope) && return :method_list
        scope === ORDER_VIEW && return :method_order
        return :rows
    end
    return isnothing(scope) ? :overview : :rows
end

# Whether `scope` is (still) a page of the tab, e.g. not a method that was removed.
function _editor_scope_valid(tab, scope)
    tab === :files && scope === PRESET_FILE && return !isnothing(_preset_rows_or_nothing(manager.preset_kind, manager.preset_name))
    haskey(TAB_EDITOR_PAGES, tab) && return scope in TAB_EDITOR_PAGES[tab]
    tab === :shared && return scope === :shared && !isnothing(manager.active_config)
    if tab === :advanced && !isnothing(scope)
        config = manager.active_config
        return !isnothing(config) && (scope in (:shared, :sweep, :config, ADV_METHODS) || haskey(config.methods, scope))
    end
    isnothing(scope) && return true
    if tab === :methods
        config = manager.active_config
        isnothing(config) && return false
        return scope === ORDER_VIEW || haskey(config.methods, scope)
    end
    return scope in _editor_scopes(tab)
end

"""
    _method_items(mode)

The methods listed by the Methods tab: every method of the configuration in the automatic order (references first,
then alphabetical, like the `permutation` key), filtered by `manager.method_filter` (`:active`, `:disabled` or
`:all`); in the drawing order view (`mode = :method_order`) the active methods (`defaults`) in their order.
"""
function _method_items(mode)
    config = manager.active_config
    isnothing(config) && return Symbol[]
    active = Symbol[Symbol(m) for m in unique(config.defaults)]
    mode === :method_order && return active
    ms = filter(m -> !(m in _RANK_0), sort_methods_robust(collect(keys(config.methods))))
    manager.method_filter === :active && return filter(in(active), ms)
    manager.method_filter === :disabled && return filter(!in(active), ms)
    return ms
end

const _ROW_GREEN = RGBf(0.56, 0.93, 0.56)
const _ROW_GREY = RGBf(0.83, 0.83, 0.83)
const _ROW_NEUTRAL = RGBf(0.92, 0.92, 0.92)
const _ROW_FAINT = RGBf(0.97, 0.97, 0.97)

# Binds method row `i`: name, active/off and Edit (list), or position and ▲ ▼ (drawing order of `n` methods).
function _bind_method_row!(i::Int, mode, m::Symbol, pos::Int, n::Int)
    w = manager.widgets
    a, b = w[Symbol("method_row_", i, "_a")], w[Symbol("method_row_", i, "_b")]
    if mode === :method_list
        active = m in manager.active_config.defaults
        w[Symbol("method_row_", i, "_label")][] = string(m)
        a.label[] = active ? "active" : "off"
        a.buttoncolor[] = active ? _ROW_GREEN : _ROW_GREY
        b.label[] = "Edit ›"
        b.buttoncolor[] = _ROW_NEUTRAL
    else
        w[Symbol("method_row_", i, "_label")][] = "$pos.  $m"
        a.label[] = "▲"
        b.label[] = "▼"
        a.buttoncolor[] = pos == 1 ? _ROW_FAINT : _ROW_NEUTRAL
        b.buttoncolor[] = pos == n ? _ROW_FAINT : _ROW_NEUTRAL
    end
    return nothing
end

# --- Files tab: presets -------------------------------------------------------------------------------------------

# The saved presets of a kind (`:simulation`, `:visual`), sorted.
_preset_items(kind::Symbol) = sort!(collect(keys(_preset_kind_registry(kind))))

# Binds item row `i` to a preset: name and description, Apply and Edit (built-in presets have no file to edit).
function _bind_preset_row!(i::Int, kind::Symbol, name::Symbol)
    w = manager.widgets
    desc = get(_preset_kind_registry(kind), name, "")
    w[Symbol("method_row_", i, "_label")][] = _short("$name  ·  $desc", 52)
    a, b = w[Symbol("method_row_", i, "_a")], w[Symbol("method_row_", i, "_b")]
    a.label[] = "Apply"
    a.buttoncolor[] = _ROW_GREEN
    b.label[] = "Edit ›"
    b.buttoncolor[] = isnothing(_preset_file(_preset_kind_dir(kind), name)) ? _ROW_FAINT : _ROW_NEUTRAL
    return nothing
end

# Binds editor row `i` to row `idx` of the open preset file: scope and key, the value as written, ✕ to delete.
function _bind_preset_file_row!(i::Int, idx::Int)
    w = manager.widgets
    r = manager.preset_file_rows[idx]
    w[Symbol("editor_row_", i, "_label")][] = r[1] == "Metadata" ? r[3] : "$(r[2]) · $(r[3])"
    _show_editor_text!(w[Symbol("editor_row_", i, "_text")], r[4])
    btn = w[Symbol("editor_row_", i, "_button")]
    btn.label[] = "✕"
    btn.buttoncolor[] = RGBf(1.0, 0.85, 0.85)
    return nothing
end

# Applies (`which = :a`) or opens the file (`:b`) of the preset bound to item row `i`.
function _preset_row_action!(i::Int, which::Symbol)
    i <= length(manager.editor_row_keys) || return nothing
    name, kind = manager.editor_row_keys[i], manager.preset_kind
    if which === :a
        failures = manager.render_failures
        ok = kind === :simulation ? !isnothing(set_sim_preset!(name)) : set_plot_preset!(name) !== false
        manager.render_failures != failures ? nothing :   # (a drawing that failed reports itself: keep that)
        ok ? _status!("Applied $(kind === :simulation ? "simulation" : "look") preset '$name'." *
                      (kind === :simulation ? " Run Simulation to compute it." : ""), :ok) :
             _status!("Preset '$name' could not be applied (see the log).", :warn)
        _render_editor!()
    elseif isnothing(_preset_file(_preset_kind_dir(kind), name))
        if kind === :visual && haskey(PRESET_DESCRIPTIONS, name)
            _report(:warn, "'$name' is built in and has no file: apply it and save it under a new name to edit it.")
        else
            delete!(_preset_kind_registry(kind), name)
            _report(:warn, "The file of the preset '$name' was removed.")
            _render_editor!()
        end
    else
        _preset_rows(kind, name)   # a file that can't be read is reported (by the caller), the list stays
        manager.preset_name = name
        show_editor_page!(:files, PRESET_FILE)
    end
    return nothing
end

# Runs the action of a button; an error is logged and shown in the status line instead of escaping from the click
# handler (in GLMakie that would stop the render loop and freeze the window).
function _guarded(f, what::AbstractString)
    try
        f()
    catch e
        @error "$what failed" exception = (e, catch_backtrace())
        msg = e isa LoadError ? sprint(showerror, e.error) : sprint(showerror, e)
        _status!("$what failed: $(_short(first(split(msg, '\n')), 90))", :error)
    end
    return nothing
end

# Writes the rows of the open preset file and reports `msg`.
function _store_preset_file!(msg::AbstractString)
    if _write_preset_rows!(manager.preset_kind, manager.preset_name, manager.preset_file_rows)
        _status!("Preset '$(manager.preset_name)': $msg", :ok)
    else
        _report(:warn, "Preset '$(manager.preset_name)' has no file any more.")
    end
    _render_editor!()
    return nothing
end

function _set_preset_value!(i::Int, s::AbstractString)
    i <= length(manager.editor_row_keys) || return nothing
    r = manager.preset_file_rows[manager.editor_row_keys[i]]
    r[4] = String(strip(s))
    _store_preset_file!("$(r[2]) · $(r[3]) = $(_short(r[4]))")
end

function _delete_preset_row!(i::Int)
    i <= length(manager.editor_row_keys) || return nothing
    r = manager.preset_file_rows[manager.editor_row_keys[i]]
    deleteat!(manager.preset_file_rows, manager.editor_row_keys[i])
    _store_preset_file!("removed $(r[2]) · $(r[3])")
end

"""
    _add_preset_row!()

Adds the row typed into the add-row of a preset file page: `Category, Scope` (a simulation preset may give only the
scope, e.g. `Shared`), key and value (as written in the file, e.g. `40`, `upwind`, `[0.1, 0.2]`). An existing
entry with the same category, scope and key gets the new value.
"""
function _add_preset_row!()
    w = manager.widgets
    parts = strip.(split(_box_text(w[:preset_add_scope]), ','))
    key, value = _box_text(w[:preset_add_key]), _box_text(w[:preset_add_value])
    if length(parts) == 1 && manager.preset_kind === :simulation
        parts = ["Simulation", parts[1]]
    end
    if length(parts) != 2 || any(isempty, parts) || isempty(key)
        _report(:warn, "Give the category and scope (e.g. `Simulation, Shared` or `UI, hud`) and a key.")
        return nothing
    end
    rows = manager.preset_file_rows
    existing = findfirst(r -> r[1] == parts[1] && r[2] == parts[2] && r[3] == key, rows)
    isnothing(existing) ? push!(rows, String[parts[1], parts[2], key, value]) : (rows[existing][4] = value)
    foreach(k -> Makie.reset!(w[k]), (:preset_add_key, :preset_add_value))
    _store_preset_file!("$(parts[2]) · $key = $(_short(value))")
end

# --- Advanced tab: the SimulationConfig itself ------------------------------------------------------------------

const _RAW_CONFIG_FIELDS = (:defaults, :reference, :postprocess, :sources)

# The dictionary of a raw scope (`:shared`, `:sweep` = `varied`, a method), or the config itself for `:config`.
function _raw_target(scope)
    config = manager.active_config
    isnothing(config) && return nothing
    scope === :shared && return config.shared
    scope === :sweep && return config.varied
    scope === :config && return config
    return get(config.methods, scope, nothing)
end

function _raw_keys(scope)
    scope === :config && return Any[_RAW_CONFIG_FIELDS...]
    target = _raw_target(scope)
    return isnothing(target) ? Any[] : Any[sort!(collect(keys(target)), by = string)...]
end

_raw_value(scope, key) = scope === :config ? getproperty(manager.active_config, key) : _raw_target(scope)[key]

# A value exactly as stored: a Julia literal with its type (`20`, `0.5`, `"text"`, `:sym`, `Float64[0.1, 0.2]`).
_raw_text(v) = isnothing(v) ? "nothing" : (v isa AbstractString && isempty(v)) ? "\"\"" : val2str(v; top_level = false)

# Parses a raw literal; text must be quoted (anything that is no literal is refused). `<empty>` is the empty text, as
# on the other editor pages.
function _parse_raw(s::AbstractString)
    txt = strip(s)
    txt == "<empty>" && return (true, "")
    v = str2val(_empty_literals(txt))
    v isa AbstractString && !startswith(txt, '"') && return (false, nothing)
    return (true, v)
end

# Why the editors don't change a parameter that is an object (see `_csv_object`)
_object_refusal(key) = "'$key' was not changed: its value is an object (e.g. a struct or a function), which comes " *
                       "from the source files: change it there and load the file again."

const _RAW_HINT = "Raw values are Julia literals: 20, 0.5, \"text\", :symbol, [1, 2], (1, 2), nothing."

function _after_raw_change!(scope, msg::AbstractString)
    manager.flags[:Simulation][] = true
    scope === :sweep && _map_parameters_to_sliders!(manager.active_config)
    _status!("$msg. Run Simulation to apply.", :ok)
    _render_editor!()
    return nothing
end

function _bind_raw_row!(i::Int, scope, key)
    w = manager.widgets
    w[Symbol("editor_row_", i, "_label")][] = string(key)
    _show_editor_text!(w[Symbol("editor_row_", i, "_text")], _raw_text(_raw_value(scope, key)))
    btn = w[Symbol("editor_row_", i, "_button")]
    deletable = scope !== :config
    btn.label[] = deletable ? "✕" : " "
    btn.buttoncolor[] = deletable ? RGBf(1.0, 0.85, 0.85) : _ROW_FAINT
    return nothing
end

"""
    _apply_raw_input!(scope, key, s)

Advanced tab: stores the literal `s` in the scope as it is: no text fallback, no sweep conversion, no views. The
value must be a Julia literal (text in quotes); a sweep must be a vector. Flags *Run Simulation*. Parameters that
are objects (structs, functions, `_csv_object`) are not changed: they come from the source files.
"""
function _apply_raw_input!(scope, key, s::AbstractString)
    target = _raw_target(scope)
    if scope !== :config && !isnothing(target) && haskey(target, key) && _csv_object(target[key])
        _report(:warn, _object_refusal(key))
        return _render_editor!()
    end
    ok, v = _parse_raw(s)
    if !ok
        _report(:warn, "'$key' was not changed: '$(_short(String(strip(s)), 30))' is no literal. $_RAW_HINT")
        return _render_editor!()
    end
    if scope === :sweep && !(v isa AbstractVector)
        _report(:warn, "'$key' was not changed: a sweep is a vector, e.g. [0.1, 0.2].")
        return _render_editor!()
    end
    try
        scope === :config ? setproperty!(manager.active_config, key, v) : (_raw_target(scope)[key] = v)
    catch e
        _report(:warn, "'$key' was not changed: $(_short(sprint(showerror, e), 80))")
        return _render_editor!()
    end
    _after_raw_change!(scope, "$(_scope_label(:simulation, scope)) → $key = $(_short(_raw_text(v)))")
end

function _delete_raw_key!(scope, key)
    scope === :config && return nothing   # the fields of the configuration can't be removed
    delete!(_raw_target(scope), key)
    _after_raw_change!(scope, "Removed $key from $(_scope_label(:simulation, scope))")
end

"""
    _typed_value(T, s)

The value of `s` as type `T` (`RAW_VALUE_TYPES`): `:auto` reads the literal (text in quotes), `:String` and
`:Symbol` take the text as it is, the number and Bool types parse it, vectors convert each entry (`[a, b]` works for
`Vector{Symbol}` and `Vector{String}`), `:Tuple` accepts a tuple or vector literal. Throws an `ArgumentError` with a
readable message otherwise.
"""
function _typed_value(T::Symbol, s::AbstractString)
    txt = String(strip(s))
    unquote(x) = (m = match(r"^\"(.*)\"$"s, x); isnothing(m) ? x : String(m.captures[1]))
    if T === :auto
        ok, v = _parse_raw(txt)
        ok || throw(ArgumentError("'$(_short(txt, 30))' is no literal: choose a type or quote text"))
        return v
    end
    T === :String && return unquote(txt)
    T === :Symbol && return Symbol(lstrip(unquote(txt), ':'))
    for (name, R) in ((:Int, Int), (:Float64, Float64), (:Bool, Bool))
        T === name || continue
        v = tryparse(R, txt)
        isnothing(v) && throw(ArgumentError("'$(_short(txt, 30))' is no $R"))
        return v
    end
    v = str2val(txt)
    if v isa AbstractString   # e.g. [a, b]: bare words
        m = match(r"^\[(.*)\]$"s, txt)
        isnothing(m) && throw(ArgumentError("'$(_short(txt, 30))' is no vector, e.g. [1, 2]"))
        v = Any[unquote(String(strip(x))) for x in split(m.captures[1], ',') if !isempty(strip(x))]
    end
    if T === :Tuple
        v isa Tuple && return v
        v isa AbstractVector && return Tuple(v)
        throw(ArgumentError("'$(_short(txt, 30))' is no tuple, e.g. (1, 2)"))
    end
    v isa AbstractVector || throw(ArgumentError("'$(_short(txt, 30))' is no vector, e.g. [1, 2]"))
    conv = Dict(Symbol("Vector{Float64}") => x -> Float64(x isa AbstractString ? parse(Float64, x) : x),
                Symbol("Vector{Int}") => x -> Int(x isa AbstractString ? parse(Int, x) : x),
                Symbol("Vector{Symbol}") => x -> Symbol(lstrip(string(x), ':')),
                Symbol("Vector{String}") => x -> string(x))
    haskey(conv, T) || throw(ArgumentError("unknown type $T"))
    try
        return [conv[T](x) for x in v]
    catch
        throw(ArgumentError("the entries of '$(_short(txt, 30))' can't be converted to $T"))
    end
end

"""
    _add_raw_key!()

Advanced tab: adds the key typed into the add-row to the open scope, with the value converted to the chosen type
(see `_typed_value`). Refuses keys that exist (edit their row) and sweeps that aren't vectors.
"""
function _add_raw_key!()
    w = manager.widgets
    scope = first(get(manager.editor_view, :advanced, (nothing, 1)))
    target = _raw_target(scope)
    (isnothing(target) || scope === :config) && return nothing
    name = lstrip(_box_text(w[:raw_add_key]), ':')
    if isempty(name)
        return _report(:warn, "Type the name of the new key.")
    end
    key = Symbol(name)
    haskey(target, key) && return _report(:warn, "'$key' exists already: edit its row.")
    T = something(w[:raw_add_type].selection[], :auto)
    v = try
        _typed_value(T, _box_text(w[:raw_add_value]))
    catch e
        return _report(:warn, "'$key' was not added: " * (e isa ArgumentError ? e.msg : sprint(showerror, e)))
    end
    scope === :sweep && !(v isa AbstractVector) && return _report(:warn, "'$key' was not added: a sweep is a vector.")
    target[key] = v
    foreach(k -> Makie.reset!(w[k]), (:raw_add_key, :raw_add_value))
    _after_raw_change!(scope, "Added $key = $(_short(_raw_text(v))) to $(_scope_label(:simulation, scope))")
end

# Advanced method list: adds an (inactive) method with no parameter overrides and opens it.
function _add_method!()
    config = manager.active_config
    isnothing(config) && return nothing
    w = manager.widgets
    name = lstrip(_box_text(w[:method_add_name]), ':')
    isempty(name) && return _report(:warn, "Type the name of the new method.")
    m = Symbol(name)
    # names starting with `#` are those of the editor's own pages (`#order`, `#methods`)
    (haskey(config.methods, m) || m in _RANK_0 || startswith(name, '#')) &&
        return _report(:warn, "'$m' exists already (or is a reserved name: shared, sweep, config, names starting with #).")
    config.methods[m] = create_param_dict()
    Makie.reset!(w[:method_add_name])
    manager.flags[:Simulation][] = true
    _status!("Method $m added (inactive: activate it in the Methods tab).", :ok)
    show_editor_page!(:advanced, m)
end

# Advanced: removes a method from the configuration (and from the active methods).
function _delete_method!(m::Symbol)
    config = manager.active_config
    (isnothing(config) || !haskey(config.methods, m)) && return nothing
    delete!(config.methods, m)
    config.defaults = Symbol[x for x in config.defaults if x != m]
    manager.flags[:Simulation][] = true
    _status!("Method $m deleted. Run Simulation to apply.", :ok)
    _render_editor!()
end

# --- Files tab: the resolution of the data and the references -----------------------------------------------------

# The space dimensions of the data shown (0 without data)
function _data_space_dims()
    isempty(manager.plot_data[]) && return 0
    sd = _get_first_valid(_primary_sweep(manager.plot_data[]))
    return isnothing(sd) ? 0 : count(!=(:t), sd.domain.dim_keys)
end

# The rows of the resolution page: every dimension for the data, then for the references.
# Particle data is shown as it is: in the Lagrangian mode only the references (evaluated on a grid) have a resolution.
_resolution_items() = manager.mode[] === :lagrangian ? Any[(d, true) for d in manager.allowed_dims] :
                      Any[[(d, false) for d in manager.allowed_dims]; [(d, true) for d in manager.allowed_dims]]

function _bind_resolution_row!(i::Int, item)
    dim, is_ref = item
    w = manager.widgets
    # (a data resolution not set is a limit: coarser grids are shown at their own points)
    kind = is_ref ? "reference" : dim in manager.resolution_set || dim === :t ? "data" : "data, at most"
    w[Symbol("editor_row_", i, "_label")][] = "$(frontend_key(dim))  ·  $kind"
    _show_editor_text!(w[Symbol("editor_row_", i, "_text")], string(_resolution(dim, is_ref, _data_space_dims())))
    btn = w[Symbol("editor_row_", i, "_button")]
    btn.label[] = "↺"
    btn.buttoncolor[] = _ROW_NEUTRAL
    return nothing
end

"""
    _set_resolution_from_ui!(item, s)

Sets the resolution (points per dimension) of the data or the references of a dimension (`set_resolution!`) from
the Resolution page of the Files tab (`"default"` restores the default: for the data a limit again, so coarser grids
are shown at their own points) and flags *Run Simulation*, which reloads the data at the new resolution (resampled
representations are cached).
"""
function _set_resolution_from_ui!(item, s::AbstractString)
    dim, is_ref = item
    txt = strip(s)
    if txt == "default" && is_ref   # (the default of the data drawn: see `_default_resolution`)
        delete!(manager.resolution_ref, dim)
        manager.flags[:Simulation][] = true
        _status!("Resolution of $(frontend_key(dim)) (references): the default. Run Simulation to reload.", :ok)
        _render_editor!()
        return nothing
    end
    n = txt == "default" ? _default_resolution(dim, is_ref) : tryparse(Int, txt)
    if isnothing(n) || !_valid_resolution(n)
        _report(:warn, "The resolution is a whole number of points (1 to $(MAX_RESOLUTION)), not '$(_short(String(txt), 20))'.")
    else
        set_resolution!(dim, n; is_ref = is_ref)
        txt == "default" && delete!(manager.resolution_set, dim)
        manager.flags[:Simulation][] = true
        _status!("Resolution of $(frontend_key(dim)) ($(is_ref ? "references" : "data")): $n. Run Simulation to reload.", :ok)
    end
    _render_editor!()
    return nothing
end

# --- Advanced tab: the list of all methods -----------------------------------------------------------------------

_adv_method_items() = isnothing(manager.active_config) ? Symbol[] :
                      filter(m -> !(m in _RANK_0), sort_methods_robust(collect(keys(manager.active_config.methods))))

function _bind_adv_method_row!(i::Int, m::Symbol)
    w = manager.widgets
    active = m in manager.active_config.defaults
    w[Symbol("method_row_", i, "_label")][] = active ? "$m  (active)" : string(m)
    a, b = w[Symbol("method_row_", i, "_a")], w[Symbol("method_row_", i, "_b")]
    a.label[] = "Edit ›"
    a.buttoncolor[] = _ROW_NEUTRAL
    b.label[] = "✕"
    b.buttoncolor[] = RGBf(1.0, 0.85, 0.85)
    return nothing
end

"""
    _render_editor!()

Binds the editor widgets to the page selected in the active editor tab (`manager.editor_view[tab]`): the overview
(one button per scope, see `_editor_scopes`), the rows of a scope (one per key, see `_editor_keys`) or, in the
Methods tab, the method list or the drawing order (see `_method_items`); `EDITOR_ROWS` rows (`OVERVIEW_BUTTONS`
buttons) per page. Unused buttons and rows are parked. A scope that no longer exists falls back to the overview.
A no-op outside the editor tabs, so it can be called after any change.
"""
function _render_editor!()
    tab = manager.active_tab[]
    (_editor_tab(tab) && haskey(manager.panels, :editor_rows)) || return nothing
    w, p = manager.widgets, manager.panels
    scope, page = _view(tab)
    _editor_scope_valid(tab, scope) || ((scope, page) = (_default_scope(tab), 1))
    mode = _editor_mode(tab, scope)
    cat = _scope_cat(tab, scope)
    if mode === :preset_file
        manager.preset_file_rows = something(_preset_rows_or_nothing(manager.preset_kind, manager.preset_name), Vector{String}[])
    end
    items = mode === :overview ? _editor_scopes(cat) :
            mode === :rows ? _editor_keys(cat, scope) :
            mode === :preset_list ? _preset_items(manager.preset_kind) :
            mode === :preset_file ? Any[eachindex(manager.preset_file_rows)...] :
            mode === :raw_rows ? _raw_keys(scope) :
            mode === :resolution ? _resolution_items() :
            mode === :adv_method_list ? _adv_method_items() : _method_items(mode)
    per_page = mode === :overview ? max(OVERVIEW_BUTTONS, length(items)) : EDITOR_ROWS   # overviews are one page
    npages = max(1, cld(length(items), per_page))
    page = clamp(page, 1, npages)
    manager.editor_view[tab] = (scope, page)
    offset = (page - 1) * per_page
    page_items = items[offset + 1:min(offset + per_page, length(items))]

    config = manager.active_config
    title = if tab === :plot
        "Plot style"
    elseif tab === :shared
        "Shared parameters"
    elseif mode === :resolution
        manager.mode[] === :lagrangian ? "Resolution of the references (particles: as computed)" :
                                         "Resolution (points per dimension)"
    elseif tab === :advanced
        isnothing(scope) ? "Advanced: the SimulationConfig" :
        scope === ADV_METHODS ? "Methods (raw)" : "$(_scope_label(:simulation, scope))  (raw)"
    elseif mode === :overview
        TAB_LABELS[tab]
    elseif mode === :preset_list
        manager.preset_kind === :simulation ? "Simulation presets" : "Look presets"
    elseif mode === :preset_file
        "Preset: $(manager.preset_name)"
    elseif tab === :files
        "Export settings"
    elseif mode === :rows
        _scope_label(cat, scope)
    elseif mode === :method_order
        "Drawing order (top first)"
    else
        isnothing(config) ? "Methods" : "Methods  ($(length(unique(config.defaults))) of $(length(config.methods)) active)"
    end
    w[:editor_title][] = npages > 1 ? "$title  ($page/$npages)" : title

    # Panel rows: header, the tools of the Methods tab, body, the add-rows of the preset file / raw / method list pages
    in_methods = mode in (:method_list, :method_order)
    raw_dict = mode === :raw_rows && scope !== :config
    _pack!(p[:editor], [p[:editor_header], p[:editor_tools], p[:editor_body], p[:preset_add], p[:raw_add], p[:method_add]],
           [true, in_methods, true, mode === :preset_file, raw_dict, mode === :adv_method_list]; gap = 8)
    has_back = (mode in (:rows, :raw_rows, :preset_list, :preset_file, :resolution, :adv_method_list) || tab === :plot) &&
               tab !== :shared
    has_back ? _place!(p[:editor_back], p[:editor_header], 1, 1) : _park!(p[:editor_back])
    npages > 1 ? _place!(p[:editor_pager], p[:editor_header], 1, 3) : _park!(p[:editor_pager])
    if in_methods
        w[:method_filter].label[] = "Show: $(manager.method_filter)"
        w[:method_order].label[] = mode === :method_order ? "◀ Method list" : "Order ▲▼"
    end

    body_view = mode === :overview ? :editor_overview :
                mode in (:rows, :preset_file, :raw_rows, :resolution) ? :editor_rows : :method_rows
    for name in (:editor_overview, :editor_rows, :method_rows)
        name === body_view || _park!(p[name])
    end
    _place!(p[body_view], p[:editor_body], 1, 1)

    if mode === :overview
        manager.editor_row_keys = Any[]
        _render_overview!(cat)
    elseif mode in (:rows, :preset_file, :raw_rows, :resolution)
        manager.editor_page_scopes = Symbol[]
        manager.editor_row_keys = Any[page_items...]
        target = mode === :rows ? _editor_target(cat, scope) : nothing
        for (i, key) in enumerate(page_items)
            mode === :rows ? _bind_editor_row!(i, cat, scope, target, key) :
            mode === :preset_file ? _bind_preset_file_row!(i, key) :
            mode === :resolution ? _bind_resolution_row!(i, key) : _bind_raw_row!(i, scope, key)
        end
        rows = [p[Symbol("editor_row_", i)] for i in 1:EDITOR_ROWS]
        _pack!(p[:editor_rows], rows, [i <= length(page_items) for i in 1:EDITOR_ROWS]; gap = EDITOR_ROWGAP)
    else
        manager.editor_page_scopes = Symbol[]
        manager.editor_row_keys = Any[page_items...]
        for (i, m) in enumerate(page_items)
            mode === :preset_list ? _bind_preset_row!(i, manager.preset_kind, m) :
            mode === :adv_method_list ? _bind_adv_method_row!(i, m) :
                                        _bind_method_row!(i, mode, m, offset + i, length(items))
        end
        rows = [p[Symbol("method_row_", i)] for i in 1:EDITOR_ROWS]
        _pack!(p[:method_rows], rows, [i <= length(page_items) for i in 1:EDITOR_ROWS]; gap = EDITOR_ROWGAP)
    end
    return nothing
end

"""
    _render_overview!(cat)

Binds the page buttons of the overview to the sections of `cat` (see `_editor_sections`): a section title (if any)
spanning the row, then its buttons, `OVERVIEW_COLS` per row. The pages of the active plot (plot type and axis
variants) are highlighted. Unused buttons and titles are parked.
"""
function _render_overview!(cat)
    w, ov = manager.widgets, manager.panels[:editor_overview]
    buttons = [w[Symbol("editor_page_", j)] for j in 1:OVERVIEW_BUTTONS]
    titles = [w[Symbol("editor_section_", k)] for k in 1:OVERVIEW_SECTIONS]
    scopes = Symbol[]
    row, nb, nt = 0, 0, 0
    for (title, section) in _editor_sections(cat)
        if !isempty(title) && nt < OVERVIEW_SECTIONS
            nt += 1
            titles[nt].text[] = title
            _place!(titles[nt], ov, row += 1, 1:OVERVIEW_COLS)
        end
        for (i, s) in enumerate(section)
            nb < OVERVIEW_BUTTONS || break
            nb += 1
            push!(scopes, s)
            btn = buttons[nb]
            btn.label[] = _scope_button_label(cat, s)
            active = cat === :ui ? _ui_scope_active(s) : cat === :plot && s === _public_style(manager.widgets[:plot_style].selection[])
            btn.buttoncolor[] = active ? RGBf(0.65, 0.78, 1.0) : RGBf(0.88, 0.92, 1.0)
            (i - 1) % OVERVIEW_COLS == 0 && (row += 1)
            _place!(btn, ov, row, (i - 1) % OVERVIEW_COLS + 1)
        end
    end
    foreach(_park!, buttons[nb + 1:end])
    foreach(_park!, titles[nt + 1:end])
    _trim_rows!(ov)
    size(ov)[1] > 1 && rowgap!(ov, EDITOR_ROWGAP)
    manager.editor_page_scopes = scopes
    return nothing
end

"""
    show_editor_page!(tab::Symbol, scope = nothing; page = 1)

Opens a page of the editor in the tab `tab`: in the UI tab the rows of `scope` (e.g. `:hud`, `:x_axis_nd`,
`:lines_1d`, `:methods` for the display names of the methods) or the overview (`scope = nothing`); the Shared tab has
one page; in the Methods tab a method, the drawing order (`ORDER_VIEW`) or the method list (`nothing`); in the
Advanced tab `:shared`, `:sweep`, `:config`, a method, the method list (`ADV_METHODS`) or the overview. In the Files
tab `EXPORT_SETTINGS`, `RESOLUTION_SETTINGS`, `PRESET_LIST` or `PRESET_FILE` (with `manager.preset_kind` /
`preset_name`), and `nothing` for the Files panel; in the Plot tab `STYLE_CHOOSER`, the page of all plot styles.
`page` selects the page of a long list. A no-op without an open window.
"""
function show_editor_page!(tab::Symbol, scope = nothing; page::Int = 1)
    (tab in EDITOR_TABS || haskey(TAB_EDITOR_PAGES, tab)) ||
        throw(ArgumentError("unknown editor tab :$tab (editor tabs: $(join((EDITOR_TABS..., keys(TAB_EDITOR_PAGES)...), ", ")))"))
    manager.editor_view[tab] = (scope, page)
    # the Files and Plot tabs switch between their panels and the editor
    manager.active_tab[] === tab && !haskey(TAB_EDITOR_PAGES, tab) ? _render_editor!() : show_tab!(tab)
    return nothing
end

# The page entry bound to row `i`: (category, scope, key, target), or `nothing`.
function _editor_row_binding(i::Int)
    tab = manager.active_tab[]
    _editor_tab(tab) || return nothing
    scope, _ = _view(tab)
    _editor_mode(tab, scope) === :rows || return nothing
    i > length(manager.editor_row_keys) && return nothing
    cat = _scope_cat(tab, scope)
    target = _editor_target(cat, scope)
    isnothing(target) && return nothing
    return (cat, scope, manager.editor_row_keys[i], target)
end

"""
    _set_method_active!(m, active) -> Bool

Activates (appends to `defaults`, the drawing order) or deactivates a method of the bound configuration and flags
*Run Simulation*. Returns whether something changed.
"""
function _set_method_active!(m::Symbol, active::Bool)
    config = manager.active_config
    isnothing(config) && return false
    defaults = Symbol[Symbol(x) for x in unique(config.defaults)]
    if active
        m in defaults && return false
        push!(defaults, m)
    else
        m in defaults || return false
        filter!(!=(m), defaults)
    end
    config.defaults = defaults
    manager.flags[:Simulation][] = true
    _status!("$m $(active ? "activated" : "deactivated"). Run Simulation to apply.", :ok)
    return true
end

"""
    _move_method!(m, step) -> Bool

Moves an active method `step` places in the drawing order (`defaults`; -1 is up) and flags *Run Simulation*.
Returns whether it moved.
"""
function _move_method!(m::Symbol, step::Int)
    config = manager.active_config
    isnothing(config) && return false
    defaults = Symbol[Symbol(x) for x in unique(config.defaults)]
    i = findfirst(isequal(m), defaults)
    j = isnothing(i) ? 0 : i + step
    1 <= j <= length(defaults) || return false
    defaults[i], defaults[j] = defaults[j], defaults[i]
    config.defaults = defaults
    manager.flags[:Simulation][] = true
    _status!("$m moved to position $j. Run Simulation to apply the order.", :ok)
    return true
end

# The buttons of method row `i`: active/off or Edit in the list, ▲ or ▼ in the drawing order.
function _method_row_action!(i::Int, which::Symbol)
    manager.active_tab[] === :methods || return nothing
    manager.locks[:Simulation] && return nothing
    scope, _ = get(manager.editor_view, :methods, (nothing, 1))
    mode = _editor_mode(:methods, scope)
    (mode in (:method_list, :method_order) && i <= length(manager.editor_row_keys)) || return nothing
    m = manager.editor_row_keys[i]
    if mode === :method_list
        which === :b && return show_editor_page!(:methods, m)
        _set_method_active!(m, !(m in manager.active_config.defaults))
    else
        _move_method!(m, which === :a ? -1 : 1)
    end
    _render_editor!()
    return nothing
end

"""
    _apply_editor_input!(cat, scope, key, target, s, tb) -> Bool

Applies text typed into the value box `tb` of a row to `target[key]`: `default` restores the default (see
`_editor_default`), labels are set as text, everything else is parsed with the safe literal parser
(`_parse_editor_input`, see `_valid_editor_value`). Colours are validated. Simulation parameters that are objects
(structs, functions, `_csv_object`) are not changed: they come from the source files. Returns whether something
changed; problems are reported as warnings.
"""
function _apply_editor_input!(cat, scope, key, target, s::AbstractString, tb)
    if cat === :simulation && haskey(target, key) && _csv_object(target[key])
        _report(:warn, _object_refusal(key))
        return false
    end
    try
        if cat === :labels && key isa Pair   # a swept value (Labels → Swept Values): its name; none for `default` / `<empty>`
            _set_value_name!(key, strip(s) in ("default", "<empty>") ? "" : String(s))
        elseif strip(s) == "default"
            val = _editor_default(cat, scope, key)
            if ismissing(val)
                _report(:warn, "No default value is known for '$key'.")
                return false
            end
            cat === :labels ? set_label!(key, string(val)) : (target[key] = val)
        elseif cat === :labels
            set_label!(key, strip(s) == "<empty>" ? "" : String(s))   # (as the other pages: `<empty>` is "")
        else
            val = _parse_editor_input(s, target[key])
            # one colour for the list of colours: a list of one (a tuple such as (:red, 0.5) is one colour)
            key === :colors && !(val isa AbstractVector) && _valid_color(val) && (val = Any[val])
            key === :more_insets && _valid_insets(val) && (val = Any[Tuple(e) for e in val])   # (a plain list of tuples)
            if !_valid_editor_value(s, target, key, val)
                _report(:warn, "'$key' was not changed: '$(_short(String(strip(s)), 30))' is not a valid value. " *
                               "Use numbers, :symbols, [vectors], (tuples) or \"text\" in quotes.")
                return false
            end
            # (what the renderer can draw, e.g. a frame rate above 0, then the type the option takes, as `studio_option!`
            # checks it)
            reason = cat !== :ui ? nothing :
                     something(_invalid_ui_reason(key, val),
                               Some(_option_type_reason(key, _option_default(_ui_template_scope(scope), key, target[key]), val)))
            if !isnothing(reason)
                _report(:warn, "'$key' was not changed: $(repr(val)) is not a valid $reason.")
                return false
            end
            target[key] = val
        end
        failures = manager.render_failures
        _after_editor_change!(cat, scope, key, target)
        # (a drawing that failed reports itself in the status line: keep that)
        manager.render_failures == failures && _change_status!(cat, scope, key, target)
        return true
    catch e
        @warn "Failed to apply parameter '$key': $(s)" exception=(e, catch_backtrace())
        _status!("'$key' was not changed: $(_short(sprint(showerror, e), 90))", :warn)
        return false
    end
end

"""
    _valid_editor_value(s, target, key, val) -> Bool

Whether parsed editor input may be stored. Input that is no literal at all (e.g. `[1, 2`) comes back from the parser
as text; that is only accepted where the value is text already (or quoted, `"…"`), not for numbers, symbols, vectors
and other values, so a typo can't silently change a parameter's type. Colours and colormaps may be typed as plain
text.
"""
function _valid_editor_value(s::AbstractString, target, key, val)
    txt = strip(s)
    (startswith(txt, '"') || !(val isa AbstractString || (val isa AbstractVector && any(v -> v isa AbstractString, val)))) && return true
    old = haskey(target, key) ? target[key] : nothing
    old isa AbstractString && return true
    old isa AbstractVector && val isa AbstractVector && return true   # a vector literal with texts for a vector
    key in (_COLOR_UI_KEYS..., :color_map) && return true   # checked by `_valid_ui_value` (`#1f77b4`, `red`, `viridis`)
    (isnothing(old) || old === missing) && return true
    return false
end

# Status message after an edit.
function _change_message(cat, scope, key, target)
    if cat === :labels && key isa Pair
        name = _value_label(key.first, key.second)
        return isnothing(name) ? "No name for $(_value_text(key.first, key.second))" :
                                 "Name of $(_value_text(key.first, key.second)): $(_short(name))"
    end
    cat === :labels && return "Label of $key: $(_short(get(manager.labels, key, "")))"
    val = haskey(target, key) ? _short(_editor_text(target, key)) : ""
    where = "$(_scope_label(cat, scope)) → $key = $val"
    # (a display transform that can't draw some curves says why: its warning would be replaced by this message)
    if cat === :ui && key in (:transform, :transform_reference)
        tf = _transform_state()
        isempty(tf.notes) || return "$where; " * _short(join(unique(string(k, ": ", v) for (k, v) in sort!(collect(tf.notes), by = first)), "; "), 200)
    end
    return cat === :simulation ? "$where. Run Simulation to apply." : where
end

# The status line after an editor change: the change, and a warning where the new value likely isn't meant
function _change_status!(cat, scope, key, target)
    msg = _change_message(cat, scope, key, target)
    note = cat === :ui ? _marker_unit_note(key, target) : nothing
    isnothing(note) && return _status!(msg, :ok)
    @warn "$note: `marker_size` is now in particle spacings, the size was kept (about 1 draws markers that touch: " *
          "studio_option!(:plot_style, :marker_size, 1.0))"
    return _status!("$msg; $note (marker_size is in spacings now)", :warn)
end

# The size the markers keep is in particle spacings after switching `marker_unit` to `:spacing`: a pixel size such as
# the default 8 draws markers of 8 spacings that cover their neighbours. A note when the markers are larger than
# `MARKER_SPACING_WARN` spacings; the size itself isn't changed (a loaded file draws as stored).
const MARKER_SPACING_WARN = 3
function _marker_unit_note(key, target)
    key === :marker_unit && get(target, :marker_unit, :px) === :spacing || return nothing
    ms = get(target, :marker_size, nothing)
    (ms isa Real && ms > MARKER_SPACING_WARN) || return nothing
    return "markers $(isinteger(ms) ? Int(ms) : ms) spacings wide"
end

# The button of a row: apply a preset, toggle a Bool, or restore the default.
function _editor_row_action!(cat, scope, key, target, tb)
    action = _row_action(cat, scope, target, key)
    try
        if action === :apply
            ok = cat === :simulation ? !isnothing(set_sim_preset!(key)) : set_plot_preset!(key) !== false
            ok ? _status!("Applied preset '$key'." * (cat === :simulation ? " Run Simulation to compute it." : ""), :ok) :
                 _status!("Preset '$key' could not be applied (see the log).", :warn)
        elseif action === :toggle
            target[key] = !target[key]
            failures = manager.render_failures
            _after_editor_change!(cat, scope, key, target)
            manager.render_failures == failures && _change_status!(cat, scope, key, target)
        elseif action === :cycle   # the next choice (after the last one: the first)
            choices = _row_choices(key)
            i = findfirst(isequal(get(target, key, nothing)), choices)
            _apply_editor_input!(cat, scope, key, target, repr(choices[mod1(something(i, 0) + 1, length(choices))]), tb) ||
                return nothing
        elseif action === :reset
            _apply_editor_input!(cat, scope, key, target, "default", tb) || return nothing
        end
    catch e
        @warn "Failed to apply '$key'." exception=(e, catch_backtrace())
        _status!("Failed to apply '$key': $(_short(sprint(showerror, e), 90))", :error)
    end
    _render_editor!()
    return nothing
end

"""
    _setup_editor_interactions!()

Connects the fixed editor widgets: the page buttons of the overview open a scope, ◀ Back returns to the overview,
◀ ▶ turn pages, and each row writes its value box into the dictionary of the page (`_apply_editor_input!`) or runs
its button (`_editor_row_action!`). In the Methods tab the method rows activate, edit or move a method
(`_method_row_action!`), and the tools switch the listed methods and the drawing order view. Rows and buttons look up what they are bound to when used, so rebinding a page
needs no new listeners. The editor is redrawn when the active methods change.
"""
function _setup_editor_interactions!()
    w = manager.widgets
    for i in 1:EDITOR_ROWS
        tb = w[Symbol("editor_row_", i, "_text")]
        manager.listeners[Symbol("Editor_Row_Text_", i)] = on(tb.stored_string) do s
            s isa AbstractString || return
            manager.locks[:Simulation] && return  # a simulation is running
            mode = _active_editor_mode()
            if mode === :preset_file
                return _set_preset_value!(i, s)
            elseif mode === :resolution
                i <= length(manager.editor_row_keys) || return
                return _set_resolution_from_ui!(manager.editor_row_keys[i], s)
            elseif mode === :raw_rows
                i <= length(manager.editor_row_keys) || return
                return _apply_raw_input!(first(manager.editor_view[:advanced]), manager.editor_row_keys[i], s)
            end
            b = _editor_row_binding(i)
            isnothing(b) && return
            _apply_editor_input!(b..., s, tb) && _render_editor!()
        end
        manager.listeners[Symbol("Editor_Row_Button_", i)] = on(w[Symbol("editor_row_", i, "_button")].clicks) do _
            manager.locks[:Simulation] && return
            mode = _active_editor_mode()
            if mode === :preset_file
                return _delete_preset_row!(i)
            elseif mode === :resolution
                i <= length(manager.editor_row_keys) || return
                return _set_resolution_from_ui!(manager.editor_row_keys[i], "default")
            elseif mode === :raw_rows
                i <= length(manager.editor_row_keys) || return
                return _delete_raw_key!(first(manager.editor_view[:advanced]), manager.editor_row_keys[i])
            end
            b = _editor_row_binding(i)
            isnothing(b) && return
            _editor_row_action!(b..., tb)
        end
    end
    for j in 1:OVERVIEW_BUTTONS
        manager.listeners[Symbol("Editor_Page_", j)] = on(w[Symbol("editor_page_", j)].clicks) do _
            tab = manager.active_tab[]
            (_editor_tab(tab) && j <= length(manager.editor_page_scopes)) || return
            scope = manager.editor_page_scopes[j]
            tab === :plot ? _choose_plot_style!(scope) : show_editor_page!(tab, scope)
        end
    end
    manager.listeners[:Editor_Back] = on(w[:editor_back].clicks) do _
        tab = manager.active_tab[]
        _editor_tab(tab) || return
        mode = _active_editor_mode()
        mode === :preset_file ? show_editor_page!(:files, PRESET_LIST) :
        tab === :advanced && mode === :raw_rows && !(first(_view(tab)) in (:shared, :sweep, :config)) ?
            show_editor_page!(:advanced, ADV_METHODS) : show_editor_page!(tab)
    end
    manager.listeners[:Resolution_Page] = on(_ -> show_editor_page!(:files, RESOLUTION_SETTINGS), w[:resolution_button].clicks)
    for (name, kind) in ((:sim_presets_button, :simulation), (:look_presets_button, :visual))
        manager.listeners[Symbol("Preset_List_", kind)] = on(w[name].clicks) do _
            manager.preset_kind = kind
            refresh_preset_registries!()
            show_editor_page!(:files, PRESET_LIST)
        end
    end
    manager.listeners[:Preset_Add] = on(_ -> _add_preset_row!(), w[:preset_add_button].clicks)
    manager.listeners[:Raw_Add] = on(_ -> _add_raw_key!(), w[:raw_add_button].clicks)
    manager.listeners[:Method_Add] = on(_ -> _add_method!(), w[:method_add_button].clicks)
    manager.listeners[:Export_Settings] = on(_ -> show_editor_page!(:files, EXPORT_SETTINGS), w[:export_settings_button].clicks)
    for i in 1:EDITOR_ROWS, which in (:a, :b)
        manager.listeners[Symbol("Method_Row_", i, "_", which)] = on(w[Symbol("method_row_", i, "_", which)].clicks) do _
            mode = _active_editor_mode()
            if mode === :preset_list
                _guarded(() -> _preset_row_action!(i, which), which === :a ? "Applying the preset" : "Opening the preset")
            elseif mode === :adv_method_list
                i <= length(manager.editor_row_keys) || return
                m = manager.editor_row_keys[i]
                which === :a ? show_editor_page!(:advanced, m) : _delete_method!(m)
            else
                _method_row_action!(i, which)
            end
        end
    end
    manager.listeners[:Method_Filter] = on(w[:method_filter].clicks) do _
        k = findfirst(isequal(manager.method_filter), METHOD_FILTERS)
        manager.method_filter = METHOD_FILTERS[mod1(something(k, 0) + 1, length(METHOD_FILTERS))]
        show_editor_page!(:methods)
    end
    manager.listeners[:Method_Order] = on(w[:method_order].clicks) do _
        scope, _ = get(manager.editor_view, :methods, (nothing, 1))
        show_editor_page!(:methods, scope === ORDER_VIEW ? nothing : ORDER_VIEW)
    end
    for (name, step) in ((:editor_prev, -1), (:editor_next, 1))
        manager.listeners[Symbol("Editor_Page_Turn_", step)] = on(w[name].clicks) do _
            cat = manager.active_tab[]
            _editor_tab(cat) || return   # also the pages of the Files tab (preset lists and files)
            scope, page = _view(cat)
            manager.editor_view[cat] = (scope, page + step)
            _render_editor!()
        end
    end
    manager.listeners[:Editor_Methods] = on(_ -> _render_editor!(), manager.methods)
    return nothing
end

# The text of a box: what it shows, so typed text counts even if Enter was not pressed (the stored string lags behind
# until then); the stored string if nothing is shown (it was set from code, which doesn't update the display).
function _box_text(tb)
    shown = String(strip(something(tb.displayed_string[], "")))
    return isempty(shown) ? String(strip(something(tb.stored_string[], ""))) : shown
end

"""
    _save_preset_from_ui!(kind) -> Bool

Saves the simulation (`kind = :simulation`) or look (`:visual`) preset named in the Name / path box of the Files
tab, with the text of the Description box. Reports the result in the status line and clears both boxes on success.
"""
function _save_preset_from_ui!(kind::Symbol)
    w = manager.widgets
    name, desc = _box_text(w[:export_text]), _box_text(w[:preset_desc_text])
    if isempty(name)
        _report(:warn, "Enter a preset name in the Name / path box.")
        return false
    end
    is_sim = kind === :simulation
    success = is_sim ? save_sim_preset(name; description = desc) : save_plot_preset(name; description = desc)
    if !success
        _status!("The preset '$name' was not saved (see the log).", :warn)
        return false
    end
    where = is_sim ? "Simulation → Presets" : "UI → Presets"
    _status!("Saved $(is_sim ? "simulation" : "look") preset '$(_preset_symbol(name))' (apply it under $where).", :ok)
    Makie.reset!(w[:export_text])
    Makie.reset!(w[:preset_desc_text])
    return true
end

# ==============================================================================
# --- THE STATIC PANEL DRAW (the export and the private panel renderer) ---
# ==============================================================================
# The export and `_render_panel!` draw the studio's plots into a figure of their own by the same steps: stop an
# animation, hold the camera, switch the window's plot listeners off, build the plots with `setup_render_lift!` into
# the other layout (it takes over the listener slots `manager.listeners[:Plot]`, … and the plot caches), copy the
# window's view (limits, 3D camera), and afterwards switch the new listeners off and rebuild the window. See
# AGENTS.md (*Static panel draw and the private panel renderer*).

# Stops a playing animation (it would move the slider while a figure is drawn or recorded)
function _stop_animation!()
    manager.is_animating[] || return nothing
    manager.is_animating[] = false
    timer = manager.animation_timer[]
    isnothing(timer) || close(timer)
    manager.animation_timer[] = nothing
    return nothing
end

# Locks the camera to the window's view for the draw; returns whether it was locked before
function _hold_camera!(plot_layout::GridLayout)
    was_locked = manager.camera_locked[]
    manager.camera_locked[] = true
    extract_and_store_camera_state!(plot_layout)
    return was_locked
end

# Switches the listeners of the window's plots off (they would draw into the caches the new figure takes over)
function _shut_down_window_plots!()
    for obs in manager.main_render_observers; off(obs); end
    empty!(manager.main_render_observers)
    return nothing
end

_plot_axes_of(layout::GridLayout) = Any[c.content for c in layout.content if c.content isa Union{Axis, Axis3}]

# The plot areas of the axes as drawn (width, height in units, `_drawn_plot_rect`)
_drawn_axis_sizes(axes) = [(r = _drawn_plot_rect(a); (Float64(r.widths[1]), Float64(r.widths[2]))) for a in axes]

# The plot area of an axis as drawn, in units of its figure from the bottom left: its layout cell, or for a 2D axis
# with a fixed aspect (`axis_general.aspect = :equal`) the part of the cell it fills, centred in it as Makie places
# its scene (not rounded to whole units like the scene's viewport). In a grid of subplots an equal-aspect axis can be
# smaller than its cell: a row is as high as its tallest plot
function _drawn_plot_rect(ax)
    box = ax.layoutobservables.computedbbox[]
    (ax isa Axis && !isnothing(ax.aspect[])) || return box
    a, lims = ax.aspect[], ax.finallimits[]
    r = a isa DataAspect ? abs(lims.widths[1] / lims.widths[2]) : a isa Makie.AxisAspect ? Float64(a.aspect) : Float64(a)
    w, h = Float64.(box.widths)
    (isfinite(r) && r > 0 && w > 0 && h > 0) || return box
    mw, mh = w / h >= r ? (h * r, h) : (w, w / r)
    return Makie.Rect2d(box.origin[1] + (w - mw) / 2, box.origin[2] + (h - mh) / 2, mw, mh)
end

"""
    _draw_static_panel!(fig::Figure, layout::GridLayout, plot_layout::GridLayout) -> (listeners, axes)

Draws the plots of the bound configuration with the current look into `layout` (a layout of `fig`) and gives its
axes the view of the window's axes (`plot_layout`: limits, reversed directions, the 3D camera). Returns the listeners
`setup_render_lift!` connected (the caller switches them off, see `_release_static_panel!`) and the new axes. Expects
the window's plot listeners off (`_shut_down_window_plots!`) and the camera held (`_hold_camera!`).
"""
function _draw_static_panel!(fig::Figure, layout::GridLayout, plot_layout::GridLayout)
    ptype_sym = manager.widgets[:plot_style].selection[]
    obs = setup_render_lift!(fig, layout, Val(ptype_sym))
    try
        _copy_view_after_plot!(_plot_axes_of(plot_layout), _plot_axes_of(layout))
        # (the limits are final: an equal aspect keeps the axis width, the height follows them)
        _fit_equal_aspect!(_plot_axes_of(layout))
    catch
        foreach(off, obs)   # (the caller doesn't get them: they would draw into the figure with every plot step)
        rethrow()
    end
    return obs, _plot_axes_of(layout)
end

function _copy_view_after_plot!(current_axes, new_axes)
    manager.triggers[:Plot][] += 1

    for (c_ax, e_ax) in zip(current_axes, new_axes)
        if c_ax isa Axis3
            e_ax.azimuth[] = c_ax.azimuth[]
            e_ax.elevation[] = c_ax.elevation[]
            e_ax.perspectiveness[] = c_ax.perspectiveness[]

            lims = c_ax.finallimits[]
            _limits!(e_ax, lims.origin[1], lims.origin[1] + lims.widths[1],
                           lims.origin[2], lims.origin[2] + lims.widths[2],
                           lims.origin[3], lims.origin[3] + lims.widths[3];
                     xrev = c_ax.xreversed[], yrev = c_ax.yreversed[], zrev = c_ax.zreversed[])
        elseif c_ax isa Axis
            lims = c_ax.finallimits[]
            _limits!(e_ax, lims.origin[1], lims.origin[1] + lims.widths[1],
                           lims.origin[2], lims.origin[2] + lims.widths[2];
                     xrev = c_ax.xreversed[], yrev = c_ax.yreversed[])
        end
    end
    return nothing
end

# Switches the listeners of a drawn static figure off (also after a failure: they would draw into it again)
function _release_static_panel!(obs)
    manager.export_axis_px = nothing   # (the window keeps its Plot Width and Height)
    isnothing(obs) || foreach(off, obs)
    manager.is_exporting = false
    return nothing
end

# Gives the camera back and rebuilds the window's plots (their listeners, caches and listener slots)
function _restore_window_plots!(master_fig, was_locked::Bool)
    manager.camera_locked[] = was_locked
    if !was_locked
        manager.camera_cache = Dict{Symbol, Any}()
    end
    manager.skip_next_camera_extract = was_locked   # (consumed by the rebuild of a locked camera only)
    manager.triggers[:Layout][] += 1
    # Force the OpenGL context to bring the main window back to life (not without a window: CairoMakie
    # would open the image in a viewer, which never returns in a headless session)
    _backend_name() in (:CairoMakie, :none) || display(master_fig)
    return nothing
end


# --- the private panel renderer (publication figures, phase 1: not exported, no public API yet) ---------------

# The plot styles `_render_panel!` draws: the ones its fidelity tests cover (the figures-1 test group, "Panel renderer
# seam" and "Particle styles in render_figure"). Others are refused until they are tested, rather than drawn in a way
# nobody checked.
const _PANEL_STYLES = (:lines_1d, :heatmap_flat, :heatmap_surface, :scatter_1d, :scatter_2d, :scatter_lines)

"""
    _render_panel!(fig::Figure, target::GridLayout; axis_size = <the export setting>) -> Vector{Any}

Draws the studio's plots, as the export would (the bound configuration with its look: one *panel*), into `target`, a
layout of the caller's `fig`, and returns the new axes. Private (phase 1 of the publication figures): the same steps
as the export (`_draw_static_panel!`), without writing anything; the caller lays out and saves `fig` (with
CairoMakie). The panel is frozen when the function returns: its listeners are off, it holds its own plot objects
and data, and later changes of the studio (another configuration, another panel) don't reach it.

Afterwards (also after an error) the window's listeners, plots and camera are back as they were; after an error,
`target` is emptied. Refused (an error, nothing drawn): a plot style not in `_PANEL_STYLES`, stored runs that can't be
shown, a reference that couldn't be evaluated (`manager.reference_failures`), runs missing from the store (computing
off), runs whose files can't be read (failed tasks of the last run), a
pending Run Simulation, Apply Layout, Update Plot, window rebuild or dimension change, nothing plotted, a plot that
shows no finite value (only axes), an invalid `axis_size` (as the export setting, `[]` for the window's size).
"""
function _render_panel!(fig::Figure, target::GridLayout; axis_size = get(manager.ui[:export], :axis_size, Any[]))
    master_fig = _studio_window()
    plot_layout = _plot_layout()
    style = manager.widgets[:plot_style].selection[]
    style in _PANEL_STYLES ||
        throw(ArgumentError("the panel renderer doesn't support the plot style :$style yet (supported: " *
                            join(repr.(_PANEL_STYLES), ", ") * ")"))
    isempty(manager.load_failures) ||
        throw(ErrorException("panel not drawn: some stored runs can't be shown (" * join(manager.load_failures, "; ") * ")"))
    isempty(manager.reference_failures) ||
        throw(ErrorException("panel not drawn: the reference solution could not be evaluated (" *
                             _short(join(manager.reference_failures, "; "), 300) * "); the studio leaves it out"))
    isempty(manager.missing_runs) ||
        throw(ErrorException("panel not drawn: $(length(manager.missing_runs)) run(s) of the configuration are not " *
                             "in the store ($(get_save_path())); computing is off for panels"))
    isempty(manager.failed_runs) ||
        throw(ErrorException("panel not drawn: $(length(manager.failed_runs)) run(s) of the configuration can't be " *
                             "shown (their files in the store can't be read): " *
                             _short(join(("$(_run_label(first(f))): $(last(f))" for f in manager.failed_runs), "; "), 300)))
    pending = [k for k in (:Simulation, :Layout, :Plot) if manager.flags[k][]]
    isnothing(manager.csv_cache) || push!(pending, :Rebuild)       # (a loaded CSV waiting for the window it needs)
    isnothing(manager.pending_domain) || push!(pending, :Dimensions)   # (data with axes the window doesn't have)
    isempty(pending) ||
        throw(ErrorException("panel not drawn: changes are pending ($(join(pending, ", "))); apply them first"))
    (isempty(manager.plot_data[]) || isempty(_plot_axes_of(plot_layout))) &&
        throw(ErrorException("panel not drawn: nothing is plotted"))
    reason = _invalid_ui_reason(:axis_size, axis_size)
    isnothing(reason) || throw(ArgumentError("axis_size = $(repr(axis_size)) is not a valid $reason"))

    _stop_animation!()
    was_locked = manager.camera_locked[]   # (held inside the `try`: an interrupt while holding it still gives it back)
    obs = nothing
    failures = manager.render_failures
    try
        _hold_camera!(plot_layout)
        _shut_down_window_plots!()
        manager.export_axis_px = _export_axis_px(axis_size)
        obs, axes = _draw_static_panel!(fig, target, plot_layout)
        manager.render_failures == failures ||
            error("the plots could not be drawn for the panel (" * _short(_status_text(), 120) * ")")
        # (every plot of the panel shows values: not only axes, e.g. a transform whose values are all NaN, a missing
        # axis selection or a comparison subplot without a method that can be drawn)
        checked = _subplot_axes(axes, target)
        data_plots = _panel_data_plots(checked)
        views = [_axis_data_view(ax, data_plots) for ax in checked]
        empty_axes = findall(!=(:shown), views)
        isempty(empty_axes) ||
            error("panel not drawn: nothing is plotted in plot $(join(empty_axes, ", ")) of $(length(checked)) (" *
                  _empty_axes_reason(checked, views, empty_axes) * ")")
        # (the next plot step deletes the legends of categories it finds here: these belong to the panel now)
        empty!(manager.category_legends)
        return axes
    catch
        for c in copy(target.content)   # (no half-drawn panel in the caller's figure)
            c.content isa Makie.Block && delete!(c.content)
        end
        trim!(target)
        rethrow()
    finally
        _release_static_panel!(obs)
        _restore_window_plots!(master_fig, was_locked)
    end
end

# The subplots among the axes drawn into `layout`: without the zoom insets (`_draw_insets!`), which show copies of
# their subplot's curves and are no plot of their own
function _subplot_axes(axes, layout)
    insets = get(manager.inset_axes, objectid(layout), Any[])
    return Any[ax for ax in axes if !any(ia -> ia === ax, insets)]
end

# The plot types that show data (a panel's axis must have one with a finite value; text, reference lines and markers
# of the look don't count)
const _DATA_PLOT_TYPES = (:lines, :scatter, :scatterlines, :heatmap, :surface, :image, :contour, :contourf, :contour3d,
                          :mesh, :meshscatter, :band, :stairs, :barplot, :volume)

# Whether a drawn axis shows at least one value that can be drawn (a finite point or cell of a data plot, inside the
# axis limits where that can be read: `_axis_data_view`). With `data` (the panel's data plots, `_panel_data_plots`), only
# those count: a reference slope or line of the look is a `lines` plot as well, but no data.
_axis_shows_values(ax, data = nothing) = _axis_data_view(ax, data) === :shown

# How a drawn axis shows its data plots (see `_axis_shows_values`): `:shown` when a value that can be drawn lies in
# its view, `:outside_particles` / `:outside` when there are such values but all lie outside the axis limits (only
# particle clouds among those plots / other plots too), `:empty` when there is no value that can be drawn. The view is
# tested for every data plot of a 2D axis and for scatters; whatever can't be read counts as shown, so the test can
# miss an empty axis but never refuse one that shows something.
function _axis_data_view(ax, data = nothing)
    plots = Any[]
    stack = Any[p for p in ax.scene.plots if isnothing(data) || p in data]
    while !isempty(stack)
        p = pop!(stack)
        Makie.plotkey(p) in _DATA_PLOT_TYPES ? push!(plots, p) : append!(stack, p.plots)
    end
    flat = ax isa Makie.Axis
    outside = Any[]
    for p in plots
        v = _plot_view(p, flat)
        v === :shown && return :shown
        v === :outside && push!(outside, p)
    end
    isempty(outside) && return :empty
    particles = all(p -> p isa Scatter && !_is_external_series(p), outside)
    return particles ? :outside_particles : :outside
end

function _is_external_series(p)
    try
        return to_value(p.label) == "External Series"
    catch e
        e isa InterruptException && rethrow()
        return false
    end
end

# The reason given when the axes `idx` of a panel show nothing (their `_axis_data_view`s in `views`): values outside the
# axis limits name the limits; no value at all quotes the studio's status line
function _empty_axes_reason(axes, views, idx)
    parts = map(idx) do i
        v = views[i]
        what = v === :empty ? "only axes: no value that can be drawn" :
               (v === :outside_particles ? "all particles lie" : "all values lie") * " outside the axis limits" *
               _limits_text(axes[i])
        length(idx) > 1 ? "plot $i: $what" : what
    end
    s = join(parts, "; ")
    any(i -> views[i] === :empty, idx) && (s *= "; the studio says: " * _short(_status_text(), 200))
    return s
end

# The limits of an axis as text, " (x: a…b, y: c…d)", or "" when they can't be read
function _limits_text(ax)
    try
        r = to_value(ax.finallimits)
        o, w = r.origin, r.widths
        num(x) = string(round(Float64(x); sigdigits = 4))
        return " (" * join(("$n: $(num(o[k]))…$(num(o[k] + w[k]))" for (k, n) in zip(eachindex(o), ("x", "y", "z"))), ", ") * ")"
    catch e
        e isa InterruptException && rethrow()
        return ""
    end
end

# The plots of the studio's data just drawn into `axes`: the primitives of the plot caches (`Render.jl`) and the
# External Series
function _panel_data_plots(axes)
    out = Base.IdSet{Any}()
    for caches in values(manager.caches), cache in values(caches)
        foreach(p -> push!(out, p), values(cache.primitives))
    end
    for ax in axes, p in ax.scene.plots
        label = try
            to_value(p.label)
        catch e
            e isa InterruptException && rethrow()
            nothing
        end
        label == "External Series" && push!(out, p)
    end
    return out
end
_plot_shows_values(p, flat::Bool = true) = _plot_view(p, flat) === :shown

# How a data plot shows its values: `:shown`, `:outside` (finite values, none in the view) or `:empty` (no finite
# value). `flat`: the plot is in a 2D axis (only there the view of other plots than scatters is tested).
function _plot_view(p, flat::Bool = true)
    p isa Scatter && return _scatter_view(p)
    conv = try
        p.converted[]   # (the arguments: the points of a line, x, y and the matrix of a heatmap or surface)
    catch e
        e isa InterruptException && rethrow()
        return :shown   # (a plot whose values can't be read here: not counted as empty)
    end
    v = last(conv)   # (the values: the points of a line, the matrix of a heatmap or surface)
    v isa AbstractArray || return :shown
    isempty(v) && return :empty
    finite = eltype(v) <: Real ? any(isfinite, v) : any(x -> x isa Union{Real, Makie.VecTypes} ? all(isfinite, x) : true, v)
    finite || return :empty
    flat || return :shown
    return _values_in_view(p, conv) === false ? :outside : :shown
end

# Whether a data plot of a 2D axis draws something inside the axis limits (its scene, in pixels: the values projected
# with the axis' scale and limits, so log and symlog scales are handled), or `nothing` when that can't be read here.
# Lines and scatter lines: the segment between two neighbouring finite points meets the view (a segment crossing the
# view with both ends outside counts), stairs: the box of two such points overlaps it, or a finite point without
# finite neighbours lies in it; bands: the box of two
# neighbouring pairs of lower and upper points; heatmaps, images, surfaces and contours: the extent of their finite
# cells. The view is widened by the line width and marker size and a few pixels; a position the projection can't
# give (beyond a log scale) counts as seen.
function _values_in_view(p, conv)
    try
        to_value(p.space) === :data || return nothing
        w, h = Float64.(Makie.widths(Makie.viewport(Makie.parent_scene(p))[]))
        (w > 0 && h > 0) || return nothing
        size1(k) = (x = try
            to_value(getproperty(p, k))
        catch e
            e isa InterruptException && rethrow()
            nothing
        end; x isa Real && isfinite(x) ? Float64(x) : x isa Makie.VecTypes ? Float64(maximum(x)) : 0.0)
        pad = 3.0 + max(size1(:linewidth), size1(:markersize))
        inbox(a, b) = max(a[1], b[1]) >= -pad && min(a[1], b[1]) <= w + pad &&
                      max(a[2], b[2]) >= -pad && min(a[2], b[2]) <= h + pad
        # (a straight segment, as lines draw it on the screen also on log scales, meets the widened view: Liang-Barsky)
        function crosses(a, b)
            t0, t1 = 0.0, 1.0
            d = (b[1] - a[1], b[2] - a[2])
            for (q, r) in ((-d[1], a[1] + pad), (d[1], w + pad - a[1]), (-d[2], a[2] + pad), (d[2], h + pad - a[2]))
                if q == 0
                    r < 0 && return false
                else
                    t = r / q
                    q < 0 ? (t0 = max(t0, t)) : (t1 = min(t1, t))
                    t0 > t1 && return false
                end
            end
            return true
        end
        fin(q) = all(isfinite, q)
        key = Makie.plotkey(p)
        is2(x) = x isa AbstractVector && eltype(x) <: Makie.VecTypes && all(q -> length(q) == 2, x)
        if key in (:lines, :scatterlines, :stairs) && length(conv) == 1 && is2(conv[1])
            P = conv[1]
            S = _project_points(p, P)
            n = length(P)
            for i in 1:n
                fin(P[i]) || continue
                if i < n && fin(P[i + 1])
                    (fin(S[i]) && fin(S[i + 1])) || return true
                    (key === :stairs ? inbox(S[i], S[i + 1]) : crosses(S[i], S[i + 1])) && return true
                elseif !(i > 1 && fin(P[i - 1]))   # (a point without finite neighbours)
                    fin(S[i]) || return true
                    inbox(S[i], S[i]) && return true
                end
            end
            return false
        elseif key === :band && length(conv) == 2 && is2(conv[1]) && is2(conv[2]) && length(conv[1]) == length(conv[2])
            L, U = conv
            SL, SU = _project_points(p, L), _project_points(p, U)
            n = length(L)
            for i in 1:n
                ok(j) = fin(L[j]) && fin(U[j])
                ok(i) || continue
                js = i < n && ok(i + 1) ? (i, i + 1) : (i,)
                all(j -> fin(SL[j]) && fin(SU[j]), js) || return true
                xs = [q[1] for j in js for q in (SL[j], SU[j])]
                ys = [q[2] for j in js for q in (SL[j], SU[j])]
                inbox((minimum(xs), minimum(ys)), (maximum(xs), maximum(ys))) && return true
            end
            return false
        elseif key in (:heatmap, :image, :surface, :contour, :contourf) && length(conv) == 3 && conv[3] isa AbstractMatrix
            x, y, z = conv
            cell(c) = !(c isa Real) || isfinite(c)
            I = findall(i -> any(cell, view(z, i, :)), axes(z, 1))
            J = findall(j -> any(cell, view(z, :, j)), axes(z, 2))
            (isempty(I) || isempty(J)) && return false
            # (the extent of the finite cells, a little more: the coordinates of the cells next to them, whether
            # `x` and `y` give the centres or the edges of the cells)
            function extent(c, idx, n)
                if c isa AbstractVector{<:Real} && length(c) in (n, n + 1)
                    lo, hi = c[max(first(idx) - 1, 1)], c[min(last(idx) + 1, length(c))]
                    return min(lo, hi), max(lo, hi)
                end
                vals = [Float64(q) for q in c if q isa Real && isfinite(q)]   # (a matrix of a surface, the end points of an image)
                isempty(vals) && return nothing
                return extrema(vals)
            end
            ex, ey = extent(x, I, size(z, 1)), extent(y, J, size(z, 2))
            (isnothing(ex) || isnothing(ey)) && return nothing
            S = _project_points(p, [Makie.Point2d(a, b) for a in ex for b in ey])
            all(fin, S) || return true
            xs, ys = first.(S), last.(S)
            return inbox((minimum(xs), minimum(ys)), (maximum(xs), maximum(ys)))
        end
        return nothing
    catch e
        e isa InterruptException && rethrow()
        return nothing
    end
end

# `Makie.plot_to_screen` of the points `P` of the plot `p`; a point the projection can't take (e.g. a value <= 0 on a
# log scale) gets the position (NaN, NaN)
function _project_points(p, P)
    try
        return Makie.plot_to_screen(p, collect(P))
    catch e
        e isa InterruptException && rethrow()
    end
    return map(P) do q
        try
            Makie.Point2d(Makie.plot_to_screen(p, [q])[1])
        catch e
            e isa InterruptException && rethrow()
            Makie.Point2d(NaN, NaN)
        end
    end
end

# Whether a scatter draws a marker that can be seen: a point at a finite position, with a marker of positive size,
# whose colour is visible (a finite value whose colour in the colour map (or the clip colour beyond its range) isn't
# transparent, or the colour of missing values when that isn't transparent; a colour of its own that isn't
# transparent, as the categories give a value without one), and the plot not fully transparent. A cloud with no
# particle, whose values are all missing, whose markers have size 0 or whose colours are all transparent shows nothing.
_scatter_shows_values(p) = _scatter_view(p) === :shown

# The same as `_plot_view`: `:shown`, `:outside` (markers that would show, none reaching into the axis limits) or
# `:empty`
function _scatter_view(p)
    pts, col, nanc, ms, cmap, cr = try
        last(p.converted[]), to_value(p.color), Makie.to_color(to_value(p.nan_color)), to_value(p.markersize),
        to_value(p.colormap), to_value(p.colorrange)
    catch e
        e isa InterruptException && rethrow()
        return :shown   # (a scatter whose values can't be read here: not counted as empty)
    end
    pts isa AbstractArray || return :shown
    opt(k) = try
        to_value(getproperty(p, k))
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    alpha = opt(:alpha)
    alpha isa Real && !(alpha > 0) && return :empty
    placed(x) = x isa Union{Real, Makie.VecTypes} ? all(isfinite, x) : true
    sized(m) = m isa Real ? isfinite(m) && m > 0 : m isa Makie.VecTypes ? all(x -> isfinite(x) && x > 0, m) : true
    persize = ms isa AbstractVector && length(ms) == length(pts)
    persize || sized(ms) || return :empty
    inview = _scatter_in_view(p, pts, ms, persize)   # (`nothing`: the view can't be read, every point counts)
    shown(i, v = true) = placed(pts[i]) && (!persize || sized(ms[i])) && (!v || isnothing(inview) || inview[i])
    visible(c) = try
        Makie.alpha(Makie.to_color(c)) > 0
    catch
        true
    end
    # (the colour a finite value gets: the colour map over the colour range, the clip colours beyond it)
    cm = try
        Makie.to_colormap(cmap)
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    finite = col isa AbstractArray ? [c for c in col if c isa Real && isfinite(c)] : Real[]
    lo, hi = cr isa Union{Tuple, AbstractVector} && length(cr) == 2 && all(x -> x isa Real, cr) ? Float64.(Tuple(cr)) :
             isempty(finite) ? (0.0, 1.0) : Float64.(extrema(finite))
    lowclip, highclip = opt(:lowclip), opt(:highclip)
    function mapped(v::Real)
        (isnothing(cm) || isempty(cm)) && return true
        v < lo && !(isnothing(lowclip) || lowclip isa Makie.Automatic) && return visible(lowclip)
        v > hi && !(isnothing(highclip) || highclip isa Makie.Automatic) && return visible(highclip)
        t = hi > lo ? clamp((v - lo) / (hi - lo), 0.0, 1.0) : 0.5
        x = 1 + t * (length(cm) - 1)
        return Makie.alpha(cm[floor(Int, x)]) > 0 || Makie.alpha(cm[ceil(Int, x)]) > 0
    end
    seen(c::Real) = isfinite(c) ? mapped(c) : Makie.alpha(nanc) > 0
    seen(c) = visible(c)
    drawn(i, v) = shown(i, v) && (!(col isa AbstractArray) ? seen(col) :   # (one colour for all)
                                   length(col) == length(pts) ? seen(col[i]) : true)
    any(i -> drawn(i, true), eachindex(pts)) && return :shown
    return any(i -> drawn(i, false), eachindex(pts)) ? :outside : :empty
end

# Which markers of a scatter reach into the visible area of its axis (its scene, in pixels: the position projected
# with the axis' scale and limits, the marker's size around it, so a marker crossing the edge counts), or `nothing`
# when that can't be read here. A cloud whose particles all lie outside the axis limits draws nothing.
function _scatter_in_view(p, pts, ms, persize)
    try
        to_value(p.space) === :data || return nothing
        mspace = to_value(p.markerspace)
        mspace in (:pixel, :data) || return nothing
        w, h = Makie.widths(Makie.viewport(Makie.parent_scene(p))[])
        (w > 0 && h > 0 && eltype(pts) <: Makie.VecTypes && !isempty(pts)) || return nothing
        P = collect(pts)
        c = Makie.plot_to_screen(p, P)
        # (the extent around the centre: the whole marker size each way, more than it covers, so no visible marker
        # is missed; in data space projected like the position)
        size1(m) = m isa Real ? Float64(m) : m isa Makie.VecTypes ? Float64(maximum(m)) : Inf
        reach = if mspace === :pixel
            [(r = size1(persize ? ms[i] : ms); (r, r)) for i in eachindex(P)]
        else
            d = [(r = size1(persize ? ms[i] : ms); typeof(P[i])(ntuple(_ -> r, length(P[i])))) for i in eachindex(P)]
            hi, lo = Makie.plot_to_screen(p, P .+ d), Makie.plot_to_screen(p, P .- d)
            [(max(abs(hi[i][1] - c[i][1]), abs(lo[i][1] - c[i][1])), max(abs(hi[i][2] - c[i][2]), abs(lo[i][2] - c[i][2])))
             for i in eachindex(P)]
        end
        return map(eachindex(P)) do i
            (x, y), (rx, ry) = c[i], reach[i]
            # (a position or extent the projection can't give, e.g. beyond a log scale: counted as seen)
            all(isfinite, (x, y, rx, ry)) || return true
            return x + rx >= 0 && x - rx <= w && y + ry >= 0 && y - ry <= h
        end
    catch e
        e isa InterruptException && rethrow()
        return nothing
    end
end

# The setting of computing the user has: while stored runs are shown, what the next configuration gets
_compute_setting() = isempty(manager.opened_files) ? _COMPUTE[] : something(manager.compute_before, true)

# Sets it without a status message; while stored runs are shown computing stays off (`_enter_opened!`)
function _set_compute_setting!(on::Bool)
    if isempty(manager.opened_files)
        _COMPUTE[] = on
    else
        manager.compute_before = on
        _COMPUTE[] = false
    end
    _sync_data_buttons!()
    return nothing
end

# PDEStudioCore's opt-in cache of conversions (`enable_cache!`): loading data at another resolution or in the other
# representation appends the conversion to the run file when it is on
_conversion_cache_on() = isdefined(PDEStudioCore, :_ENABLE_CONV_CACHE) && PDEStudioCore._ENABLE_CONV_CACHE[] === true

"""
    _render_panel_csv!(fig::Figure, target::GridLayout, csv::AbstractString; axis_size) -> Vector{Any}

Loads the state file `csv` (TOML or CSV) into the open studio as *Load* and *Run Simulation* do (`set_sim_config!(csv)`), read-only:
computing is off (missing runs are an error, nothing is computed or written) and PDEStudioCore's conversion cache is
off (no conversion is appended to a run file); then draws it with `_render_panel!`. Both settings are back as
they were afterwards, also after an error. The studio then shows the CSV's configuration. Private (phase 1).

Fails instead of drawing something else than the CSV: a stored run the CSV opened that isn't in the store, a
choice of the CSV in the data menus (`_PANEL_SELECTIONS`) the data doesn't offer (`_check_panel_selections`), a
comparison other than the CSV's (`_check_panel_comparison`), or a font file it names that is gone (`_check_panel_font`).
The session's error field (`set_error_field!`) is set from the CSV for its load (`_panel_error_field`) and put back.
"""
function _render_panel_csv!(fig::Figure, target::GridLayout, csv::AbstractString; kwargs...)
    _studio_window()
    file = abspath(csv)
    (_is_state_path(file) && isfile(file)) ||
        throw(ArgumentError("a panel is a state file of the studio (.toml, .csv): $(repr(csv)) is no such file"))
    # (a CSV of only a look would draw the configuration bound before: a panel names its own configuration)
    parsed = first(_read_state(file))
    (haskey(parsed, "Simulation") || !isnothing(_csv_opened_runs(parsed))) ||
        throw(ArgumentError("$(basename(file)) holds no configuration (no `Simulation` rows, no stored runs): " *
                            "a panel is a state CSV the studio exported"))
    requested = _panel_selections(parsed)
    comparison = _panel_comparison(parsed)
    _check_panel_font(parsed, file)
    opened = _csv_opened_runs(parsed)
    compute, conv, errfield = _compute_setting(), _conversion_cache_on(), _ERROR_FIELD[]
    try
        _set_compute_setting!(false)
        conv && enable_cache!(false)
        # (read-only and bound to the store of the caller's save path throughout: `_with_panel_guard`)
        return _with_panel_guard(get_save_path()) do
            _load_panel_csv!(fig, target, file, requested, comparison, opened, _panel_style(parsed); kwargs...)
        end
    finally
        _ERROR_FIELD[] = errfield
        _conversion_cache_on() == conv || enable_cache!(conv)   # (also when the panel's code switched it)
        _set_compute_setting!(compute)
    end
end

# The load and draw of `_render_panel_csv!`, inside its guard
function _load_panel_csv!(fig, target, file, requested, comparison, opened, style; kwargs...)
    # (the field u − u_ref exists only with the session setting `set_error_field!`: set for this panel from its CSV,
    # on where the CSV shows the field, also as a compared field, or recorded the setting with all fields compared;
    # off otherwise, whatever the caller's session has)
    _ERROR_FIELD[] = _panel_error_field(requested, comparison)
    foreach(empty!, values(_COMPARE_NO_MATCH))
    set_sim_config!(file)
    studio_press!(:run)
    # (a CSV that needs another window, or data with axes the window doesn't have: Run Simulation once more, as in
    # the studio)
    (isnothing(manager.csv_cache) && isnothing(manager.pending_domain)) || studio_press!(:run)
    if !isnothing(opened)   # (stored runs: all of them, none left out)
        gone = setdiff(opened.files, String[basename(f) for f in manager.opened_files])
        isempty(gone) ||
            throw(ErrorException("panel not drawn: $(length(gone)) of the $(length(opened.files)) stored runs it " *
                                 "shows are not in the store ($(joinpath(get_save_path(), "data"))) and can't be " *
                                 "shown: " * _short(join(gone, ", "), 200)))
    end
    _check_panel_style(style)
    _check_panel_selections(requested)
    _check_panel_comparison(comparison)
    _panel_guard!()   # (before drawing: what the load's code switched)
    return _render_panel!(fig, target; kwargs...)
end

# The plot style a state CSV asks for (`Scene, Layout, plot_style`, the public name as written), or `nothing` in a file
# without the row
function _panel_style(parsed::Dict)
    v = get(get(get(parsed, "Scene", Dict()), "Layout", Dict()), "plot_style", nothing)
    return v isa Union{Symbol, AbstractString} && !isempty(lstrip(string(v), ':')) ? Symbol(lstrip(string(v), ':')) : nothing
end

# The style drawn must be the one the CSV asks for: the studio falls back to the first style the data offers (e.g. a
# 3D particle style for 2D particles), a panel doesn't. Compared as plot types (`_base_style`: the particle names are
# the scatter styles of the same name).
function _check_panel_style(style)
    isnothing(style) && return nothing
    now = manager.widgets[:plot_style].selection[]
    _base_style(style) === _base_style(now) && return nothing
    offers = isempty(manager.allowed_styles) ? "" :
             " (the data offers $(join(repr.(_public_style.(manager.allowed_styles)), ", ")))"
    throw(ErrorException("panel not drawn: its CSV asks for the plot style :$style$offers, the studio would draw " *
                         ":$(_public_style(now)) instead"))
end

# The menus whose choice decides what a panel shows (the data menus without the animation target), with the scope of
# their rows in a state CSV
const _PANEL_SELECTIONS = (:x_axis => "Plot", :y_axis => "Plot", :z_axis => "Plot", :u_axis => "Plot",
                           :component => "Plot", :compare_target => "Layout", :line_target => "Layout")

# The choices a state CSV makes in those menus (key => the value as text, without a leading `:`)
function _panel_selections(parsed::Dict)
    scene = get(parsed, "Scene", Dict())
    out = Dict{Symbol, String}()
    for (k, scope) in _PANEL_SELECTIONS
        v = get(get(scene, scope, Dict()), string(k), nothing)
        isnothing(v) && k === :component && (v = get(get(scene, "Exploration", Dict()), "component", nothing))
        isnothing(v) || (out[k] = lstrip(string(v), ':'))
    end
    return out
end

# The comparison a state CSV asks for: its target (`nothing` or "none": no comparison), the text of *Compare Values*,
# and what its export recorded (`Metadata, General`: the error field setting and the compared values; `nothing` in
# CSVs written before they were recorded)
function _panel_comparison(parsed::Dict)
    layout = get(get(parsed, "Scene", Dict()), "Layout", Dict())
    general = get(get(parsed, "Metadata", Dict()), "General", Dict())
    target = get(layout, "compare_target", nothing)
    vals = get(layout, "compare_values", "all")
    text = vals isa AbstractVector ? join(string.(vals), ", ") : string(something(vals, "all"))
    resolved = get(general, "compare_resolved", nothing)
    lt = get(layout, "line_target", nothing)
    ef = get(general, "error_field", nothing)
    return (target = isnothing(target) ? nothing : String(lstrip(string(target), ':')), values = strip(text),
            error_field = ef isa Bool ? ef : nothing, lines = !isnothing(lt) && lstrip(string(lt), ':') != "none",
            resolved = resolved isa AbstractVector ? String[string(x) for x in resolved] : nothing)
end

# The identities of the compared values (`manager.compare_state`): the fields, the indices of the methods or components,
# the swept values (or their indices) or times, as texts (labels can be renamed, these can't)
_compare_identities(vals) = String[string(v) for v in vals]

# Whether a panel needs the field u − u_ref (`set_error_field!`): its CSV shows it in a data menu, names it in the
# compared fields, or compares all fields and was exported with the setting on
function _panel_error_field(requested::Dict{Symbol, String}, c)
    any(==("reference_error"), values(requested)) && return true
    c.target == "fields" || return false
    c.values == "all" && return c.error_field === true
    names = ("reference_error", frontend_key(:reference_error))
    return any(item -> lstrip(strip(item), ':') in names, split(c.values, ','))
end

# The comparison a panel shows is the one its CSV asked for: the target laid out (not the single plot the studio falls
# back to), every entry of *Compare Values* matched, and the subplots its export recorded (`compare_resolved`), e.g.
# all fields of the configuration with the statistics and the error field it had
function _check_panel_comparison(c)
    nolines = get(_COMPARE_NO_MATCH, :line, String[])
    c.lines && !isempty(nolines) &&
        throw(ErrorException("panel not drawn: its CSV's Line Values match nothing for $(join(repr.(nolines), ", ")) " *
                             "(the studio leaves them out)"))
    (isnothing(c.target) || c.target == "none") && return nothing
    target, _, _, vals = manager.compare_state
    labels = _compare_identities(vals)
    shown = String(lstrip(string(target), ':'))
    bad = String[]
    shown == c.target || push!(bad, "compare_target = :$(c.target) can't be laid out (the studio would show " *
                                    (shown == "none" ? "one plot" : "a comparison over :$shown") * ")")
    nomatch = get(_COMPARE_NO_MATCH, :compare, String[])
    isempty(nomatch) || push!(bad, "Compare Values $(repr(c.values)): no match for $(join(repr.(nomatch), ", "))")
    !isnothing(c.resolved) && shown == c.target && labels != c.resolved &&
        push!(bad, "the comparison shows $(_short(join(labels, ", "), 120)), its export showed " *
                   _short(join(c.resolved, ", "), 120))
    isempty(bad) && return nothing
    throw(ErrorException("panel not drawn: its comparison differs from the CSV: " * join(bad, "; ") * ". A compared " *
                         "statistic must be registered (`register_stat!`, e.g. by the CSV's blueprint), the field " *
                         ":reference_error needs the configuration's reference"))
end

# A font file the CSV names (`axis_general.font` written as a path) must be there: the studio would draw the default
# font instead
function _check_panel_font(parsed::Dict, file::AbstractString)
    font = get(get(get(parsed, "UI", Dict()), "axis_general", Dict()), "font", nothing)
    font isa AbstractString || return nothing
    key = String(strip(font))
    looks_like_file = isabspath(key) || occursin('/', key) || occursin('\\', key) ||
                      occursin(r"\.(ttf|otf|ttc|otc|pfb|pfa|woff2?)$"i, key)
    (looks_like_file && !isfile(key)) || return nothing
    throw(ErrorException("panel not drawn: its font file $(repr(key)) (axis_general.font in $(basename(file))) is not " *
                         "there; the studio would draw the default font"))
end

# The panel shows what its CSV chose: a choice the data doesn't offer (a statistic that isn't registered, the field
# u − u_ref of a configuration without a reference, a comparison field that is gone) would be replaced by another
# entry of the menu, and the panel would show something else under the CSV's name. An error naming the choices.
function _check_panel_selections(requested::Dict{Symbol, String})
    bad = String[]
    for (k, _) in _PANEL_SELECTIONS
        haskey(requested, k) && haskey(manager.widgets, k) || continue
        w = manager.widgets[k]
        hasproperty(w, :options) && hasproperty(w, :selection) || continue
        opts = w.options[]
        sel = lstrip(string(w.selection[]), ':')
        want = requested[k]
        sel == want && continue
        offered = [lstrip(string(o isa Tuple ? o[2] : o), ':') for o in opts]
        push!(bad, "$k = :$want is not offered by the data (it offers $(_short(join(offered, ", "), 120)); the studio " *
                   "would show :$sel)")
    end
    isempty(bad) && return nothing
    throw(ErrorException("panel not drawn: its CSV chooses what the data doesn't offer: " * join(bad, "; ") *
                         ". A statistic must be registered (`register_stat!`, e.g. by the CSV's blueprint) and the " *
                         "field :reference_error needs the configuration's reference"))
end

"""
    _setup_export_interactions!(master_fig::Figure, plot_layout::GridLayout)

The standalone sub-routine managing figure and animation serialization. 

It handles the generation of a pristine, headless `Figure` copy of the active axes to ensure that UI artifacts (like slider handles or un-applied states) are never rendered into the final exported `.png` or `.mp4`.
"""
function _setup_export_interactions!(master_fig::Figure, plot_layout::GridLayout)
    saveBox = manager.widgets[:export_text]
    btn_play = manager.widgets[:play_anim_button]
    btn_lock = manager.widgets[:lock_camera_button] 
    btn_export = manager.widgets[:export_button]

    manager.listeners[:Camera_Lock_Click] = on(btn_lock.clicks) do _
        manager.view_context = nothing   # (the person's own lock or unlock: a view set by the API is theirs now)
        is_locked = !manager.camera_locked[]
        manager.camera_locked[] = is_locked
        
        if is_locked
            extract_and_store_camera_state!(plot_layout)
            _report(:info, "Camera locked to the current view.")
        else
            manager.camera_cache = Dict{Symbol, Any}()
            _report(:info, "Camera unlocked: the view scales with the next data update.")
        end
    end

    # Couple the button directly to the observable
    manager.listeners[:Camera_State_Sync] = on(manager.camera_locked) do is_locked
        if is_locked
            btn_lock.label[] = "Camera: Locked"
            btn_lock.buttoncolor[] = :lightgreen
        else
            btn_lock.label[] = "Lock Camera"
            btn_lock.buttoncolor[] = :lightblue
        end
    end

    anim_target_obs = manager.widgets[:anim_target].selection
    is_animating = manager.is_animating
    animation_timer = manager.animation_timer

    function get_target_widget(target_name)
        target_name == :none && return nothing
        rev_map = manager.reverse_map
        w_key = haskey(rev_map, target_name) ? rev_map[target_name] : Symbol(target_name)
        return haskey(manager.widgets, w_key) ? manager.widgets[w_key] : nothing
    end

    function check_selection_validity(target_name)
        if isnothing(target_name) || target_name == :none
            _report(:warn, "Export Error: No target selected.")
            return false 
        end
        
        idx = findfirst(isequal(target_name), manager.plot_vars)
        if !isnothing(idx) && idx in manager.active_axes[]
            _report(:warn, "Cannot animate an active plot axis.")
            return false 
        end
        
        widget = get_target_widget(target_name)
        if isnothing(widget)
            return false
        end
        if !(widget isa Makie.Slider)
            _report(:warn, "Only Sliders can be animated.")
            return false 
        end
        if length(widget.range[]) < 2
            _report(:warn, "Slider has no range to animate.")
            return false 
        end
        return true
    end
    manager.listeners[:Export_Click] = on(btn_export.clicks) do _
        # (`studio_export` passes its name and formats instead of the name box and the export settings)
        request, manager.export_request = manager.export_request, nothing
        empty!(manager.last_export)
        manager.export_error = ""
        # (stored runs that can't be shown would be missing from the figure: an export without them isn't written)
        if !isempty(manager.load_failures)
            _status!("Not exported: some stored runs can't be shown (" * _short(join(manager.load_failures, "; "), 120) *
                     "); fix that first, e.g. lower the display resolution.", :error)
            return
        end
        # (the figure shows the data of the last run, the CSV the configuration: with a run pending they disagree)
        if manager.flags[:Simulation][]
            _status!("Not exported: Run Simulation is pending (the plots still show the data of the previous " *
                     "configuration); run it first, or press Reset Simulation, then export.", :error)
            return
        end
        raw_filename = isnothing(request) ? _box_text(saveBox) : request.name
        isempty(raw_filename) && (raw_filename = "plot_export")
        
        name_part, ext = splitext(raw_filename)
        ext = lowercase(lstrip(ext, '.'))

        if ext in DATA_EXPORT_FORMATS   # the plotted numbers (`studio_export_data`), no figure: the window stays as it is
            path = isabspath(raw_filename) ? raw_filename : joinpath(get_figure_path(), "figures", raw_filename)
            # (`<name>.csv` is the state CSV of the export `<name>`: the numbers go to `<name>_data.csv`, as with the format list)
            ext == "csv" && (path = splitext(path)[1] * "_data.csv")
            try
                studio_export_data(path)
                push!(manager.last_export, path)
                _status!("Exported the plotted numbers to $path", :ok)
            catch e
                @error "Export Failed" exception = (e, catch_backtrace())
                _status!("Export failed: $(_short(sprint(showerror, e), 90))", :error)
            end
            return
        end
        
        is_anim = ext in ANIMATION_EXPORT_FORMATS
        if is_anim
            base_name = name_part
            formats = String[]
        elseif ext in STATIC_EXPORT_FORMATS
            # "figure.pdf" exports exactly that format, ignoring the format list of the export settings
            base_name = name_part
            formats = [ext]
        else
            # no (or an unknown) extension, e.g. "run_dt0.5": the whole text is the name
            base_name = raw_filename
            formats = _export_formats(isnothing(request) || isnothing(request.formats) ?
                                      get(manager.ui[:export], :save_formats, String[]) : request.formats)
        end

        target_name = anim_target_obs[] 
        if is_anim
            !check_selection_validity(target_name) && return
        end
        # (checked before the main window is shut down: a frame rate of NaN or 0 can't be recorded)
        for key in (is_anim ? (:animation_FPS, :animation_time, :dpi, :axis_size) : (:dpi, :axis_size))
            reason = _invalid_ui_reason(key, get(manager.ui[:export], key, nothing))
            if !isnothing(reason)
                _report(:warn, "Not exported: $key = $(repr(get(manager.ui[:export], key, nothing))) is not a valid $reason " *
                               "(Files → Settings ›).")
                return
            end
        end

        # (the state file is checked before any file of the export is written: a figure manifest's name, a folder or a
        # TOML file that isn't a state file is never replaced)
        state_dir = is_anim ? joinpath(get_figure_path(), "animations") : joinpath(get_figure_path(), "figures")
        state_name = base_name
        if !is_anim && get(manager.ui[:export], :create_savefolder, false) === true
            state_dir, state_name = joinpath(state_dir, base_name), basename(base_name)
        end
        problem = (is_anim || !isempty(formats)) ?
                  _state_write_problem(joinpath(state_dir, state_name * _state_ext(_default_state_format()))) : nothing
        if !isnothing(problem)
            _report(:error, "Not exported: the state file can't be written: $problem.")
            return
        end

        # a playing animation would move the slider while the frames are recorded
        _stop_animation!()
        was_locked = _hold_camera!(plot_layout)
        
        target_widget = is_anim ? get_target_widget(target_name) : nothing
        target_value = isnothing(target_widget) ? nothing : target_widget.value[]   # (put back after recording)
        export_obs = nothing

        try
            # 1. SHUT DOWN MAIN WINDOW (Prevents cache corruption and duplicate colorbars)
            _shut_down_window_plots!()
            
            # 2. BUILD PRISTINE EXPORT FIGURE (Takes exclusive control of manager.caches)
            failures = manager.render_failures
            manager.export_axis_px = _export_axis_px(get(manager.ui[:export], :axis_size, Any[]))
            empty!(manager.last_export_axes)
            export_fig = Figure()
            export_layout = export_fig[1, 1] = GridLayout()
            export_obs, export_axes = _draw_static_panel!(export_fig, export_layout, plot_layout)
            _resize_to_settled_layout!(export_fig)
            # (the sizes of the exported axes, as drawn: the plot areas of the subplots, in units)
            manager.last_export_axes = _drawn_axis_sizes(export_axes)
            # (a figure whose plots could not be drawn is not written: the status line of the plot step says why)
            manager.render_failures == failures ||
                error("the plots could not be drawn for the export (" * _short(_status_text(), 120) * ")")
            # (a plot that shows nothing, e.g. all its values outside the axis limits, is exported, with a warning:
            # `render_figure` refuses such a panel)
            let checked = _subplot_axes(export_axes, export_layout), data_plots = _panel_data_plots(checked)
                views = [_axis_data_view(ax, data_plots) for ax in checked]
                empty_axes = findall(!=(:shown), views)
                isempty(empty_axes) ||
                    @warn "Export: nothing is plotted in plot $(join(empty_axes, ", ")) of $(length(checked)) (" *
                          _empty_axes_reason(checked, views, empty_axes) * "); the files are written all the same"
            end
            dpi_val = get(manager.ui[:export], :dpi, 300)

            manager.is_exporting = true

            # --- ANIMATION EXPORT ---
            if is_anim
                save_path = joinpath(get_figure_path(), "animations")
                fname = joinpath(save_path, base_name * "." * ext)
                mkpath(dirname(fname))
                
                duration = Float64(manager.ui[:export][:animation_time])
                fps = max(1, round(Int, manager.ui[:export][:animation_FPS]))
                comp = get(manager.ui[:export], :mp4_compression, 15)
                
                rng = target_widget.range[]
                n_frames = max(2, round(Int, duration * fps))
                @info "Recording pristine '$target_name' animation to $fname..."
                
                record(export_fig, fname, range(rng[1], rng[end], length=n_frames); framerate=fps, compression=comp, px_per_unit=dpi_val/96.0) do val
                    set_close_to!(target_widget, val)
                    yield() 
                end
                
                metadata = Dict("Save Type" => "Animation", "Timestamp" => string(Dates.now()), "Project Root" => pwd())
                push!(manager.last_export, fname)
                if _export_csv!(base_name, save_path, metadata)
                    @info "Animation saved: $fname"
                    note = _export_code_note()
                    _status!("Animation saved: $fname" * (isempty(note) ? "" : "; " * note), isempty(note) ? :ok : :warn)
                end
                
            # --- STATIC FRAME EXPORT ---
            elseif !isempty(formats)
                save_dir = joinpath(get_figure_path(), "figures")
                if get(manager.ui[:export], :create_savefolder, false) === true
                    save_dir = joinpath(save_dir, base_name)
                    base_name = basename(base_name)   # (the folder holds the path of the name, the files its last part)
                end

                for fmt in formats
                    full_path = joinpath(save_dir, base_name * ".$fmt")
                    mkpath(dirname(full_path))
                    if fmt in DATA_EXPORT_FORMATS   # (the plotted numbers next to the figure; `<name>.csv` is the export's state)
                        fmt == "csv" && (full_path = joinpath(save_dir, base_name * "_data.csv"))
                        studio_export_data(full_path)
                        push!(manager.last_export, full_path)
                        @info "Plotted numbers ($fmt) saved to $full_path"
                        continue
                    end
                    if fmt in ("png", "jpg", "jpeg")
                        save(full_path, export_fig; backend=CairoMakie, px_per_unit=dpi_val/96.0)
                    else
                        save(full_path, export_fig; backend=CairoMakie)
                    end
                    push!(manager.last_export, full_path)
                    @info "Pristine Image ($fmt) saved to $full_path"
                end
                
                metadata = Dict("Save Type" => "Static Frame", "Timestamp" => string(Dates.now()), "Project Root" => pwd())
                if _export_csv!(base_name, save_dir, metadata)
                    # an absolute path in the name box replaces the save folder (joinpath)
                    note = _export_code_note()
                    _status!("Exported $(basename(base_name)) ($(join(formats, ", "))) to $(dirname(joinpath(save_dir, base_name)))" *
                             _axis_size_note() * (isempty(note) ? "" : "; " * note), isempty(note) ? :ok : :warn)
                end
                
            else
                _report(:warn, "No valid export formats selected (Files → Settings ›: $(join(STATIC_EXPORT_FORMATS, ", ")), " *
                               "$(join(DATA_EXPORT_FORMATS, ", ")) for the plotted numbers) and no animation extension given. Export bypassed.")
            end
            
        catch e
            @error "Export Failed" exception=(e, catch_backtrace())
            _status!("Export failed: $(_short(sprint(showerror, e), 90))", :error)
        finally
            # 3. SHUT DOWN EXPORT LISTENERS (also after a failure: they would re-render into the export figure)
            _release_static_panel!(export_obs)
            @info "Restoring main UI..."
            # (the recording leaves the animated slider at its end; the window shows what it showed before)
            isnothing(target_widget) || target_widget.value[] == target_value || set_close_to!(target_widget, target_value)
            _restore_window_plots!(master_fig, was_locked)
        end
    end

    # Files tab: save / reset simulation presets (the physics) and look presets (the visual settings)
    manager.listeners[:Save_Sim_Preset] = on(_ -> _save_preset_from_ui!(:simulation), manager.widgets[:save_sim_preset_button].clicks)
    manager.listeners[:Save_Defs] = on(_ -> _save_preset_from_ui!(:visual), manager.widgets[:save_presets_button].clicks)
    manager.listeners[:Reset_Sim] = on(manager.widgets[:reset_sim_button].clicks) do _
        manager.locks[:Simulation] && return
        if isnothing(reset_sim_config!())
            _status!("Nothing reset: no configuration is bound (open or launch one first).", :warn)
        else
            _status!("Simulation reset to the bound configuration. Run Simulation to apply.", :ok)
        end
    end
    manager.listeners[:Clear_Defs_Click] = on(manager.widgets[:clear_presets_button].clicks) do _
        set_plot_preset!()
        manager.triggers[:UI][] += 1
        _status!("Look reset to the defaults.", :ok)
    end

    manager.listeners[:Anim_State_Change] = on(is_animating) do animating
        btn_play.label[] = animating ? "Stop Anim" : "Play Anim"
    end

    manager.listeners[:Play_Anim_Click] = on(btn_play.clicks) do _
        if is_animating[]
            is_animating[] = false
            !isnothing(animation_timer[]) && close(animation_timer[])
            animation_timer[] = nothing
        else
            target_name = anim_target_obs[]
            !check_selection_validity(target_name) && return
            
            target_widget = get_target_widget(target_name)
            duration = manager.ui[:export][:animation_time]
            fps = manager.ui[:export][:animation_FPS]
            if !(fps isa Real && isfinite(fps) && fps > 0 && duration isa Real && isfinite(duration) && duration > 0)
                _report(:warn, "Can't animate with animation_FPS = $(repr(fps)) and animation_time = $(repr(duration)): " *
                               "set both to positive numbers (Files → Settings ›).")
                return
            end
            is_animating[] = true
            rng = target_widget.range[]
            start_time = time()
            
            animation_timer[] = Timer(0.0, interval = 1/fps) do t
                if !is_animating[]; close(t); return; end
                elapsed = mod(time() - start_time, duration)
                progress = elapsed / duration
                val = rng[1] + progress * (rng[end] - rng[1])
                set_close_to!(target_widget, val)
            end
        end
    end
end

"""
    _get_active_sim_data(plot_data_dict)

Helper function that grabs the first structurally valid (non-null) `AbstractSimData` object from the current sweep cache.
"""
function _get_active_sim_data(plot_data_dict)
    isempty(plot_data_dict) && return nothing, nothing
    pd_first = _primary_sweep(plot_data_dict)
    
    sim_data = _get_first_valid(pd_first)
    
    return pd_first, sim_data
end

# ==============================================================================
# --- CHAIN A: Base Setup & Anim/Compare Targeting ---
# ==============================================================================

"""
    _setup_chain_A!(::Val{:eulerian})

The primary dropdown cascade for Eulerian data. 

When the plot style changes (or new data arrives), it queries the underlying tensor's dimensions and filters the available Animation, Compare, and X/Y/Z Axis dropdown targets to ensure users cannot attempt to animate non-existent physical domains.
"""
function _setup_chain_A!(::Val{:eulerian})
    w = manager.widgets
    x_sel = w[:x_axis].selection
    y_sel = w[:y_axis].selection
    style_obs = w[:plot_style].selection

    manager.listeners[:Eulerian_Style_Change] = on(style_obs) do _
        _render_editor!()  # the UI overview highlights the pages of the active plot type
    end

    manager.listeners[:Eulerian_Chain_A] = onany(manager.plot_data, style_obs, x_sel, y_sel) do plot_data_dict, style_sel, _x, _y
        @with_lock :Menu_A begin
            isempty(plot_data_dict) && return
            (isnothing(style_sel) || style_sel == :none) && return
            pd_first = _primary_sweep(plot_data_dict)
            n_params = length(pd_first.active_param_keys)
            # The swept parameters of the computed data (the bound config may already sweep others: re-run pending)
            dim_names = Symbol[Symbol.(pd_first.active_param_keys); get_base_variables()]
            
            sim_data = _get_first_valid(pd_first)
            isnothing(sim_data) && return
            
            valid_indep_axes = Symbol[]
            for p in pd_first.active_param_keys; push!(valid_indep_axes, Symbol(p)); end
            for k in sim_data.domain.dim_keys; push!(valid_indep_axes, k); end
            
            for k in keys(sim_data.stats)
                k === :Solution && continue
                stat_dims = PDEStudioCore.get_kept_dims(k, sim_data.domain)
                if isempty(stat_dims)
                    for p in pd_first.active_param_keys
                        push!(valid_indep_axes, Symbol("$(String(k))|$p"))
                    end
                elseif length(stat_dims) == 1
                    push!(valid_indep_axes, Symbol("$(String(k))|$(stat_dims[1])"))
                end
            end
            
            anim_options = Any[menu_opt(:none)]
            for i in 1:length(dim_names)
                ax_sym = dim_names[i]
                if i <= n_params && length(pd_first.active_param_values[i]) > 1
                    push!(anim_options, menu_opt(ax_sym))
                elseif i > n_params && ax_sym in valid_indep_axes
                    push!(anim_options, menu_opt(ax_sym))
                end
            end
            
            # Dynamically set the fallback to the time dimension
            t_dim = sim_data.domain.time_dim
            anim_fallbacks = !isnothing(t_dim) ? [t_dim, :none] : [:none]
            
            update_menu_safe!(w[:anim_target], anim_options; fallbacks=anim_fallbacks)

            compare_opts = Any[menu_opt(:none), menu_opt(:methods), menu_opt(:component)]
            if !isnothing(sim_data.domain.time_dim)
                push!(compare_opts, menu_opt(:time))
            end
            for p_key in pd_first.active_param_keys
                # Use menu_opt instead of string()
                push!(compare_opts, menu_opt(Symbol(p_key)))
            end
            # (fields: one subplot per dependent field, see `_compare_selection`)
            any(k -> k !== :Solution, keys(sim_data.stats)) && push!(compare_opts, menu_opt(:fields))
            update_menu_safe!(w[:compare_target], compare_opts; fallbacks=[:none], force_notify=false, sort=false)
            # (lines of 1D plots: per method, or per method and value of time or a swept parameter)
            haskey(w, :line_target) && update_menu_safe!(w[:line_target], Any[menu_opt(:methods); filter(o -> !(o[2] in (:none, :methods, :component, :fields)), compare_opts)];
                                                      fallbacks=[:methods], force_notify=false, sort=false)

            ptype = manager.widgets[:plot_style].selection[]
            p_dim = get(PLOT_DIM_MAP, ptype, 1)
            
            build_axis_opts = function(excluded_syms)
                excluded_loops = [occursin("|", string(ex)) ? Symbol(split(string(ex), "|")[2]) : ex for ex in excluded_syms]
                opts = Any[]
                for ax_sym in valid_indep_axes
                    ax_str = string(ax_sym)
                    loop_dim = occursin("|", ax_str) ? Symbol(split(ax_str, "|")[2]) : ax_sym
                    loop_dim in excluded_loops && continue
                    
                    if occursin("|", ax_str)
                        stat_sym = Symbol(split(ax_str, "|")[1])
                        # Use frontend_key directly for the complex string construction
                        add_name = loop_dim in get_base_variables() ? titlecase(string(loop_dim)) : frontend_key(loop_dim)
                        nice_name = "$(frontend_key(stat_sym)) ($(add_name))"
                        push!(opts, (nice_name, ax_sym))
                    else
                        # Use menu_opt for all standard parameters and dimensions!
                        push!(opts, menu_opt(ax_sym))
                    end
                end
                return isempty(opts) ? Any[menu_opt(:none)] : opts
            end
            
            base_vars = get_base_variables()
            
            update_menu_safe!(w[:x_axis], build_axis_opts([]); fallbacks=base_vars, force_notify=false)
            x_val = w[:x_axis].selection[]  # read after the update: the old choice may no longer exist
            if p_dim >= 2
                update_menu_safe!(w[:y_axis], build_axis_opts([x_val]); fallbacks=base_vars, force_notify=false)
            else
                update_menu_safe!(w[:y_axis], Any[menu_opt(:none)]; fallbacks=[:none], force_notify=false)
            end
            
            curr_y = w[:y_axis].selection[]
            if p_dim >= 3
                update_menu_safe!(w[:z_axis], build_axis_opts([x_val, curr_y]); fallbacks=base_vars, force_notify=false)
            else
                update_menu_safe!(w[:z_axis], Any[menu_opt(:none)]; fallbacks=[:none], force_notify=false)
            end
        end
    end
end

"""
    _setup_chain_A!(::Val{:lagrangian})

The primary dropdown cascade for Lagrangian data. 

Recognizes that point clouds do not have fixed Eulerian bounding boxes. It offers only the scatter styles matching the dimension of the particles (`_set_allowed_styles!`), automatically locks the available X/Y/Z axes based strictly on the dimensionality of the scattered vectors (e.g., forcing X and Y for a 2D particle track), and explicitly injects the scalar `:time` dimension as the default animation target.
"""
function _setup_chain_A!(::Val{:lagrangian})
    w = manager.widgets
    
    manager.listeners[:Lagrangian_Style_Change] = on(_ -> _render_editor!(), w[:plot_style].selection)

    manager.listeners[:Lagrangian_Chain_A] = onany(manager.plot_data) do plot_data_dict
        @with_lock :Menu_A begin
            isempty(plot_data_dict) && return
            
            pd_first = _primary_sweep(plot_data_dict)
            l_data = _get_first_valid(pd_first)
            isnothing(l_data) && return
            
            n_params = length(pd_first.active_param_keys)
            dim_names = Symbol.(pd_first.active_param_keys)
            
            D = length(l_data.domain.mins) - (isnothing(l_data.domain.time_dim) ? 0 : 1)
            spatial_keys = filter(k -> k != l_data.domain.time_dim, l_data.domain.dim_keys)
            
            sx = D >= 1 ? spatial_keys[1] : :x
            sy = D >= 2 ? spatial_keys[2] : :y
            sz = D >= 3 ? spatial_keys[3] : :z
            
            update_menu_safe!(w[:x_axis], Any[menu_opt(sx)]; fallbacks=[sx], force_notify=true)
            if D == 1
                _set_allowed_styles!(Symbol[:scatter_1d, :scatter_lines, :scatter_colors])
                update_menu_safe!(w[:y_axis], Any[menu_opt(:none)]; fallbacks=[:none])
                update_menu_safe!(w[:z_axis], Any[menu_opt(:none)]; fallbacks=[:none])
            elseif D == 2
                _set_allowed_styles!(Symbol[:scatter_2d, :scatter_surface])
                update_menu_safe!(w[:y_axis], Any[menu_opt(sy)]; fallbacks=[sy])
                update_menu_safe!(w[:z_axis], Any[menu_opt(:none)]; fallbacks=[:none])
            else
                _set_allowed_styles!(Symbol[:scatter_3d])
                update_menu_safe!(w[:y_axis], Any[menu_opt(sy)]; fallbacks=[sy])
                update_menu_safe!(w[:z_axis], Any[menu_opt(sz)]; fallbacks=[sz])
            end
            
            anim_options = Any[menu_opt(:none)]
            for i in 1:n_params
                ax_sym = dim_names[i]
                if length(pd_first.active_param_values[i]) > 1
                    push!(anim_options, menu_opt(ax_sym))
                end
            end
            
            # Explicitly add time to Lagrangian anim options and set it as the default
            t_dim = l_data.domain.time_dim
            if !isnothing(t_dim)
                push!(anim_options, menu_opt(t_dim))
            end
            
            anim_fallbacks = !isnothing(t_dim) ? [t_dim, :none] : [:none]
            
            update_menu_safe!(w[:anim_target], anim_options; fallbacks=anim_fallbacks)
            
            compare_opts = Any[menu_opt(:none), menu_opt(:methods), menu_opt(:component)]
            if !isnothing(l_data.domain.time_dim)
                push!(compare_opts, menu_opt(:time))
            end
            for p_key in pd_first.active_param_keys
                push!(compare_opts, menu_opt(Symbol(p_key)))
            end
            # (fields: one subplot per dependent field, see `_compare_selection`)
            any(k -> k !== :Solution, keys(l_data.stats)) && push!(compare_opts, menu_opt(:fields))
            update_menu_safe!(w[:compare_target], compare_opts; fallbacks=[:none], force_notify=false, sort=false)
            # (lines of 1D plots: per method, or per method and value of time or a swept parameter)
            haskey(w, :line_target) && update_menu_safe!(w[:line_target], Any[menu_opt(:methods); filter(o -> !(o[2] in (:none, :methods, :component, :fields)), compare_opts)];
                                                      fallbacks=[:methods], force_notify=false, sort=false)
        end
    end
end

# ==============================================================================
# --- CHAIN B: Dependent Field & Active Axis Triggers ---
# ==============================================================================
"""
    _setup_chain_B!(::Val{:eulerian})

The secondary UI cascade. 

It listens to the exact spatial axes the user has currently selected (e.g., X and Y). It then iterates through all mathematically generated error metrics and custom statistics in the backend registry. If a statistic does not possess the physical dimensions required to be plotted across X and Y (e.g., a purely scalar mass conservation stat), it is automatically pruned from the `U-Axis (Dep)` field selector.
"""
function _setup_chain_B!(::Val{:eulerian})
    w = manager.widgets
    x_sel, y_sel, z_sel = w[:x_axis].selection, w[:y_axis].selection, w[:z_axis].selection
    active_axes_obs = manager.active_axes

    manager.listeners[:Eulerian_Chain_B] = onany(x_sel, y_sel, z_sel, manager.plot_data) do x_val, y_val, z_val, plot_data_dict
        @with_lock :Menu_B begin
            isempty(plot_data_dict) && return

            pd_first = _primary_sweep(plot_data_dict)
            sim_data = _get_first_valid(pd_first)
            isnothing(sim_data) && return
            
            axes_set = Set{Int}()
            active_axes_syms = filter(s -> !isnothing(s) && s != :none, [x_val, y_val, z_val])
            active_loop_dims = Symbol[]
            
            for val in active_axes_syms
                loop_dim = occursin("|", string(val)) ? Symbol(split(string(val), "|")[2]) : val
                push!(active_loop_dims, loop_dim)
                idx = findfirst(isequal(loop_dim), manager.plot_vars)
                !isnothing(idx) && push!(axes_set, idx)
            end
            
            active_physical_axes = filter(a -> a in sim_data.domain.dim_keys, active_loop_dims)
            valid_fields = Any[]
            
            if issubset(active_physical_axes, sim_data.domain.dim_keys)
                push!(valid_fields, ("Solution", :Solution))
            end
            
            for k in keys(sim_data.stats)
                k === :Solution && continue
                kept_syms = PDEStudioCore.get_kept_dims(k, sim_data.domain)
                if issubset(active_physical_axes, kept_syms)
                    push!(valid_fields, menu_opt(k))
                end
            end
            
            sort!(valid_fields, by = x -> x[1])
            update_menu_safe!(w[:u_axis], valid_fields; fallbacks=[:Solution], force_notify=false)
            
            active_axes_obs.val = collect(axes_set)
            notify(active_axes_obs)
        end
    end
end

"""
    _setup_chain_B!(::Val{:lagrangian})

The Lagrangian variant of Chain B. Because particles lack rigid meshes, it filters the available dependent fields strictly based on matching the spatial keys of the underlying domain.
"""
function _setup_chain_B!(::Val{:lagrangian})
    w = manager.widgets
    active_axes_obs = manager.active_axes

    manager.listeners[:Lagrangian_Chain_B] = onany(w[:x_axis].selection, w[:y_axis].selection, w[:z_axis].selection, manager.plot_data) do x_val, y_val, z_val, plot_data_dict
        @with_lock :Menu_B begin
            isempty(plot_data_dict) && return
            
            pd_first = _primary_sweep(plot_data_dict)
            l_data = _get_first_valid(pd_first)
            isnothing(l_data) && return
            
            spatial_keys = filter(k -> k != l_data.domain.time_dim, l_data.domain.dim_keys)

            valid_fields = Any[]
            if issubset(spatial_keys, l_data.domain.dim_keys)
                push!(valid_fields, menu_opt(:Solution))
            end
            
            for k in keys(l_data.stats)
                k === :Solution && continue
                kept_syms = PDEStudioCore.get_kept_dims(k, l_data.domain)
                if issubset(spatial_keys, kept_syms)
                    push!(valid_fields, menu_opt(k))
                end
            end
            sort!(valid_fields, by = x -> x[1])
            update_menu_safe!(w[:u_axis], valid_fields; fallbacks=[:Solution], force_notify=false)
            
            axes_set = Set{Int}()
            idx_x = findfirst(isequal(x_val), manager.plot_vars); !isnothing(idx_x) && push!(axes_set, idx_x)
            if y_val != :none
                idx_y = findfirst(isequal(y_val), manager.plot_vars); !isnothing(idx_y) && push!(axes_set, idx_y)
            end
            if z_val != :none
                idx_z = findfirst(isequal(z_val), manager.plot_vars); !isnothing(idx_z) && push!(axes_set, idx_z)
            end
            
            active_axes_obs.val = collect(axes_set)
            notify(active_axes_obs)
        end
    end
end

# ==============================================================================
# --- CHAIN C: Unified Component Extraction ---
# ==============================================================================

"""
    _setup_chain_C!(mode::Val{T}) where T

The tertiary UI cascade. 

Monitors the selected `U-Axis (Dep)` field. If the user selects a multidimensional state vector (e.g., a fluid momentum vector with 3 components), it calculates the exact tensor depth and generates an appropriate number of "Component X" targets in the UI, allowing the user to scrub through the layers of the state vector.
"""
function _setup_chain_C!(mode::Val{T}) where T
    w = manager.widgets
    manager.listeners[:Chain_C] = onany(w[:u_axis].selection, manager.plot_data) do u_val, plot_data_dict
        @with_lock :Menu_C begin
            pd_first, sim_data = _get_active_sim_data(plot_data_dict)
            isnothing(sim_data) && return
            
            target_field = (isnothing(u_val) || u_val === :none) ? :Solution : u_val
            target_tensor = get(sim_data.stats, target_field, sim_data.stats[:Solution])
            
            comp_max = _get_component_num_plots(mode, target_tensor)
            
            c_options = Any[]
            for i in 1:comp_max
                sym = Symbol("component_$i")
                haskey(manager.labels, sym) || set_label!(sym, "Component $i")
                
                push!(c_options, (frontend_key(sym), i))
            end
            update_menu_safe!(w[:component], c_options; fallbacks=[1], sort=false)   # in component order
        end
    end
end