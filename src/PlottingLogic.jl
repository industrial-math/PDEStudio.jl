# ==============================================================================
# --- WORKER FUNCTIONS FOR PURE LOGIC ---
# ==============================================================================
"""
    _handle_layout_trigger!(rebuild_func::Function)

Safely resolves layout-altering UI interactions (like adding subplots for comparisons or changing the plot style). 

If a valid `SimulationConfig` is active, it triggers a background data cache refresh via `update_plot_data_collection!` before invoking the provided `rebuild_func` (which destroys the old Makie layout and rebuilds the grid and primitives).
"""
function _handle_layout_trigger!(rebuild_func::Function)
    curr_config = manager.active_config

    if !isnothing(curr_config)
        update_plot_data_collection!(manager.plot_data[], curr_config, manager.methods[]; force_reload = false)
    end
    
    notify(manager.plot_data)

    rebuild_func()
end

"""
    _handle_data_fetch_trigger!()

Re-evaluates the active `SimulationConfig` and updates the `PlotManager`'s internal memory cache. 

Triggered when the underlying simulation parameters change fundamentally (e.g., a new method is activated or a sweep is requested). It notifies the `manager.plot_data` observable to alert downstream render listeners to fetch the new memory references.
"""
function _handle_data_fetch_trigger!()
    curr_config = manager.active_config
    if !isnothing(curr_config)
        update_plot_data_collection!(manager.plot_data[], curr_config, manager.methods[]; force_reload = false)
    end
    notify(manager.plot_data)
end

"""
    _handle_plot_trigger!(...)

The core rendering engine payload. It is triggered when new visual primitives must be drawn (e.g., switching from 2D Heatmaps to 3D Surfaces).

# Data Flow:
1. Validates that the active axis selectors (X, Y, Z, U) provide enough dimensionality for the requested plot type `T`.
2. Resolves multi-plot grid targets (e.g., comparing methods side-by-side) and allocates fresh `AbstractPlotCache` objects.
3. Invokes the data extraction pipeline (`fetch_pipeline_tuples`) to flatten the N-dimensional data into primitives based on the slider positions.
4. Generates dynamic titles, applies axis limit linking, and mounts the objects onto the Makie `GridLayout`.
"""
function _handle_plot_trigger!(
    ::Val{T}, plot_layout, axes, num_plots, compare_labels,
    x_sel, y_sel, z_sel, u_sel, c_sel, selector_obs,
    _build_param_indices, _mutate_compare_vals
) where T
    (isnothing(x_sel[]) || isnothing(u_sel[]) || x_sel[] == :none || u_sel[] == :none) && return false
    if PLOT_DIM_MAP[T] >= 2; (isnothing(y_sel[]) || y_sel[] == :none) && return false; end
    if PLOT_DIM_MAP[T] >= 3; (isnothing(z_sel[]) || z_sel[] == :none) && return false; end

    data = manager.plot_data[]
    isempty(data) && return false

    target, _, _, _ = manager.compare_state
    is_compare = target != :none
    is_3d_axis = PLOT_DIM_MAP[T] == 3 || is_surface(T)

    empty!(manager.caches)
    empty!(manager.categories); empty!(manager.marker_spacing); manager.category_refusal = ""
    _clear_category_legends!()
    
    for ax in axes
        empty!(ax)
        if !is_3d_axis; ax.xscale[] = identity; ax.yscale[] = identity; end
    end
    
    if !isempty(manager.methods[])
        sel_vals = [to_value(obs) for obs in selector_obs]

        plot_x_slices = Dict{Int, Any}()
        plot_y_slices = Dict{Int, Any}()

        manager.plot_titles = fill("", num_plots)
        empty!(manager.title_texts)   # (new axes)
        manager.plot_title_parts = [Tuple{String, Vector{String}}[] for _ in 1:num_plots]

        for i in 1:num_plots
            manager.caches[i] = Dict{Symbol, _cache_type(Val(manager.mode[]))}()
            
            mutated_sel_vals = is_compare ? _mutate_compare_vals(sel_vals, i) : sel_vals
            target_c_int = (is_compare && target == :component) ? manager.compare_state[4][i] : c_sel[]
            local_methods = _subplot_methods(is_compare && target == :methods, i)
            
            u_obs = _subplot_field(u_sel, i)   # (Compare: fields)
        data_tuples, valid_methods = _fetch_series(Val(manager.mode[]), data, local_methods, _build_param_indices, mutated_sel_vals, x_sel, y_sel, z_sel, u_obs, target_c_int; style = T)
            isempty(valid_methods) && continue
            # (particle pictures: the clip of the 3D particles, the spacing of the drawn run for the markers)
            _record_spacing!(i, data, valid_methods, mutated_sel_vals, data_tuples)
            data_tuples, clip_box = _apply_clip(T, data_tuples, data, valid_methods, mutated_sel_vals)
            _keep_clip_box!(axes[i], clip_box)
            
            data_tuples = apply_outlier_mask(axes[i], data_tuples, valid_methods, is_3d_axis)
            data_tuples = apply_log_mask(axes[i], data_tuples)
            plot_extrema_lines_manager!(axes[i], data_tuples, valid_methods, is_3d_axis)

            sim_data = _get_first_valid(_primary_sweep(data))
            active_title_indices = _get_active_title_indices(Val(manager.mode[]), x_sel, y_sel, z_sel, sim_data)
            
            parts = _title_parts(_title_skips(active_title_indices), manager.plot_vars, mutated_sel_vals,
                                 something(_drawn_dataset(data, valid_methods, mutated_sel_vals), sim_data))
            
            ts = join(first.(parts), " | ")
            manager.plot_titles[i] = ts
            manager.plot_title_parts[i] = parts
            
            default_title = is_compare ? "$(compare_labels[i])" : parts
            
            x_str = frontend_key(x_sel[])
            y_str = frontend_key(y_sel[])
            z_str = frontend_key(z_sel[])
            u_str = _dependent_label(u_obs[], target_c_int)

            initialize_base_plot!(plot_layout, axes[i], valid_methods, data_tuples, x_str, y_str, z_str, u_str, ts, Val(T), i)
            _set_title!(axes[i], default_title)
            
            if !is_3d_axis
                if manager.mode[] == :lagrangian
                    pts_slices = data_tuples[1]
                    if !isempty(pts_slices) && eltype(pts_slices[1]) <: Point2f
                        plot_x_slices[i] = [[p[1] for p in s] for s in pts_slices]
                        plot_y_slices[i] = [[p[2] for p in s] for s in pts_slices]
                    else
                        plot_x_slices[i] = pts_slices
                        plot_y_slices[i] = data_tuples[end]
                    end
                else
                    plot_x_slices[i] = data_tuples[1]
                    plot_y_slices[i] = data_tuples[2]
                end
            end
        end

        if !is_3d_axis
            link_mode = manager.widgets[:compare_link].selection[]
            is_linked = link_mode in (:fully_coupled, :axes_only)
            
            global_x_slices = Any[]
            global_y_slices = Any[]
            if is_linked
                for i in 1:num_plots
                    if haskey(plot_x_slices, i)
                        append!(global_x_slices, plot_x_slices[i])
                        append!(global_y_slices, plot_y_slices[i])
                    end
                end
            end
            
            for i in 1:num_plots
                !haskey(plot_x_slices, i) && continue
                
                use_x = _with_series(is_linked ? global_x_slices : plot_x_slices[i], :x)
                use_y = _with_series(is_linked && manager.compare_state[1] !== :fields ? global_y_slices : plot_y_slices[i], :y)
            # (markers in spacings: the half marker at the border inside the limits)
            use_x = _with_marker_margin(use_x, T, i, _axis_ui(:x_axis))
            use_y = _with_marker_margin(use_y, T, i, _axis_ui(:y_axis))
                
                # Check safe log scales instantly
                min_x = _safe_extrema(use_x)[1]
                min_y = _safe_extrema(use_y)[1]
                
                if axes[i].xscale[] == log10 && min_x <= 0; axes[i].xscale[] = identity; end
                if axes[i].yscale[] == log10 && min_y <= 0; axes[i].yscale[] = identity; end
                
                set_axis_limits_manager!(axes[i], use_x, use_y; precision = _data_precision(data))
            end
        end
        _enforce_camera_lock!(axes)
    end
    return true
