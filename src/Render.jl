# =============================================================================
# --- Render.jl ---
# =============================================================================
"""
    get_base_method_index(ui_app::Dict, active_methods::Vector{Symbol})

Determines which active method is drawn by single-method primitives (heatmaps, surfaces, volumes, …) where overlaying
several fields is impossible, and returns its index in `active_methods`. The UI option `method_index` counts the
numerical methods first and the reference methods after them, so the default (`1`) shows a numerical method even
though references are listed first.
"""
function get_base_method_index(ui_app::Dict, active_methods::AbstractVector)
    isempty(active_methods) && return 1
    order = vcat(findall(m -> !is_reference_method(m), active_methods), findall(is_reference_method, active_methods))
    raw_idx = get(ui_app, :method_index, 1)
    raw_idx isa Integer || (raw_idx = 1)
    return order[clamp(raw_idx, 1, length(order))]
end

"""
    _unwrap_1tuples(data)

Safely unwraps deeply nested arrays of 1-element tuples (common when isolating single variables from complex vector states) into a flat `Vector{Float64}` required by Makie's native 1D drawing routines.
"""
function _unwrap_1tuples(data)
    if !isempty(data) && (first(data) isa Tuple || first(data) isa AbstractVector) && length(first(data)) == 1
        return Float64[d[1] for d in data]
    end
    return data
end

# -----------------------------------------------------------------------------
# GRID FLATTENING HELPERS (NaN Separators for Connected Lines)
# -----------------------------------------------------------------------------
"""
    build_2d_lines_grid(xs, ys, us, dir::Symbol)

Flattens a dense 2D Eulerian grid into a single, contiguous 1D array of coordinates by interlacing `NaN` separators. 
This mathematical trick forces Makie's `lines!` function to draw hundreds of independent, parallel slices (either `:vertical` or `:horizontal`) in a single ultra-fast render call without creating a dense mesh.
"""
function build_2d_lines_grid(xs, ys, us, dir::Symbol)
    X, Y, U = Float64[], Float64[], Float64[]
    Nx, Ny = length(xs), length(ys)
    
    if dir === :vertical
        for i in 1:Nx
            append!(X, fill(xs[i], Ny)); push!(X, NaN)
            append!(Y, ys); push!(Y, NaN)
            append!(U, us[i, :]); push!(U, NaN)
        end
    else 
        for j in 1:Ny
            append!(X, xs); push!(X, NaN)
            append!(Y, fill(ys[j], Nx)); push!(Y, NaN)
            append!(U, us[:, j]); push!(U, NaN)
        end
    end
    return X, Y, U
end

"""
    build_3d_lines_grid(xs, ys, zs, us, dir::Symbol)

Expands the `NaN` separator trick to 3D Eulerian tensors, constructing massive point clouds of independent line segments projected along a specific primary viewing axis (`:vertical`, `:depth`, or `:horizontal`).
"""
function build_3d_lines_grid(xs, ys, zs, us, dir::Symbol)
    X, Y, Z, U = Float64[], Float64[], Float64[], Float64[]
    Nx, Ny, Nz = length(xs), length(ys), length(zs)
    
    if dir === :vertical || dir === :along_y
        for i in 1:Nx, k in 1:Nz
            append!(X, fill(xs[i], Ny)); push!(X, NaN)
            append!(Y, ys); push!(Y, NaN)
            append!(Z, fill(zs[k], Ny)); push!(Z, NaN)
            append!(U, us[i, :, k]); push!(U, NaN)
        end
    elseif dir === :depth || dir === :along_z
        for i in 1:Nx, j in 1:Ny
            append!(X, fill(xs[i], Nz)); push!(X, NaN)
            append!(Y, fill(ys[j], Nz)); push!(Y, NaN)
            append!(Z, zs); push!(Z, NaN)
            append!(U, us[i, j, :]); push!(U, NaN)
        end
    else 
        for j in 1:Ny, k in 1:Nz
            append!(X, xs); push!(X, NaN)
            append!(Y, fill(ys[j], Nx)); push!(Y, NaN)
            append!(Z, fill(zs[k], Nx)); push!(Z, NaN)
            append!(U, us[:, j, k]); push!(U, NaN)
        end
    end
    return X, Y, Z, U
end

# -----------------------------------------------------------------------------
# PRIMITIVE INITIALIZERS 
# -----------------------------------------------------------------------------
# Note: The following docstring applies generally to all `initialize_base_plot!` dispatches.


# -----------------------------------------------------------------------------
# 1D PRIMITIVES
# -----------------------------------------------------------------------------
"""
    initialize_base_plot!(plot_layout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{PlotStyle}, plot_idx)

The fundamental dispatch bridge between numeric arrays and graphical representations. 

For each supported `PlotStyle` (e.g., `:lines_1d`, `:heatmap_flat`, `:scatter_surface`), this function:
1. Allocates a fresh `EulerianPlotCache` or `LagrangianPlotCache`.
2. Binds the initial numeric slices (from `data_tuples`) to Makie `Observable`s.
3. Extracts visual styles (colors, line widths, marker sizes, rasterization settings) from the UI dictionary.
4. Instantiates the low-level Makie primitive (e.g., `lines!`, `contour3d!`, `volume!`).
5. Stores the primitive references back into the global cache for subsequent color/style syncing and legend generation.
"""
function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:lines_1d}, plot_idx::Int)
    
    xs_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    
    for (m_idx, label) in enumerate(active_methods)
        cache = EulerianPlotCache()
        cache.obs_x.val = _unwrap_1tuples(xs_slices[m_idx])
        cache.obs_u.val = _unwrap_1tuples(us_slices[m_idx])
        
        s_idx = something(_style_index(label), m_idx)   # (the legend's index: counts methods without data too)
        c  = Makie.to_color(ui_app[:colors][mod1(s_idx, end)])
        ls = _method_line_style(ui_app, s_idx)
        lw = ui_app[:line_width] 

        raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
        
        l = lines!(ax, cache.obs_x, cache.obs_u; color=c, linewidth=lw, linestyle=ls, rasterize=raster)
        cache.primitives[:lines_1d] = l
        cache_dict[label] = cache
        
    end
end