end

# The floating-point type of the loaded data (its round-off decides when a range counts as constant).
function _data_precision(data)
    d = isempty(data) ? nothing : _get_first_valid(_primary_sweep(data))
    T = isnothing(d) ? Float64 : eltype(d.domain.mins)
    return T <: AbstractFloat ? T : Float64
end

# The methods drawn in subplot `i`: all active methods, or the `i`-th one with "Compare: methods". A configuration bound
# since the layout was built may have fewer active methods than the layout has subplots (until it is run).
function _subplot_methods(per_method::Bool, i::Int)
    methods = manager.methods[]
    per_method || return methods
    picks = manager.compare_state[4]   # (the compared methods: indices into the active ones)
    j = i <= length(picks) && picks[i] isa Integer ? picks[i] : i
    return j <= length(methods) ? [methods[j]] : Symbol[]
end

"""
    _handle_slider_trigger!(u_sel)

Analyzes the active N-dimensional data space and dynamically recalculates the `min`/`max` ranges of all UI sliders.

It guarantees that as users change fields (e.g., switching from Density to Momentum), the slider widgets instantly scale to the global bounds of the newly targeted field across all active simulation methods. It locks the `:PlotData` cascade while remapping to prevent accidental race conditions during evaluation.
"""
function _handle_slider_trigger!(u_sel)
    data = manager.plot_data[]
    isempty(data) && return false

    w = manager.widgets
    active_axes = manager.active_axes[]
    u_val = u_sel[]

    _, target_idx, _, _ = manager.compare_state
    _, sim_data = _get_active_sim_data(data)
    isnothing(sim_data) && return false

    dim_names = manager.plot_vars
    n_params = length(dim_names) - length(get_base_variables())

    target_field = (isnothing(u_val) || u_val === :none) ? :Solution : u_val
    base_stat = Symbol(first(_split_axis_symbol(target_field)))
    kept_syms = Tuple(get_kept_dims(base_stat, sim_data.domain))  # :Solution keeps every dimension
    slider_cache = manager.slider_cache
    rev_map = manager.reverse_map

    manager.locks[:PlotData] = true
    try
        for (i, dim_sym) in enumerate(dim_names)
            widget_key = i > n_params ? dim_sym : get(rev_map, dim_sym, Symbol("param_$i"))
            haskey(w, widget_key) || continue
            ctrl = w[widget_key]

            # A loaded position (CSV) waiting for a range that contains it takes precedence over the current one.
            pending_entry = get(manager.pending_sliders, widget_key, nothing)
            pending = isnothing(pending_entry) ? nothing : first(pending_entry)
            if length(ctrl.range[]) > 1 && isnothing(pending)
                slider_cache[widget_key] = Float64(ctrl.value[])
            end

            is_spatial, is_physically_disabled = i > n_params ?
                _is_spatial_dim(Val(manager.mode[]), dim_sym, sim_data, kept_syms) : (false, false)

            if i in active_axes || is_spatial || is_physically_disabled || target_idx == i || manager.line_state[2] == i
                if ctrl.range[] != [0.0]
                    ctrl.range[] = [0.0]
                end
                continue
            end

            new_range = i <= n_params ? _param_slider_range(data, i) : _dim_slider_range(data, dim_sym)
            changed = ctrl.range[] != new_range
            if changed
                old_val = something(pending, get(slider_cache, widget_key, Float64(ctrl.value[])))
                ctrl.range[] = new_range
                set_close_to!(ctrl, old_val)
            end
            # consumed once: by a new range, by a range that contains it, or by data run after the file was loaded (then
            # clamped: a position outside the range of the file's own data must not stay pending)
            if !isnothing(pending) && (changed || first(new_range) <= pending <= last(new_range) ||
                                       manager.data_generation > last(pending_entry))
                changed || set_close_to!(ctrl, pending)
                slider_cache[widget_key] = pending
                delete!(manager.pending_sliders, widget_key)
            end
        end
    finally
        manager.locks[:PlotData] = false
    end
    _sync_slider_rows!()  # rows without a choice to make are parked
    return true
end

# Slider positions of the i-th swept parameter: the sorted values (numeric) or their indices (non-numeric).
function _param_slider_range(data, i::Int)
    all_vals = Any[]
    for pd in values(data)
        i <= length(pd.active_param_values) && append!(all_vals, pd.active_param_values[i])
    end
    isempty(all_vals) && return [0.0]
    _is_numeric_sweep(all_vals) && return sort(unique(identity.(all_vals)))
    n = length(_primary_sweep(data).active_param_values[i])
    return collect(1:max(n, 1))
end

# Slider positions of a physical dimension: 100 steps across the extent of all loaded datasets.
function _dim_slider_range(data, dim_sym::Symbol)
    g_min, g_max = Inf, -Inf
    mode = Val(manager.mode[])
    for pd in values(data), s_data in pd.data
        isnothing(s_data) && continue
        vals = _get_dim_vals(mode, s_data, dim_sym)
        if !isnothing(vals) && !isempty(vals)
            l, h = extrema(vals)
            g_min = min(l, g_min)
            g_max = max(h, g_max)
        end
    end
    isinf(g_min) && return [0.0]
    return g_min == g_max ? [g_min] : range(g_min, g_max, length = 100)
end

"""
    _handle_data_trigger!(...)

A highly optimized update path used when the layout geometry and primitive types remain identical, but the internal numeric data needs to change (e.g., dragging a time slider or swapping parameter limits).

Instead of destroying and rebuilding the Makie `Axis`, this function extracts the new slice data via `fetch_pipeline_tuples` and directly mutates the active `Observable` buffers inside the `PlotManager` cache, achieving instant, tear-free rendering.
"""
function _handle_data_trigger!(
    ::Val{T}, axes, num_plots, compare_labels,
    x_sel, y_sel, z_sel, u_sel, c_sel, selector_obs,
    _build_param_indices, _mutate_compare_vals
) where T
    (isnothing(x_sel[]) || isnothing(u_sel[]) || x_sel[] == :none || u_sel[] == :none) && return false
    if PLOT_DIM_MAP[T] >= 2; (isnothing(y_sel[]) || y_sel[] == :none) && return false; end
    if PLOT_DIM_MAP[T] >= 3; (isnothing(z_sel[]) || z_sel[] == :none) && return false; end
    
    caches = manager.caches
    data = manager.plot_data[]

    (isempty(data) || isempty(caches) || isempty(manager.methods[])) && return false

    target, _, _, _ = manager.compare_state
    is_compare = target != :none
    is_3d_axis = PLOT_DIM_MAP[T] == 3 || is_surface(T)
    
    sel_vals = [to_value(obs) for obs in selector_obs]
    sim_data = _get_first_valid(_primary_sweep(data))
    
    # Create pooling dictionaries for data triggers
    plot_x_slices = Dict{Int, Any}()
    plot_y_slices = Dict{Int, Any}()

    manager.plot_titles = fill("", num_plots)
    manager.plot_title_parts = [Tuple{String, Vector{String}}[] for _ in 1:num_plots]

    for i in 1:num_plots
        mutated_sel_vals = is_compare ? _mutate_compare_vals(sel_vals, i) : sel_vals
        target_c_int = (is_compare && target == :component) ? manager.compare_state[4][i] : c_sel[]
        local_methods = _subplot_methods(is_compare && target == :methods, i)
        
        u_obs = _subplot_field(u_sel, i)   # (Compare: fields)
            data_tuples, valid_methods = _fetch_series(Val(manager.mode[]), data, local_methods, _build_param_indices, mutated_sel_vals, x_sel, y_sel, z_sel, u_obs, target_c_int; style = T)
        isempty(valid_methods) && continue
        _record_spacing!(i, data, valid_methods, mutated_sel_vals, data_tuples)
        data_tuples, clip_box = _apply_clip(T, data_tuples, data, valid_methods, mutated_sel_vals)
        _keep_clip_box!(axes[i], clip_box)
        
        data_tuples = apply_outlier_mask(axes[i], data_tuples, valid_methods, is_3d_axis)
        data_tuples = apply_log_mask(axes[i], data_tuples)
        plot_extrema_lines_manager!(axes[i], data_tuples, valid_methods, is_3d_axis)

        if !is_3d_axis
            if manager.mode[] == :lagrangian
                pts_slices = data_tuples[1]
                if !isempty(pts_slices) && eltype(pts_slices[1]) <: Point2f
                    plot_x_slices[i] = [[p[1] for p in s] for s in pts_slices]
                    plot_y_slices[i] = [[p[2] for p in s] for s in pts_slices]
                else
                    plot_x_slices[i] = pts_slices
                    plot_y_slices[i] = data_tuples[end]
                end
            else
                plot_x_slices[i] = data_tuples[1]
                plot_y_slices[i] = data_tuples[2]
            end
        end
        
        sync_data_to_cache!(caches[i], valid_methods, data_tuples, Val(PLOT_DIM_MAP[T]))
        
        active_title_indices = _get_active_title_indices(Val(manager.mode[]), x_sel, y_sel, z_sel, sim_data)
        
        parts = _title_parts(_title_skips(active_title_indices), manager.plot_vars, mutated_sel_vals,
                             something(_drawn_dataset(data, valid_methods, mutated_sel_vals), sim_data))
        
        ts = join(first.(parts), " | ")
        manager.plot_titles[i] = ts
        manager.plot_title_parts[i] = parts
            
        default_title = is_compare ? "$(compare_labels[i])" : parts

        _set_title!(axes[i], default_title)
    end
    
    if !is_3d_axis
        link_mode = manager.widgets[:compare_link].selection[]
        is_linked = link_mode in (:fully_coupled, :axes_only)
        
        global_x_slices = Any[]
        global_y_slices = Any[]
        if is_linked
            for i in 1:num_plots
                if haskey(plot_x_slices, i)
                    append!(global_x_slices, plot_x_slices[i])
                    append!(global_y_slices, plot_y_slices[i])
                end
            end
        end
        
        for i in 1:num_plots
            !haskey(plot_x_slices, i) && continue
            
            use_x = _with_series(is_linked ? global_x_slices : plot_x_slices[i], :x)
            use_y = _with_series(is_linked && manager.compare_state[1] !== :fields ? global_y_slices : plot_y_slices[i], :y)
            # (markers in spacings: the half marker at the border inside the limits)
            use_x = _with_marker_margin(use_x, T, i, _axis_ui(:x_axis))
            use_y = _with_marker_margin(use_y, T, i, _axis_ui(:y_axis))
            
            min_x = _safe_extrema(use_x)[1]
            min_y = _safe_extrema(use_y)[1]
            
            if axes[i].xscale[] == log10 && min_x <= 0; axes[i].xscale[] = identity; end
            if axes[i].yscale[] == log10 && min_y <= 0; axes[i].yscale[] = identity; end
            
            set_axis_limits_manager!(axes[i], use_x, use_y; precision = _data_precision(data))
        end
    end
    
    for ax in axes; apply_axis_limits_overrides!(ax); end
    _enforce_camera_lock!(axes)
    _check_time_axis!(data, sel_vals)   # (a slider moved to a run with other times: rebuild the comparison / lines)
    return true