# -----------------------------------------------------------------------------
# 2D PRIMITIVES
# -----------------------------------------------------------------------------

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:contour_colors}, plot_idx::Int)
    
    xs_slices, ys_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    
    for (m_idx, label) in enumerate(active_methods)
        cache = EulerianPlotCache()
        cache.obs_x.val = xs_slices[m_idx]
        cache.obs_y.val = ys_slices[m_idx]
        cache.obs_u.val = us_slices[m_idx]

        color = Makie.to_color(ui_app[:colors][mod1(m_idx, length(ui_app[:colors]))])
        lw    = ui_app[:line_width] 
        raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
        
        ct = contour!(ax, cache.obs_x, cache.obs_y, cache.obs_u; levels=ui_app[:levels], color=color, linewidth=lw, labels=ui_app[:labels], rasterize=raster) 
        
        cache.primitives[:contour_colors] = ct
        cache_dict[label] = cache

    end
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:heatmap_flat}, plot_idx::Int)
    
    xs, ys, us = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx] 
    cache = EulerianPlotCache()
    
    cache.obs_x.val = xs[base_idx]
    cache.obs_y.val = ys[base_idx]
    cache.obs_u.val = us[base_idx]

    valid_u = filter(isfinite, us[base_idx])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

    hm = heatmap!(ax, cache.obs_x, cache.obs_y, cache.obs_u; colormap=ui_app[:color_map], colorrange=cr_obs, rasterize=raster) 

    cache.primitives[:heatmap_flat] = hm
    cache_dict[label] = cache
    create_or_update_colorbar!(plot_layout, hm, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:lines_2d}, plot_idx::Int)
    
    xs_slices, ys_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    cache = EulerianPlotCache()
    
    dir = get(ui_app, :line_direction, :horizontal) 
    X, Y, U = build_2d_lines_grid(xs_slices[base_idx], ys_slices[base_idx], us_slices[base_idx], dir)
    cache.obs_x.val = X
    cache.obs_y.val = Y
    cache.obs_u.val = U

    valid_u = filter(isfinite, cache.obs_u[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

    l2d = lines!(ax, cache.obs_x, cache.obs_y; color=cache.obs_u, colormap=ui_app[:color_map], colorrange=cr_obs, linewidth=ui_app[:line_width], rasterize=raster) 
    cache.primitives[:lines_2d] = l2d
    cache_dict[label] = cache
    create_or_update_colorbar!(plot_layout, l2d, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:contour_cmap}, plot_idx::Int)
    
    xs_slices, ys_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]

    base_idx = get_base_method_index(ui_app, active_methods)
    base_label = active_methods[base_idx]

    cache = EulerianPlotCache()
    cache.obs_x.val = xs_slices[base_idx]
    cache.obs_y.val = ys_slices[base_idx]
    cache.obs_u.val = us_slices[base_idx]
    
    valid_u = filter(isfinite, cache.obs_u[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

    ct = contour!(ax, cache.obs_x, cache.obs_y, cache.obs_u; 
        colormap=ui_app[:color_map], colorrange=cr_obs, 
        levels=ui_app[:levels], linewidth=ui_app[:line_width], labels=ui_app[:labels] , rasterize=raster
    )
    
    cache.primitives[:contour_cmap] = ct
    cache_dict[base_label] = cache
    create_or_update_colorbar!(plot_layout, ct, cr_obs, frontend_key(base_label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:contour_f}, plot_idx::Int)

    xs_slices, ys_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]

    valid_u = filter(isfinite, us_slices[base_idx])
    cr_obs = get_colorrange(ui_app, valid_u)
    
    lvl_range = range(cr_obs[][1], cr_obs[][2], length=max(2, ui_app[:levels]))   # (as `apply_ui_style!`)
    
    cache = EulerianPlotCache()
    cache.obs_x.val = xs_slices[base_idx]
    cache.obs_y.val = ys_slices[base_idx]
    cache.obs_u.val = us_slices[base_idx]
    
    raster = manager.ui[:export][:rasterization_enabled] ? manager.ui[:export][:rasterization_quality] : false

    cf = contourf!(ax, cache.obs_x, cache.obs_y, cache.obs_u; 
                   colormap=ui_app[:color_map], 
                   colorrange=cr_obs, 
                   levels=lvl_range, 
                   rasterize=raster) 

    cache.primitives[:contour_f] = cf
    cache_dict[label] = cache

    create_or_update_colorbar!(plot_layout, cf, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:heatmap_surface}, plot_idx::Int)
    
    xs_slices, ys_slices, us_slices = data_tuples 
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    
    cache = EulerianPlotCache()
    cache.obs_x.val = xs_slices[base_idx]
    cache.obs_y.val = ys_slices[base_idx]
    cache.obs_u.val = us_slices[base_idx]
    
    valid_u = filter(isfinite, us_slices[base_idx])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

    sf = surface!(ax, cache.obs_x, cache.obs_y, cache.obs_u; colormap=ui_app[:color_map], colorrange=cr_obs, rasterize=raster ) 
    cache.primitives[:heatmap_surface] = sf
    cache_dict[label] = cache
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:scatter_surface}, plot_idx::Int)
    
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    pts_slices, us_slices = data_tuples

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    
    cache = LagrangianPlotCache()
    cache.obs_pts.val = pts_slices[base_idx]
    cache.obs_u.val   = us_slices[base_idx]

    valid_u = filter(isfinite, cache.obs_u[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
    
    pts_3d = lift(cache.obs_pts, cache.obs_u) do pts, us
        [Point3f(p[1], p[2], u) for (p, u) in zip(pts, us)]
    end

    sc = _particle_scatter!(ax, pts_3d, cache.obs_u, cr_obs, raster, :scatter_surface, plot_idx)
    
    cache.primitives[:scatter_surface] = sc
    cache_dict[label] = cache
    haskey(manager.categories, plot_idx) || create_or_update_colorbar!(plot_layout, sc, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:contour_surface}, plot_idx::Int)
    
    xs_slices, ys_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    
    for (m_idx, label) in enumerate(active_methods)
        cache = EulerianPlotCache()
        
        cache.obs_x.val = xs_slices[m_idx]
        cache.obs_y.val = ys_slices[m_idx]
        cache.obs_u.val = us_slices[m_idx]

        color = Makie.to_color(ui_app[:colors][mod1(m_idx, length(ui_app[:colors]))])
        lw    = ui_app[:line_width] 
        raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
        
        cs = contour3d!(ax, cache.obs_x, cache.obs_y, cache.obs_u; 
                        levels=ui_app[:levels], color=color, linewidth=lw, rasterize=raster) 
        
        cache.primitives[:contour_surface] = cs
        cache_dict[label] = cache

    end
end

# -----------------------------------------------------------------------------
# 3D PRIMITIVES
# -----------------------------------------------------------------------------
function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:volume_3d}, plot_idx::Int)
    
    xs_slices, ys_slices, zs_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    
    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    x_data, y_data, z_data, u_data = xs_slices[base_idx], ys_slices[base_idx], zs_slices[base_idx], us_slices[base_idx]

    cache = EulerianPlotCache()
    cache.obs_x.val = extrema(x_data)
    cache.obs_y.val = extrema(y_data)
    cache.obs_z.val = extrema(z_data)
    cache.obs_u.val = u_data
    
    valid_u = filter(isfinite, u_data)
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

    vol = volume!(ax, cache.obs_x, cache.obs_y, cache.obs_z, cache.obs_u; colormap=ui_app[:color_map], colorrange=cr_obs, rasterize=raster) 
    
    cache.primitives[:volume_3d] = vol
    cache_dict[label] = cache
    create_or_update_colorbar!(plot_layout, vol, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:lines_3d}, plot_idx::Int)
    
    xs_slices, ys_slices, zs_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    cache = EulerianPlotCache()
    
    dir = get(ui_app, :line_direction, :horizontal)
    X, Y, Z, U = build_3d_lines_grid(xs_slices[base_idx], ys_slices[base_idx], zs_slices[base_idx], us_slices[base_idx], dir)
    cache.obs_x.val = X
    cache.obs_y.val = Y
    cache.obs_z.val = Z
    cache.obs_u.val = U

    valid_u = filter(isfinite, cache.obs_u[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

    l3d = lines!(ax, cache.obs_x, cache.obs_y, cache.obs_z; color=cache.obs_u, colormap=ui_app[:color_map], colorrange=cr_obs, linewidth=ui_app[:line_width], rasterize=raster) 
    cache.primitives[:lines_3d] = l3d
    cache_dict[label] = cache
    create_or_update_colorbar!(plot_layout, l3d, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:contour_3d}, plot_idx::Int)
    
    xs_slices, ys_slices, zs_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    
    cache = EulerianPlotCache()
    
    cache.obs_x.val = extrema(xs_slices[base_idx])
    cache.obs_y.val = extrema(ys_slices[base_idx])
    cache.obs_z.val = extrema(zs_slices[base_idx])
    cache.obs_u.val = us_slices[base_idx]
    
    valid_u = filter(isfinite, cache.obs_u[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

    ct3d = contour!(ax, cache.obs_x, cache.obs_y, cache.obs_z, cache.obs_u; 
                    colormap=ui_app[:color_map], colorrange=cr_obs, levels=ui_app[:levels], rasterize=raster) 
    
    cache.primitives[:contour_3d] = ct3d
    cache_dict[label] = cache
    create_or_update_colorbar!(plot_layout, ct3d, cr_obs, frontend_key(label), plot_idx)
end

# =============================================================================
# HYBRID 2D/3D PRIMITIVES (Eulerian Grids and Lagrangian Particles)
# =============================================================================

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:scatter_2d}, plot_idx::Int)
    
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    is_eul = manager.mode[] == :eulerian

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    
    cache = is_eul ? EulerianPlotCache() : LagrangianPlotCache()

    if is_eul
        xs_slices, ys_slices, us_slices = data_tuples
        cache.obs_x.val = xs_slices[base_idx]
        cache.obs_y.val = ys_slices[base_idx]
        cache.obs_u.val = us_slices[base_idx]
        
        # Depends on obs_u as well: data updates only notify obs_u (see sync_data_to_cache!).
        pts_2d = lift(cache.obs_x, cache.obs_y, cache.obs_u) do xs, ys, _
            vec([Point2f(xs[i], ys[j]) for i in eachindex(xs), j in eachindex(ys)])
        end
        vals_1d = lift(vec, cache.obs_u)
    else
        pts_slices, us_slices = data_tuples
        cache.obs_pts.val = pts_slices[base_idx]
        cache.obs_u.val   = us_slices[base_idx]
        
        pts_2d = cache.obs_pts
        vals_1d = cache.obs_u
    end

    valid_u = filter(isfinite, vals_1d[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
    
    sc = _particle_scatter!(ax, pts_2d, vals_1d, cr_obs, raster, :scatter_2d, plot_idx)
    
    cache.primitives[:scatter_2d] = sc
    cache_dict[label] = cache
    haskey(manager.categories, plot_idx) || create_or_update_colorbar!(plot_layout, sc, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:scatter_3d}, plot_idx::Int)
    
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    is_eul = manager.mode[] == :eulerian

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    
    cache = is_eul ? EulerianPlotCache() : LagrangianPlotCache()

    if is_eul
        xs_slices, ys_slices, zs_slices, us_slices = data_tuples
        cache.obs_x.val = xs_slices[base_idx]
        cache.obs_y.val = ys_slices[base_idx]
        cache.obs_z.val = zs_slices[base_idx]
        cache.obs_u.val = us_slices[base_idx]
        
        pts_3d = lift(cache.obs_x, cache.obs_y, cache.obs_z, cache.obs_u) do xs, ys, zs, _
            vec([Point3f(xs[i], ys[j], zs[k]) for i in eachindex(xs), j in eachindex(ys), k in eachindex(zs)])
        end
        vals_1d = lift(vec, cache.obs_u)
    else
        pts_slices, us_slices = data_tuples
        cache.obs_pts.val = pts_slices[base_idx]
        cache.obs_u.val   = us_slices[base_idx]
        
        pts_3d = cache.obs_pts
        vals_1d = cache.obs_u
    end

    valid_u = filter(isfinite, vals_1d[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
    
    sc = _particle_scatter!(ax, pts_3d, vals_1d, cr_obs, raster, :scatter_3d, plot_idx)
    
    cache.primitives[:scatter_3d] = sc
    cache_dict[label] = cache
    haskey(manager.categories, plot_idx) || create_or_update_colorbar!(plot_layout, sc, cr_obs, frontend_key(label), plot_idx)
end

# The scatter of the 2D and 3D scatter styles: markers in pixels or particle spacings, colours from the colormap or one
# per category (see "Particle pictures" below)
function _particle_scatter!(ax, pts, vals, cr_obs, raster, T::Symbol, plot_idx::Int)
    ui_app = manager.ui[:plot_style]
    ms, space = _particle_marker(ui_app, plot_idx)
    ms, base = _rect_overlap_size(ax, ms, space, ui_app)
    field = _subplot_field(manager.widgets[:u_axis].selection, plot_idx)[]
    sc = if _decide_categories!(T, plot_idx, to_value(vals), field)
        scatter!(ax, pts; color = lift(u -> _category_colors(u, plot_idx), vals), markersize = ms,
                 markerspace = space, marker = ui_app[:markers][1], rasterize = raster)
    else
        scatter!(ax, pts; color = vals, colormap = ui_app[:color_map], colorrange = cr_obs, markersize = ms,
                 markerspace = space, marker = ui_app[:markers][1], rasterize = raster)
    end
    isnothing(base) || (_RECT_SIZES[sc] = base)
    return sc
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:scatter_1d}, plot_idx::Int)
    
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    xs_slices, us_slices = data_tuples
    is_eul = manager.mode[] == :eulerian

    base_idx = get_base_method_index(ui_app, active_methods)
    label = active_methods[base_idx]
    
    cache = is_eul ? EulerianPlotCache() : LagrangianPlotCache()
    if is_eul
        cache.obs_x.val = _unwrap_1tuples(xs_slices[base_idx])
        cache.obs_u.val = _unwrap_1tuples(us_slices[base_idx])
    else
        cache.obs_pts.val = _unwrap_1tuples(xs_slices[base_idx])
        cache.obs_u.val   = _unwrap_1tuples(us_slices[base_idx])
    end

    valid_u = filter(isfinite, cache.obs_u[])
    cr_obs = get_colorrange(ui_app, valid_u)
    raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
    
    obs_coord = is_eul ? cache.obs_x : cache.obs_pts
    sc = scatter!(ax, obs_coord, cache.obs_u; color=cache.obs_u, colormap=ui_app[:color_map], colorrange=cr_obs, markersize=ui_app[:marker_size], marker=ui_app[:markers][1], rasterize=raster) 
    
    cache.primitives[:scatter_1d] = sc
    cache_dict[label] = cache
    create_or_update_colorbar!(plot_layout, sc, cr_obs, frontend_key(label), plot_idx)
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:scatter_colors}, plot_idx::Int)
    
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    xs_slices, us_slices = data_tuples
    is_eul = manager.mode[] == :eulerian

    for (m_idx, label) in enumerate(active_methods)
        cache = is_eul ? EulerianPlotCache() : LagrangianPlotCache()
        if is_eul
            cache.obs_x.val = _unwrap_1tuples(xs_slices[m_idx])
            cache.obs_u.val = _unwrap_1tuples(us_slices[m_idx])
        else
            cache.obs_pts.val = _unwrap_1tuples(xs_slices[m_idx])
            cache.obs_u.val   = _unwrap_1tuples(us_slices[m_idx])
        end

        s_idx = something(_style_index(label), m_idx)   # (the legend's index: counts methods without data too)
        c   = Makie.to_color(ui_app[:colors][mod1(s_idx, end)])
        mrk, ms = _marker_and_size(ui_app, s_idx)   # (`:none`: no marker)
        
        raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false

        obs_coord = is_eul ? cache.obs_x : cache.obs_pts
        s = scatter!(ax, obs_coord, cache.obs_u; color=c, markersize=ms, marker=mrk, rasterize=raster)
        
        
        cache.primitives[:scatter_colors] = s
        cache_dict[label] = cache
        
    end