end

"""
    _handle_ui_trigger!(::Val{T}, master_fig, plot_layout, axes, has_colorbar, u_sel) where T

The final step in the render pipeline cascade. 

Applies superficial aesthetic overrides (e.g., colormaps, line widths, marker styles, legend positioning) without recalculating or extracting underlying numeric data. It computes global/local color ranges for linked plots and finally resizes the `Figure` to fit the newly generated layout constraints.
"""
function _handle_ui_trigger!(::Val{T}, master_fig, plot_layout, axes, has_colorbar, u_sel) where T

    ui_app = manager.ui[:plot_style]
    is_3d_axis = PLOT_DIM_MAP[T] == 3 || is_surface(T)

    target, _, old_compare_labels, picks = manager.compare_state
    is_compare = target != :none
    
    # (labels set since the layout was built: `set_label!`; `picks` are the compared methods / components)
    dyn_compare_labels = copy(old_compare_labels)
    if target == :methods
        methods = manager.methods[]
        dyn_compare_labels = String[frontend_key(methods[j]) for j in picks if j isa Integer && j <= length(methods)]
    elseif target == :component
        dyn_compare_labels = String[frontend_key(Symbol("component_$j")) for j in picks]
    end

    # Calculate Global Colorrange for Linked Colorbars (compared fields are other quantities: each keeps its own range)
    link_mode = manager.widgets[:compare_link].selection[]
    is_linked_cb = link_mode in (:fully_coupled, :colorbar_only) && target !== :fields
    
    global_u = Float64[]
    if is_linked_cb
        for i in 1:length(axes)
            haskey(manager.caches, i) || continue
            for cache in values(manager.caches[i])
                append!(global_u, filter(isfinite, vec(cache.obs_u[])))
            end
        end
    end
    global_cr_obs = get_colorrange(ui_app, global_u)

    _update_categories!(length(axes))   # (particle pictures: the categories of the values shown now)
    _clear_category_legends!()
    for (i, ax) in enumerate(axes)
        if i <= length(manager.plot_titles)
            ts = i <= length(manager.plot_title_parts) ? manager.plot_title_parts[i] : manager.plot_titles[i]
            default_title = is_compare && !isempty(dyn_compare_labels) && i <= length(dyn_compare_labels) ? "$(dyn_compare_labels[i])" : ts
            _set_title!(ax, default_title)
        end
        
        _apply_axis_styles!(ax, T; u = _subplot_field(u_sel, i)[], component = _subplot_component(i))
        apply_axis_limits_overrides!(ax)
        
        if !is_3d_axis && haskey(ui_app, :reference)
            delete_plots_by_label!(ax, "Reference Lines")
            ref_exp = ui_app[:reference]
            !isempty(ref_exp) && plot_reference_lines!(ax, ref_exp; label = "Reference Lines", curves = _drawn_curves(i))
        end
        
        if haskey(manager.caches, i)
            # Calculate Local Colorrange
            local_u = Float64[]
            for cache in values(manager.caches[i])
                append!(local_u, filter(isfinite, vec(cache.obs_u[])))
            end
            local_cr_obs = get_colorrange(ui_app, local_u)
            
            cr_obs = is_linked_cb ? global_cr_obs : local_cr_obs

            for (method_name, cache) in manager.caches[i]
                m_idx = _style_index(method_name)
                isnothing(m_idx) && continue 
                
                colors = get(ui_app, :colors, nothing)
                c = !isnothing(colors) ? colors[mod1(m_idx, length(colors))] : :black
                
                for (key, prim) in cache.primitives
                    # Pass the computed cr_obs
                    apply_ui_style!(key, prim, ui_app, c, cr_obs; index = m_idx)
                    # (the particle styles: markers in pixels or spacings)
                    key in PARTICLE_PICTURE_STYLES && _set_particle_markersize!(prim, ui_app, i)
                end
            end
            
            if has_colorbar && haskey(manager.categories, i)
                _draw_category_legend!(plot_layout, i, _subplot_field(u_sel, i)[])
            elseif has_colorbar
                plot_obj = _find_first_drawable_primitive(manager.caches[i])
                if !isnothing(plot_obj)
                    # Push the mathematically perfect cr_obs to the colorbar
                    create_or_update_colorbar!(plot_layout, plot_obj, cr_obs, _dependent_label(_subplot_field(u_sel, i)[], _subplot_component(i)), i)
                end
            end
        end
    end
    
    PLOT_DIM_MAP[T] == 1 && !is_3d_axis && _draw_insets!(plot_layout, axes)   # (studio_inset!)
    if !is_3d_axis && T in LEGEND_SUPPORTED_PLOTS
        create_or_update_legend!(plot_layout, _collect_legend_elements(ui_app)...)
    end
    
    # Block dynamic resizing if backend is recording
    if !manager.is_exporting
        _resize_to_settled_layout!(master_fig)
    end
    
    _enforce_camera_lock!(axes)