end

function initialize_base_plot!(plot_layout::GridLayout, ax, active_methods, data_tuples, x_key, y_key, z_key, u_key, title_str, ::Val{:scatter_lines}, plot_idx::Int)
    
    ui_app = manager.ui[:plot_style]
    cache_dict = manager.caches[plot_idx]
    xs_slices, us_slices = data_tuples
    is_eul = manager.mode[] == :eulerian

    for (m_idx, label) in enumerate(active_methods)
        cache = is_eul ? EulerianPlotCache() : LagrangianPlotCache()
        if is_eul
            cache.obs_x.val = _unwrap_1tuples(xs_slices[m_idx])
            cache.obs_u.val = _unwrap_1tuples(us_slices[m_idx])
        else
            # (lines join the particles along the axis, not in storage order: inserted particles are stored last)
            cache.obs_pts.val, cache.obs_u.val = _by_position(_unwrap_1tuples(xs_slices[m_idx]), _unwrap_1tuples(us_slices[m_idx]))
        end
        
        s_idx = something(_style_index(label), m_idx)   # (the legend's index: counts methods without data too)
        c   = Makie.to_color(ui_app[:colors][mod1(s_idx, end)])
        ls  = _method_line_style(ui_app, s_idx)
        lw  = ui_app[:line_width] 
        mrk, ms = _marker_and_size(ui_app, s_idx)   # (`:none`: no marker)
        raster = manager.ui[:export][:rasterization_enabled] ?  manager.ui[:export][:rasterization_quality] : false
        
        obs_coord = is_eul ? cache.obs_x : cache.obs_pts
        sl = scatterlines!(ax, obs_coord, cache.obs_u; color=c, linewidth=lw, linestyle=ls, markersize=ms, marker=mrk, rasterize=raster)
        
        cache.primitives[:scatter_lines] = sl
        cache_dict[label] = cache
        
    end