end

# ==============================================================================
# --- RENDER PIPELINE HELPERS ---
# ==============================================================================

"""
    _mutate_compare_vals(current_sels, idx)

Helper function for multi-column comparison grids. Intercepts the global slider positions and substitutes the specific value required by the current subplot `idx` (e.g., assigning a specific time step to column 2).
"""
function _mutate_compare_vals(current_sels, idx)
    t_val, t_idx, c_labels, c_vals = manager.compare_state
    mutated = collect(current_sels)
    if !isnothing(t_idx) && !isempty(c_vals) && idx <= length(c_vals)
        mutated[t_idx] = c_vals[idx]
    end
    return mutated
end

# The dataset drawn for `methods` at the slider values `vals` (a numerical method's, if one is drawn), whose time and
# grid values the title shows; `nothing` if none is loaded. With *Lines* the drawn keys are series keys (`upwind##2`):
# the method's dataset at the line's value.
function _drawn_dataset(data, methods, vals)
    for numeric_only in (true, false), key in methods
        m, v = _series_method_and_vals(data, key, vals)
        (numeric_only && is_reference_method(m)) && continue
        pd = get(data, m, nothing)
        isnothing(pd) && continue
        d = pd.data[_build_param_indices(pd, v)...]
        isnothing(d) || return d
    end
    return nothing
end

# The method of a drawn key and the slider values of its data: a method as it is, a series key (`_series_key`) its
# method and `vals` with the line's value set.
function _series_method_and_vals(data, key::Symbol, vals)
    haskey(data, key) && return key, vals
    s = String(key)
    r = findlast("##", s)
    isnothing(r) && return key, vals
    j = tryparse(Int, s[last(r)+1:end])
    _, idx, _, line_vals = manager.line_state
    (isnothing(j) || isnothing(idx) || !(1 <= j <= length(line_vals))) && return key, vals
    v = collect(vals)
    idx <= length(v) && (v[idx] = line_vals[j])
    return Symbol(s[1:first(r)-1]), v
end

# The observables of the slider values in the order of `manager.plot_vars`. Parameters without a slider (more swept
# parameters than `max_params`) stay at their first value.
function _selector_observables()
    w, rev_map = manager.widgets, manager.reverse_map
    return map(manager.plot_vars) do n
        w_key = haskey(rev_map, n) ? rev_map[n] : n
        haskey(w, w_key) ? w[w_key].value : Observable{Any}(_fallback_selector_value(n))
    end
end