end

initialize_base_plot!(args...; kwargs...) = @warn "Could not find requested Plotting Style!"

# Particles of a 1D line plot sorted by their position (particle management stores inserted particles last, so the
# storage order isn't the order along the axis)
function _by_position(pts::AbstractVector, u::AbstractVector)
    (length(pts) == length(u) && !isempty(pts) && first(pts) isa Union{Real, StaticVector{1}}) || return pts, u
    p = sortperm(first.(pts))
    issorted(p) && return pts, u
    return pts[p], u[p]
end

# =============================================================================
# TIER 3 DATA INJECTION HELPERS (Perfectly Forked)
# =============================================================================

# Sets an observable's value without notifying; returns whether the value changed.
function _stage!(obs::Observable, new_val)
    changed = !isequal(obs.val, new_val)
    obs.val = new_val
    return changed
end

# Notifies the coordinate observables that changed (e.g. a different grid size when sweeping N, or
# moving particles), then always the data observable last, so every primitive sees consistent inputs.
function _notify_staged!(changed_coords, obs_u::Observable)
    for obs in changed_coords
        notify(obs)
    end
    notify(obs_u)
    return nothing
end

"""
    sync_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{D})

The high-performance data update gateway. 
When a user scrubs a slider (like time), this function bypasses the heavy initialization routines. It takes the freshly sliced `data_tuples`, identifies whether the target is a `LagrangianPlotCache` or an `EulerianPlotCache`, and delegates to the appropriate dimensionality dispatch `Val(D)` to overwrite the underlying Makie Observables in place.
Coordinates are only re-sent when they changed; the data observable is always notified.
"""
function sync_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{D}) where D
    first_cache = isempty(cache_dict) ? nothing : first(values(cache_dict))
    
    if first_cache isa LagrangianPlotCache
        pts_slices, us_slices = data_tuples
        for (m_idx, label) in enumerate(active_methods)
            haskey(cache_dict, label) || continue
            cache = cache_dict[label]
            changed = Observable[]
            pts, u = _unwrap_1tuples(pts_slices[m_idx]), _unwrap_1tuples(us_slices[m_idx])
            haskey(cache.primitives, :scatter_lines) && ((pts, u) = _by_position(pts, u))
            _stage!(cache.obs_pts, pts) && push!(changed, cache.obs_pts)
            cache.obs_u.val = u
            _notify_staged!(changed, cache.obs_u)
        end        
    elseif first_cache isa EulerianPlotCache
        _sync_eulerian_data_to_cache!(cache_dict, active_methods, data_tuples, Val(D))
    end
end

"""
    _sync_eulerian_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{1})

Mutates 1-dimensional Eulerian `Observable`s in place. Unwraps tuples and pushes new X/U arrays directly to the GPU.
"""
function _sync_eulerian_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{1})
    xs_slices, us_slices = data_tuples
    for (m_idx, label) in enumerate(active_methods)
        haskey(cache_dict, label) || continue
        cache = cache_dict[label]
        changed = Observable[]
        _stage!(cache.obs_x, _unwrap_1tuples(xs_slices[m_idx])) && push!(changed, cache.obs_x)
        cache.obs_u.val = _unwrap_1tuples(us_slices[m_idx])
        _notify_staged!(changed, cache.obs_u)
    end
end

"""
    _sync_eulerian_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{2})

Mutates 2-dimensional Eulerian `Observable`s. Intelligently checks the primitive type stored in the cache; if the plot is utilizing the `NaN` separator trick (`:lines_2d`), it recompiles the flat 1D grid before notifying the observers.
"""
function _sync_eulerian_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{2})
    
    xs_slices, ys_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]
    for (m_idx, label) in enumerate(active_methods)
        haskey(cache_dict, label) || continue
        cache = cache_dict[label]
        
        if haskey(cache.primitives, :lines_2d)
            dir = get(ui_app, :line_direction, :horizontal) 
            X, Y, U = build_2d_lines_grid(xs_slices[m_idx], ys_slices[m_idx], us_slices[m_idx], dir)
        else
            X, Y, U = xs_slices[m_idx], ys_slices[m_idx], us_slices[m_idx]
        end
        changed = Observable[]
        _stage!(cache.obs_x, X) && push!(changed, cache.obs_x)
        _stage!(cache.obs_y, Y) && push!(changed, cache.obs_y)
        cache.obs_u.val = U
        _notify_staged!(changed, cache.obs_u)
    end
end

"""
    _sync_eulerian_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{3})

Mutates 3-dimensional Eulerian `Observable`s. Handles both dense volume grids and sparse `NaN`-separated line projections (`:lines_3d`) based on the cached primitive type.
"""
function _sync_eulerian_data_to_cache!(cache_dict, active_methods, data_tuples, ::Val{3})
    
    xs_slices, ys_slices, zs_slices, us_slices = data_tuples
    ui_app = manager.ui[:plot_style]

    for (m_idx, label) in enumerate(active_methods)
        haskey(cache_dict, label) || continue
        cache = cache_dict[label]
        
        if haskey(cache.primitives, :lines_3d)
            dir = get(ui_app, :line_direction, :horizontal) 
            X, Y, Z, U = build_3d_lines_grid(xs_slices[m_idx], ys_slices[m_idx], zs_slices[m_idx], us_slices[m_idx], dir)
        elseif haskey(cache.primitives, :scatter_3d)
            X, Y, Z, U = xs_slices[m_idx], ys_slices[m_idx], zs_slices[m_idx], us_slices[m_idx]
        else
            # Volume-like primitives take the extent of each axis.
            X, Y, Z, U = extrema(xs_slices[m_idx]), extrema(ys_slices[m_idx]), extrema(zs_slices[m_idx]), us_slices[m_idx]
        end
        changed = Observable[]
        _stage!(cache.obs_x, X) && push!(changed, cache.obs_x)
        _stage!(cache.obs_y, Y) && push!(changed, cache.obs_y)
        _stage!(cache.obs_z, Z) && push!(changed, cache.obs_z)
        cache.obs_u.val = U
        _notify_staged!(changed, cache.obs_u)
    end
end

# =============================================================================
# PARTICLE PICTURES: MARKERS IN SPACINGS, CATEGORICAL COLOURS, CLIP
# =============================================================================
# Options of `plot_style` for the 2D and 3D scatter styles (`PARTICLE_PICTURE_STYLES`):
# - `marker_unit = :spacing` draws `marker_size` in units of the particle spacing of the drawn particles (the median
#   nearest-neighbour distance of the particles drawn, `_nn_spacing`; the node distance of a grid; `domain.spacing` when
#   neither can be measured) in data space, so the picture is the same at every export size (size 1: the marker's drawn
#   extent is one spacing; squares overlap their neighbours by `RECT_OVERLAP` so they tile without seams, and the axis
#   limits of a 2D axis include the half marker at the border); `:px` (default) in pixels.
# - `categorical = true` gives each distinct value of the shown field one colour of the colormap and a legend entry
#   (named by `set_value_label!(field, value => name)`) in place of the colorbar; at most `MAX_CATEGORIES` values.
# - `clip_axis`/`clip_value`/`clip_side`/`clip_thickness` (`studio_clip!`): the 3D particles drawn are those on one
#   side of a plane (or within a slab) normal to a dimension; the axis box keeps the extent of all particles.