# The stored times of the run the sliders select (their values `vals`): the drawn numerical method's dataset (see
# `_drawn_dataset`), or the first loaded one; `nothing` without a time dimension. A comparison over time and the lines
# over time are at these times, so a sweep that changes the time axis (e.g. over the end time) shows the drawn run's.
function _selected_times(data, vals)
    d = _drawn_dataset(data, manager.methods[], vals)
    isnothing(d) && (d = _get_first_valid(_primary_sweep(data)))
    (isnothing(d) || isnothing(d.domain.time_dim)) && return nothing
    return _get_time_vals(Val(manager.mode[]), d, findfirst(==(d.domain.time_dim), d.domain.dim_keys))
end

# After a slider moved (the PlotData step, slider values `sel_vals`): with a comparison or lines over time built for
# other times than the selected run's (`manager.time_axis`), schedules the layout step that rebuilds them for this run.
# Nothing to do without one (the usual case) or with the same times; not during an export (the window is rebuilt after
# it), and not again for the times of the last rebuild if the layout still took others (no loop).
function _check_time_axis!(data, sel_vals)
    built = manager.time_axis
    isnothing(built) && return
    times = _selected_times(data, sel_vals)
    if isnothing(times) || times === built || times == built
        manager.time_rebuild_target = nothing
        return
    end
    (manager.is_exporting || times == manager.time_rebuild_target) && return
    manager.time_rebuild_scheduled && return
    manager.time_rebuild_scheduled = true
    # (the layout is a higher tier than the slider step: it runs after the slider's cascade has returned)
    @async try
        _run_time_axis_rebuild!(wait = true)
    catch e   # (nobody waits for the task: report instead of failing silently)
        manager.time_rebuild_scheduled = false
        @error "Rebuilding the comparison / lines over time for the selected run failed." exception = (e, catch_backtrace())
    end
    return
end

# Runs the layout step `_check_time_axis!` scheduled, if it is still needed: once no tier is busy and no change is
# pending (Run Simulation, Apply Layout, Update Plot rebuild anyway). `wait`: the scheduled task waits for a running
# cascade to finish; otherwise (the scripting API, which shows the rebuilt view at once) it returns if one runs.
function _run_time_axis_rebuild!(; wait::Bool = false)
    manager.time_rebuild_scheduled || return false
    busy() = manager.is_exporting || any(values(manager.locks))
    if wait
        for _ in 1:200
            busy() || break
            sleep(0.01)
        end
    end
    busy() && return false
    manager.time_rebuild_scheduled = false
    (manager.is_open && !isnothing(manager.time_axis) && !isempty(manager.plot_data[])) || return false
    any(k -> manager.flags[k][], (:Simulation, :Layout, :Plot)) && return false
    times = _selected_times(manager.plot_data[], Any[to_value(o) for o in _selector_observables()])
    (isnothing(times) || times == manager.time_axis) && return false
    manager.time_rebuild_target = times
    manager.triggers[:Layout][] += 1
    return true
end

"""
    _build_param_indices(pd, mutated_vals)

Transforms continuous floating-point UI slider values into strict integer array indices to query the active `PlotSweepData` tensor using nearest-neighbor bounds checking.
"""
function _build_param_indices(pd, mutated_vals)
    n_params = length(pd.active_param_keys)
    return ntuple(d -> _param_index(pd.active_param_values[d], mutated_vals[d]), n_params)
end