const PARTICLE_PICTURE_STYLES = (:scatter_2d, :scatter_surface, :scatter_3d)
"""
    MAX_CATEGORIES

The most distinct values the categorical colours of the particle styles (`studio_option!(:plot_style, :categorical,
true)`) draw; a field with more is drawn with the colormap and the colorbar.
"""
const MAX_CATEGORIES = 20
# The `plot_style` options of the particle pictures (a look written before them gets their defaults when loaded)
const _PARTICLE_PICTURE_KEYS = (:marker_unit, :categorical, :clip_axis, :clip_value, :clip_side, :clip_thickness)

_marker_in_spacings(ui_app) = get(ui_app, :marker_unit, :px) === :spacing

# The spacing of the run drawn for `methods` at the slider values `vals` (`NaN` without one): the geometric mean of the
# spacings of its spatial dimensions (all equal for particles)
function _drawn_spacing(data, methods, vals)
    d = _drawn_dataset(data, methods, vals)
    isnothing(d) && return NaN
    dom = d.domain
    sp = Float64[dom.spacing[k] for k in eachindex(dom.dim_keys) if dom.dim_keys[k] !== dom.time_dim]
    (isempty(sp) || !all(h -> isfinite(h) && h > 0, sp)) && return NaN
    return exp(sum(log, sp) / length(sp))
end

# Records the spacing of the particles drawn in subplot `i` (the base method's, as drawn by the particle styles): the
# median nearest-neighbour distance of the particles of `data_tuples` (the drawn step, before the clip) for particle
# data, else (a grid, or fewer than two distinct particles) the spacing of the run (`_drawn_spacing`). PDEStudioCore's
# `domain.spacing` of particles is `(V/N)^(1/DS)` with `V` the box of the positions: an n × n lattice spans (n-1)·h, so
# it is a fence-post short (2.5 % for n = 40), and a cloud that doesn't fill its box gets a spacing that is far off.
function _record_spacing!(i, data, methods, vals, data_tuples = nothing)
    isempty(methods) && return nothing
    b = get_base_method_index(manager.ui[:plot_style], methods)
    h = NaN
    # (measured only for markers in spacings: a cell list over every particle at each slider step)
    if _marker_in_spacings(manager.ui[:plot_style]) && manager.mode[] === :lagrangian && !isnothing(data_tuples) &&
       !isempty(data_tuples) && b <= length(data_tuples[1])
        pts = data_tuples[1][b]
        pts isa AbstractVector && !isempty(pts) && first(pts) isa Union{Point, Tuple, StaticVector} && (h = _nn_spacing(pts))
    end
    isfinite(h) || (h = _drawn_spacing(data, Symbol[methods[b]], vals))
    manager.marker_spacing[i] = h
    return nothing
end

const _NO_PARTICLES = Int[]
# The most particles whose nearest neighbour `_nn_spacing` looks up (evenly spread over the cloud; all of them in smaller ones)
const _NN_SAMPLES = 4096

# The median distance of a particle of `pts` to its nearest neighbour (particles at the same place don't count), from a
# cell list: exact for a lattice, independent of the box the particles fill. `NaN` with fewer than two distinct particles.
function _nn_spacing(pts)
    D = length(first(pts))
    P = NTuple{D, Float64}[ntuple(d -> Float64(p[d]), D) for p in pts if all(isfinite, p)]
    return length(P) < 2 ? NaN : _nn_spacing(P)
end
function _nn_spacing(P::Vector{NTuple{D, Float64}}) where D
    n = length(P)
    lo = ntuple(d -> minimum(p[d] for p in P), D)
    ext = ntuple(d -> maximum(p[d] for p in P) - lo[d], D)
    on = [d for d in 1:D if ext[d] > 0]
    isempty(on) && return NaN
    tol = 1e-9 * maximum(ext)                                  # (closer than this: the same place)
    c = max((prod(ext[d] for d in on) / n)^(1 / length(on)), tol)   # (the cell: about one spacing of an even cloud)
    cell(p) = ntuple(d -> ext[d] > 0 ? floor(Int, (p[d] - lo[d]) / c) : 0, D)
    grid = Dict{NTuple{D, Int}, Vector{Int}}()
    for (k, p) in enumerate(P)
        push!(get!(() -> Int[], grid, cell(p)), k)
    end
    ncell = ntuple(d -> ext[d] > 0 ? floor(Int, ext[d] / c) + 1 : 1, D)
    rmax = maximum(ncell)
    dists = Float64[]
    for k in 1:max(1, n ÷ _NN_SAMPLES):n
        p, ck, best = P[k], cell(P[k]), Inf
        for r in 1:rmax
            # (the cells of Chebyshev distance r from the particle's cell; a particle beyond them is at least r·c away)
            for off in Iterators.product(ntuple(d -> ext[d] > 0 ? (-r:r) : (0:0), D)...)
                maximum(abs, off) == r || r == 1 || continue
                for j in get(grid, ck .+ off, _NO_PARTICLES)
                    j == k && continue
                    q = P[j]
                    dd = sqrt(sum(ntuple(d -> (p[d] - q[d])^2, D)))
                    dd > tol && dd < best && (best = dd)
                end
            end
            best <= r * c && break
        end
        isfinite(best) && push!(dists, best)
    end
    isempty(dists) && return NaN
    sort!(dists)
    m = length(dists)
    return isodd(m) ? dists[(m + 1) ÷ 2] : (dists[m ÷ 2] + dists[m ÷ 2 + 1]) / 2
end

# The extent of `marker` drawn at `markersize = 1`: the larger side of its own bounding box (Makie draws `:circle` with a
# diameter of 0.705, `:rect` with a side of 0.63); 1 for a marker without one (a character, an image)
function _marker_extent(marker)
    w = try
        maximum(Makie.widths(Makie.bbox(Makie.to_spritemarker(marker))))
    catch
        1.0
    end
    return (isfinite(w) && w > 0) ? Float64(w) : 1.0
end

"""
    RECT_OVERLAP

How much larger than `marker_size` spacings the `:rect` markers of the particle styles are drawn when
`marker_unit = :spacing`: by this fraction of the side, plus `RECT_OVERLAP_PX` figure units (1/96 inch, a pixel at
96 dpi) on the axes of 2D plots. Squares that only touch show thin seams, because the renderer smooths both edges of a
shared pixel (in PNG and in PDF viewers); with the overlap, squares of size 1 tile a lattice without seams, and the
colour boundaries move by a few hundredths of a spacing. Colours with transparency show the overlap as darker lines.
"""
const RECT_OVERLAP = 0.03
"""
    RECT_OVERLAP_PX

The part of the overlap of `:rect` markers in particle spacings (`RECT_OVERLAP`) that is fixed on the page: half a
figure unit (1/192 inch; at the default 300 dpi of the exports 1.6 pixels, enough to close the seams between squares
of a few pixels).
"""
const RECT_OVERLAP_PX = 0.5