"""
    _initialize_render_layout!(plot_layout::GridLayout, ::Val{T}) where T

Analyzes the active `PlotManager` states to determine the exact grid dimensions, spanning constraints, and component requirements (e.g., Colorbars, Legends) before any plot primitives are instantiated. 

Returns a structured dictionary allocating specific Makie objects to concrete row/col coordinates.
"""
function _initialize_render_layout!(plot_layout::GridLayout, ::Val{T}) where T
    is_3d_axis = PLOT_DIM_MAP[T] == 3 || is_surface(T)
    w = manager.widgets
    selector_obs = _selector_observables()

    x_sel, y_sel = w[:x_axis].selection, w[:y_axis].selection
    z_sel, u_sel = w[:z_axis].selection, w[:u_axis].selection
    c_sel = w[:component].selection
    
    target = w[:compare_target].selection[]
    cols = w[:compare_columns].selection[]
    link_mode = w[:compare_link].selection[]
    
    num_plots, compare_labels, compare_vals = 1, String[], Any[]

    sim_data, pd_first, times = nothing, nothing, nothing
    if !isempty(manager.plot_data[])
        pd_first = _primary_sweep(manager.plot_data[])
        sim_data = _get_first_valid(pd_first)
        # (the times of a comparison or lines over time: the run the sliders select, which may differ from the first)
        times = _selected_times(manager.plot_data[], Any[to_value(o) for o in selector_obs])

        if !isnothing(sim_data)
            chosen = haskey(w, :compare_values) ? w[:compare_values].selection[] : "all"
            if target == :methods
                names = collect(manager.methods[])
                picks = _compare_selection(chosen, names, :names)
                compare_labels = String[frontend_key(m) for m in names[picks]]
                compare_vals = picks   # (indices into the active methods, see `_subplot_methods`)
                num_plots = length(compare_labels)
            elseif target == :fields
                names = Symbol[o[2] for o in w[:u_axis].options[] if o[2] isa Symbol && o[2] !== :none]
                picks = _compare_selection(chosen, names, :names)
                compare_vals = names[picks]   # (the dependent field of each subplot)
                compare_labels = String[frontend_key(f) for f in compare_vals]
                num_plots = length(compare_vals)
            elseif target == :component
                target_tensor = get(sim_data.stats, u_sel[], sim_data.stats[:Solution])
                picks = _compare_selection(chosen, collect(1:_get_component_num_plots(Val(manager.mode[]), target_tensor)),
                                           :components)
                compare_labels = String[frontend_key(Symbol("component_$i")) for i in picks]
                compare_vals = picks
                num_plots = length(compare_vals)
            elseif target === :time
                t_dim = sim_data.domain.time_dim
                if !isnothing(t_dim) && !isnothing(times)
                    t_vals = collect(times)   # (typed times: the nearest stored one each, the time drawn)
                    compare_vals = t_vals[_compare_selection(chosen, t_vals, :numbers)]
                    sci = _sci_set(compare_vals)
                    compare_labels = ["$(t_dim) = $(_fmt_compare(t; sci))" for t in compare_vals]
                    num_plots = length(compare_vals)
                end
            elseif target in manager.plot_vars
                idx = findfirst(isequal(target), manager.plot_vars)
                if idx <= length(pd_first.active_param_values)
                    vals = pd_first.active_param_values[idx]
                    picks = _compare_selection(chosen, vals, _is_numeric_sweep(vals) ? :numbers : :names)
                    sci = _sci_set(vals[picks])   # (one notation for all: 1e-5, 1e-4, not 1e-5, 0.0001)
                    compare_labels = [_param_text(target, v, _fmt_compare; sci) for v in vals[picks]]
                    # Non-numeric sweeps are addressed by index (like their sliders).
                    compare_vals = _is_numeric_sweep(vals) ? collect(vals[picks]) : collect(picks)
                    num_plots = length(compare_vals)
                end
            end
        end
    end

    # Fall back to a single plot if the comparison cannot be resolved (e.g. no data loaded yet).
    if target == :none || num_plots == 0 || length(compare_labels) < num_plots
        num_plots = 1; target = :none; compare_labels = String[]; compare_vals = Any[]
    end
    is_det, halign, valign = _parse_legend_position(target)  # the new target (Compare_State is stored below)
    _resolve_line_state!(T, target, pd_first, sim_data, times)
    over_time = target === :time || manager.line_state[1] === :time
    manager.time_axis = over_time ? times : nothing   # (`_check_time_axis!` rebuilds for a run with other times)

    # (compared methods need no legend: the titles name them; unless lines run over a parameter or time, which the
    # legend names, the same in every subplot)
    has_legend = T in LEGEND_SUPPORTED_PLOTS && (target != :methods || !isnothing(manager.line_state[2]))
    has_colorbar = T in COLORBAR_SUPPORTED_PLOTS

    # (compared fields: a colorbar per subplot, as decoupled, whatever the coupling; the layout uses the mode only for
    # the colorbars)
    cb_link_mode = target === :fields ? :decoupled : link_mode
    layout_dict = calculate_layout_dictionary(num_plots, cols, cb_link_mode, has_legend, is_det, halign, valign, has_colorbar)
    manager.layout_dict[] = layout_dict
    
    axes = []
    for i in 1:num_plots
        r, c_idx = layout_dict[:Plots][i]
        ax = is_3d_axis ? Axis3(plot_layout[r, c_idx]; perspectiveness = 0.5, _axis_font_kwargs(true)...) :
                          Axis(plot_layout[r, c_idx]; _axis_font_kwargs()...)
        if ax isa Axis3
            # (the label margins follow the camera: the z label changes sides; the axis and its listeners go together)
            onany((_...) -> _update_axis3_protrusions!(ax; resize = true), ax.azimuth, ax.elevation)
        end
        push!(axes, ax)
    end
    
    p_w, p_h = _plot_size()   # (the window's Plot Width and Height, or the export's `axis_size`)
    for i in 1:plot_layout.size[1]; rowsize!(plot_layout, i, Auto()); end
    for i in 1:plot_layout.size[2]; colsize!(plot_layout, i, Auto()); end
    # (the gaps too: a colourbar's gap, `axis_general.colorbar_gap`, belongs to the layout it was set in)
    for i in 1:(plot_layout.size[2] - 1); colgap!(plot_layout, i, plot_layout.default_colgap); end
    
    for i in 1:num_plots
        r, c_idx = layout_dict[:Plots][i]
        rowsize!(plot_layout, r, Fixed(p_h))
        colsize!(plot_layout, c_idx, Fixed(p_w))
    end
    
    if !is_3d_axis && link_mode in (:fully_coupled, :axes_only)
        # (Compare: fields: other quantities, so only the x axes are shared)
        target === :fields ? linkxaxes!(axes...) : linkaxes!(axes...)
    end
    
    target_idx = if target === :time
        isnothing(sim_data) ? nothing : findfirst(isequal(sim_data.domain.time_dim), manager.plot_vars)
    elseif target in (:none, :methods, :component, :fields)
        nothing
    else
        findfirst(isequal(target), manager.plot_vars)
    end

    manager.compare_state = (target, target_idx, compare_labels, compare_vals)

    return axes, num_plots, compare_labels, x_sel, y_sel, z_sel, u_sel, c_sel, selector_obs, has_colorbar
end