# The drawn extent of the particle markers of subplot `i` in data units (`NaN` in pixels or without a spacing): the
# marker size in spacings times the spacing, plus the overlap of squares
function _drawn_marker_extent(ui_app, i::Int)
    _marker_in_spacings(ui_app) || return NaN
    h = get(manager.marker_spacing, i, NaN)
    isfinite(h) || return NaN
    return Float64(ui_app[:marker_size]) * h * (ui_app[:markers][1] === :rect ? 1 + RECT_OVERLAP : 1.0)
end

# Marker size and `markerspace` of the particle styles in subplot `i`; in spacings a size of 1 is a marker whose drawn
# extent is one spacing (a circle of one spacing in diameter, squares that tile the lattice: `RECT_OVERLAP`)
function _particle_marker(ui_app, i::Int)
    ms = Float32(ui_app[:marker_size])
    _marker_in_spacings(ui_app) || return ms, :pixel
    e = _drawn_marker_extent(ui_app, i)
    isfinite(e) || (e = ms * (ui_app[:markers][1] === :rect ? 1 + RECT_OVERLAP : 1.0))
    return Float32(e / _marker_extent(ui_app[:markers][1])), :data
end

# The marker size `ms` of a particle style drawn on `ax`: `:rect` in data space on a 2D axis also overlaps its neighbours
# by `RECT_OVERLAP_PX` figure units, an observable of the axis's limits and size (the same marker on the window and on an
# export of another size), and the observable of the size in data units (`nothing` for other markers), which
# `_particle_scatter!` keeps in `_RECT_SIZES` for `_set_particle_markersize!`.
const _RECT_SIZES = WeakKeyDict{Any, Observable{Float32}}()
function _rect_overlap_size(ax, ms, space, ui_app)
    (space === :data && ax isa Axis && ui_app[:markers][1] === :rect) || return ms, nothing
    base = Observable{Float32}(ms)
    ext = Float32(_marker_extent(:rect))
    size = lift(base, ax.scene.viewport, ax.finallimits) do m, vp, lims
        w, v = Makie.widths(lims), Makie.widths(vp)
        o(k) = (v[k] > 0 && isfinite(w[k])) ? Float32(RECT_OVERLAP_PX * abs(w[k]) / v[k]) / ext : 0.0f0
        Vec2f(m + o(1), m + o(2))
    end
    return size, base
end

# Sets the marker size of the particle scatter `prim` of subplot `i` (the look step)
function _set_particle_markersize!(prim, ui_app, i::Int)
    ms = first(_particle_marker(ui_app, i))
    base = get(_RECT_SIZES, prim, nothing)
    isnothing(base) ? (prim.markersize[] = ms) : (base[] = ms)
    return nothing
end

# The axis data of a 2D particle picture widened by half the drawn marker at both ends (markers in spacings: the
# squares at the border are drawn whole); `slices` unchanged otherwise
function _with_marker_margin(slices, T::Symbol, i::Int, ui_axis)
    T === :scatter_2d || return slices
    r = _drawn_marker_extent(manager.ui[:plot_style], i) / 2
    (isfinite(r) && r > 0 && _axis_kind(ui_axis) === :linear) || return slices
    lo, hi = _safe_extrema(slices)
    (isfinite(lo) && isfinite(hi)) || return slices
    return vcat(Any[s for s in slices], Any[[lo - r, hi + r]])
end

# --- categorical colours ---

_categories_of(vals) = sort!(unique!(Float64[v for v in vals if v isa Real && isfinite(v)]))

# `n` colours of the colormap `cmap`: the first `n` of a short (categorical) colour list such as `:Set1_9` or `:tab10`,
# otherwise `n` evenly spaced along it
function _category_palette(cmap, n::Int)
    n <= 0 && return RGBAf[]
    cs = RGBAf.(Makie.to_colormap(cmap))
    n <= length(cs) <= 32 && return cs[1:n]
    return n == 1 ? cs[1:1] : RGBAf.(Makie.resample_cmap(cmap, n))
end

# The colour of each value of `u` in subplot `i` (its category's colour; grey for a value outside the categories, none
# for a value that isn't finite)
function _category_colors(u, i::Int)
    levels = get(manager.categories, i, Float64[])
    pal = _category_palette(manager.ui[:plot_style][:color_map], length(levels))
    grey, none = RGBAf(0.6, 0.6, 0.6, 1.0), RGBAf(0, 0, 0, 0)
    return RGBAf[(v isa Real && isfinite(v)) ? (k = searchsortedfirst(levels, v); k <= length(levels) && levels[k] == v ? pal[k] : grey) : none
                 for v in vec(u)]
end

# The legend text of the value `v` of `field`: its name (`set_value_label!(field, v => name)`), else the number
function _category_label(field, v::Real)
    name = _value_label(field, v)
    isnothing(name) || return name
    return isinteger(v) && abs(v) < 1e15 ? string(Int(v)) : string(round(v; sigdigits = 4))
end

# Whether subplot `i` is drawn with categorical colours: decides it for the style `T` and the values `vals` drawn at
# the plot step (more than `MAX_CATEGORIES` values are refused: the colormap is used and the status line says why)
function _decide_categories!(T::Symbol, i::Int, vals, field)
    delete!(manager.categories, i)
    (T in PARTICLE_PICTURE_STYLES && get(manager.ui[:plot_style], :categorical, false) === true) || return false
    levels = _categories_of(vals)
    if length(levels) > MAX_CATEGORIES
        manager.category_refusal = "categorical colours draw at most $MAX_CATEGORIES values; $(frontend_key(field)) " *
                                   "has $(length(levels)) here, so it is drawn with the colormap"
        _status!("Categorical colours refused: $(manager.category_refusal).", :error)
        return false
    end
    manager.categories[i] = levels
    return true
end

function _clear_category_legends!()
    for leg in manager.category_legends
        try
            delete!(leg)
        catch
        end
    end
    empty!(manager.category_legends)
    return nothing
end

# Updates the categories of the subplots drawn categorically to the values shown now (one set for all subplots when
# they share one colorbar place) and recolours their particles; values beyond `MAX_CATEGORIES` keep the last ones.
function _update_categories!(num_plots::Int)
    isempty(manager.categories) && return nothing
    cb_list = get(manager.layout_dict[], :Colorbars, Any[])
    shared = length(cb_list) == 1
    shown(i) = _categories_of(reduce(vcat, (vec(c.obs_u[]) for c in values(get(manager.caches, i, Dict{Symbol, Any}())));
                                     init = Float64[]))
    per_plot = Dict(i => shown(i) for i in keys(manager.categories) if i <= num_plots)
    all_levels = sort!(unique!(reduce(vcat, values(per_plot); init = Float64[])))
    for (i, levels) in per_plot
        new = shared ? all_levels : levels
        if length(new) <= MAX_CATEGORIES
            manager.categories[i] = new
        else
            _status!("Categorical colours: $(length(new)) values shown, at most $MAX_CATEGORIES; " *
                     "the values not in the legend are grey.", :error)
        end
        for c in values(get(manager.caches, i, Dict{Symbol, Any}())), (k, prim) in c.primitives
            k in PARTICLE_PICTURE_STYLES && (prim.color[] = _category_colors(c.obs_u[], i))
        end
    end
    return nothing
end

# The legend of the categories of subplot `i` in the place of its colorbar (`field` names the values)
function _draw_category_legend!(plot_layout::GridLayout, i::Int, field)
    levels = get(manager.categories, i, nothing)
    isnothing(levels) && return nothing
    cb_list = get(manager.layout_dict[], :Colorbars, Any[])
    isempty(cb_list) && return nothing
    shared = length(cb_list) == 1
    shared && i != minimum(keys(manager.categories)) && return nothing   # (one legend for all)
    for c in copy(plot_layout.content)   # (the colorbar of this place)
        pos = cb_list[shared ? 1 : i]
        c.content isa Makie.Colorbar && c.span.rows == _span(pos[1]) && c.span.cols == _span(pos[2]) && delete!(c.content)
    end
    ui_stl, ui_lbl, ui_gen = manager.ui[:plot_style], manager.ui[:labels], manager.ui[:axis_general]
    pal = _category_palette(ui_stl[:color_map], length(levels))
    mrk = first(ui_stl[:markers])
    _no_marker(mrk) && (mrk = :circle)
    elems = [Makie.MarkerElement(color = pal[k], marker = mrk, markersize = Float32(ui_gen[:ticklabel_size])) for k in eachindex(levels)]
    labels = String[_category_label(field, v) for v in levels]
    title = ui_lbl[:colorbar_label] == "default" ? _composed_math_label(frontend_key(field)) : _math_label(ui_lbl[:colorbar_label])
    try
        leg = Legend(plot_layout[(shared ? cb_list[1] : cb_list[i])...], elems, Any[_composed_math_label(l) for l in labels], title;
                     labelsize = ui_gen[:ticklabel_size], titlesize = ui_gen[:label_size], framevisible = false,
                     tellheight = false, tellwidth = true, valign = :center, nbanks = length(levels) > 10 ? 2 : 1)
        push!(manager.category_legends, leg)
    catch e
        @error "Failed to create the legend of the categories." exception = (e, catch_backtrace())
    end
    return nothing
end
_span(x::Integer) = x:x
_span(x) = x

"""
    studio_categories(plot = 1) -> Vector{Pair{Float64, String}}

The categories subplot `plot` draws with categorical colours (`studio_option!(:plot_style, :categorical, true)`):
each value of the shown field and its legend text, in legend order; empty when the subplot uses the colormap.
"""
function studio_categories(plot::Integer = 1)
    levels = get(manager.categories, plot, Float64[])
    isempty(levels) && return Pair{Float64, String}[]
    field = _subplot_field(manager.widgets[:u_axis].selection, plot)[]
    return Pair{Float64, String}[v => _category_label(field, v) for v in levels]
end

# --- clip of the 3D particles ---

_clip_on(ui_app) = get(ui_app, :clip_axis, :none) !== :none

# The particles of the 3D particle style `T` that the clip keeps, and the extent of all of them (`nothing`: no clip)
function _apply_clip(T::Symbol, data_tuples, data, methods, vals)
    ui = manager.ui[:plot_style]
    (T === :scatter_3d && manager.mode[] === :lagrangian && _clip_on(ui)) || return data_tuples, nothing
    d = _drawn_dataset(data, methods, vals)
    isnothing(d) && return data_tuples, nothing
    axis = ui[:clip_axis]
    spatial = Symbol[k for k in d.domain.dim_keys if k !== d.domain.time_dim]
    k = findfirst(isequal(axis), spatial)
    if isnothing(k) || k > 3
        _status!("Clip: :$axis is not a dimension of the particles ($(join(repr.(spatial), ", "))); nothing clipped.", :error)
        return data_tuples, nothing
    end
    v, th = Float64(ui[:clip_value]), Float64(ui[:clip_thickness])
    above = ui[:clip_side] === :above
    keep(p) = th > 0 ? abs(p[k] - v) <= th / 2 : above ? p[k] >= v : p[k] <= v
    pts_col, u_col = data_tuples
    lo, hi = fill(Inf, 3), fill(-Inf, 3)
    for pts in pts_col, p in pts, j in 1:min(3, length(p))
        isfinite(p[j]) && (lo[j] = min(lo[j], p[j]); hi[j] = max(hi[j], p[j]))
    end
    box = Tuple((isfinite(lo[j]) && lo[j] < hi[j]) ? (lo[j], hi[j]) : nothing for j in 1:3)
    masks = [Bool[keep(p) for p in pts] for pts in pts_col]
    return (Any[pts[m] for (pts, m) in zip(pts_col, masks)], Any[u[m] for (u, m) in zip(u_col, masks)]), box
end

# Holds the box of a 3D axis at the extent of all particles while a clip is on (the clip is a view filter, not a zoom);
# gives it back to the automatic limits when the clip is off
function _keep_clip_box!(ax, box)
    ax isa Axis3 || return nothing
    if isnothing(box)
        if get(manager.clip_boxed, ax, false)
            delete!(manager.clip_boxed, ax)
            ax.limits[] = (nothing, nothing, nothing)
        end
    else
        ax.limits[] = box
        manager.clip_boxed[ax] = true
    end
    return nothing
end