# The lines of 1D plots (*Lines*, *Line Values*): one per method, or one per method and chosen value of time or a swept
# parameter (not the compared one); `manager.line_state`, and the series keys in drawing order (`manager.series`).
# With the methods compared (one per subplot) the lines are named and coloured by their value alone, the same in
# every subplot, and the legend lists each value once. Lines over time are at `times`, the selected run's (`_selected_times`).
function _resolve_line_state!(T::Symbol, compare_target, pd, sim_data, times)
    w = manager.widgets
    manager.line_state = (:methods, nothing, String[], Any[])
    empty!(manager.series)
    empty!(manager.series_labels)
    empty!(manager.series_style)
    target = haskey(w, :line_target) ? w[:line_target].selection[] : :methods
    if target === compare_target && !(target in (:methods, :none))
        _status!("Lines over $(frontend_key(target === :time ? :t : target)) are off: it is the compared variable " *
                 "(Compare); choose another one for the lines or the comparison.", :warn)
    end
    (target in (:methods, :none) || target === compare_target || !(T in LEGEND_SUPPORTED_PLOTS) || isnothing(sim_data) ||
     isnothing(pd)) && return
    chosen = haskey(w, :line_values) ? w[:line_values].selection[] : "all"
    if target === :time
        t_dim = sim_data.domain.time_dim
        (isnothing(t_dim) || isnothing(times)) && return
        idx = findfirst(==(t_dim), manager.plot_vars)
        t_vals = collect(times)
        vals = t_vals[_compare_selection(chosen, t_vals, :numbers; which = :line)]   # (typed times: the nearest stored one each)
        sci = _sci_set(vals)
        labels = ["$(frontend_key(t_dim)) = $(_fmt_compare(t; sci))" for t in vals]
    else
        idx = findfirst(isequal(target), manager.plot_vars)
        (isnothing(idx) || idx > length(pd.active_param_values)) && return
        all_vals = pd.active_param_values[idx]
        numeric = _is_numeric_sweep(all_vals)
        picks = _compare_selection(chosen, all_vals, numeric ? :numbers : :names; which = :line)
        sci = _sci_set(all_vals[picks])
        labels = [_param_text(target, v, _fmt_compare; sci) for v in all_vals[picks]]
        vals = numeric ? collect(all_vals[picks]) : collect(picks)   # (non-numeric sweeps by index, like their sliders)
    end
    (isnothing(idx) || isempty(vals)) && return
    # (a variable on a plot axis, e.g. the x axis over the swept parameter: a line per value would draw the same curve
    # once per value)
    if idx in manager.active_axes[]
        _status!("Lines over $(frontend_key(target === :time ? :t : target)) are off: it is on a plot axis; choose " *
                 "another variable for the lines (Lines) or the axis.", :warn)
        return
    end
    manager.line_state = (target, idx, labels, vals)
    methods = manager.methods[]
    by_value = compare_target === :methods   # (the methods are the subplots' titles)
    for (j, label) in enumerate(labels), m in methods
        key = _series_key(m, j)
        push!(manager.series, key)
        manager.series_labels[key] = by_value || length(methods) == 1 ? label : "$(frontend_key(m)), $label"
        manager.series_style[key] = by_value ? j : length(manager.series)
    end
    return
end

_series_key(m::Symbol, j::Int) = Symbol(m, "##", j)

# The data of the lines of a subplot: `fetch_pipeline_tuples` for the methods, or, with *Lines* over a parameter or time,
# for every method and chosen value (its slider position set to that value), keyed by the series keys. The curves of
# a 1D plot of style `style` get the display transform of `y_axis_1d.transform` (`_transform_tuples`).
function _fetch_series(mode, data, local_methods, build_idx, sel_vals, x_sel, y_sel, z_sel, u_sel, c_int; style::Symbol = :none)
    tf = _curve_transform(style)
    function fetch(sv, key_of)
        tuples, valid = fetch_pipeline_tuples(mode, data, local_methods, build_idx, sv, x_sel, y_sel, z_sel, u_sel, c_int)
        isnothing(tf) && return tuples, valid
        ref_fetch = () -> fetch_pipeline_tuples(mode, data, [tf[2]], build_idx, sv, x_sel, y_sel, z_sel, u_sel, c_int)
        return _transform_tuples(tuples, Symbol[key_of(m) for m in valid], tf, ref_fetch), valid
    end
    _, idx, _, vals = manager.line_state
    (isnothing(idx) || isempty(vals)) && return fetch(sel_vals, identity)
    cols, keys = nothing, Symbol[]
    for (j, v) in enumerate(vals)
        sv = collect(sel_vals)
        sv[idx] = v
        tuples, valid = fetch(sv, m -> _series_key(m, j))
        isnothing(cols) && (cols = [Any[] for _ in tuples])
        for (m_i, m) in enumerate(valid)
            for c in eachindex(tuples)
                push!(cols[c], tuples[c][m_i])
            end
            push!(keys, _series_key(m, j))
        end
    end
    return (isnothing(cols) ? () : Tuple(cols)), keys
end

# The colour, marker and line style index of a method or series: its position in the drawing order, or, with the
# methods compared, the index of the line's value (see `_resolve_line_state!`)
_style_index(key::Symbol) = haskey(manager.series_style, key) ? manager.series_style[key] : findfirst(==(key), manager.methods[])

# The plot_vars a title leaves out: the plotted axes and the parameter the lines run over
_title_skips(active) = Tuple(isnothing(manager.line_state[2]) ? active : [collect(active); manager.line_state[2]])

# The dependent field of subplot `i`: the selected one, or with *Compare: fields* the subplot's own (a `Ref`, read like
# the selection's observable)
_subplot_field(u_sel, i::Int) = manager.compare_state[1] === :fields && i <= length(manager.compare_state[4]) ?
                                Ref{Any}(manager.compare_state[4][i]) : u_sel
