# ==============================================================================
# --- PUBLICATION FIGURES: DIGESTS, VERIFICATION AND BATCHES (phase 4) ---
# ==============================================================================
# `render_figure(...; digests = true)` records the SHA-256 of every input file of a render in its report: the
# manifest, the panel CSVs, their blueprint files and the run files the panels actually resolved in the store (each
# file hashed once, also when several panels use it). These are FILE-CHANGE fingerprints, not fingerprints of the
# plotted values: any byte counts (a CSV exported again has a new time stamp row; a run file grows when PDEStudioCore
# caches a conversion in it although its values stay the same). Paths are recorded relative to the manifest's folder
# or to the store's `data/` folder, so a moved tree verifies by content. `verify_figure` checks a manifest against such
# a report without drawing anything; `render_figure(...; verify = report)` does that first and fails on drift; a file
# that changes while a render runs fails it. `render_figures` renders several manifests one after the other.
# Plan: plans/2026-12-25-review-publication-plan.md (§1, §3, phase 4) in the PDEStudioDev project folder.

const _REPORT_VERSION = 2   # (1: no `report_version` key and no digests; 2: `digests`, `report_version`)
const _DIGEST_NOTE = "file-change fingerprints: the SHA-256 of each input file's bytes, not of the plotted values. " *
    "Any byte changes a digest: a panel CSV exported again has a new time stamp row, and a run file grows when " *
    "PDEStudioCore caches a conversion in it (its enable_cache!) although its values are unchanged. Paths are " *
    "relative to the manifest's folder (base = \"manifest\") or to the store's data folder (base = \"store\")."

# A test seam: called with the panel id after each panel is drawn (`nothing`: not called)
const _FIGURE_PANEL_HOOK = Ref{Any}(nothing)

# The SHA-256 (hex) and size of a file, or `nothing` if it doesn't exist
_fingerprint(file::AbstractString) = isfile(file) ? (bytes2hex(open(SHA.sha256, file)), Int(filesize(file))) : nothing
# ... read once per render (`cache`: file => fingerprint)
_fingerprint!(cache::AbstractDict, file::AbstractString) = get!(() -> _fingerprint(file), cache, file)
_fp_text(fp) = isnothing(fp) ? "missing" : "sha256 $(fp[1]) ($(fp[2]) bytes)"

# The input files of a render, in the order they were met: role ("manifest", "csv", "blueprint", "run"), the path
# relative to its base (the manifest's folder, or the store's data folder for run files) and the panels using it
mutable struct _Tracked
    role::String
    base::String
    path::String
    file::String
    panels::Vector{String}
end
struct _FileTrack
    dir::String                       # (the manifest's folder)
    data::String                      # (the store's data folder)
    order::Vector{_Tracked}
    byfile::Dict{String, _Tracked}
end
_FileTrack(dir, data) = _FileTrack(dir, data, _Tracked[], Dict{String, _Tracked}())

function _track!(t::_FileTrack, role::String, file::AbstractString, panel)
    file = normpath(abspath(file))
    x = get(t.byfile, file, nothing)
    if isnothing(x)
        base = role == "run" ? "store" : "manifest"
        x = _Tracked(role, base, relpath(file, base == "store" ? t.data : t.dir), file, String[])
        push!(t.order, x)
        t.byfile[file] = x
    end
    isnothing(panel) || panel in x.panels || push!(x.panels, panel)
    return x
end

# The files of a panel CSV's blueprint folder (its blueprint.csv, sources and extra files), or none
function _blueprint_files(csv::AbstractString)
    bp = try
        parsed, raw = _read_csv(csv)
        _blueprint(parsed, raw, csv)
    catch e
        e isa InterruptException && rethrow()
        nothing   # (the panel's load reports the problem)
    end
    (isnothing(bp) || isempty(bp.dir)) && return String[]
    return unique(String[joinpath(bp.dir, _BLUEPRINT_FILE); bp.sources; bp.extras])
end

# The time stamps and sizes of the run files in the store at the start of a render
function _store_stats(data::AbstractString)
    out = Dict{String, Tuple{Float64, Int}}()
    isdir(data) || return out
    for f in readdir(data; join = true)
        isfile(f) && (out[normpath(f)] = (mtime(f), Int(filesize(f))))
    end
    return out
end

# The digests of a drawn panel's files into its report entry; its run files are read here (after its load and draw),
# and one whose time stamp or size changed since the render started is noted in `changed_while`
function _panel_digests!(entry, p::_FigurePanel, track::_FileTrack, cache, stats0, changed_while)
    entry["csv_sha256"] = something(_fingerprint!(cache, normpath(p.csv)), ("",))[1]
    bpf = [x.path for x in track.order if x.role == "blueprint" && p.id in x.panels]
    haskey(entry, "blueprint") && (entry["blueprint"]["files"] = bpf)
    for rf in entry["run_files"]
        x = _track!(track, "run", joinpath(track.data, rf["name"]), p.id)
        fp = _fingerprint!(cache, x.file)
        rf["sha256"] = isnothing(fp) ? "" : fp[1]
        st = isfile(x.file) ? (mtime(x.file), Int(filesize(x.file))) : nothing
        get(stats0, x.file, nothing) == st || x.file in changed_while || push!(changed_while, x.file)
    end
    return entry
end

# The report's `[digests]` table: the files of the render, each once
function _digest_report(track::_FileTrack, cache, store::AbstractString)
    files = map(track.order) do x
        fp = cache[x.file]
        Dict{String, Any}("role" => x.role, "base" => x.base, "path" => x.path, "panels" => x.panels,
                          "sha256" => isnothing(fp) ? "" : fp[1], "bytes" => isnothing(fp) ? -1 : fp[2])
    end
    return Dict{String, Any}("algorithm" => "sha256", "note" => _DIGEST_NOTE, "manifest_folder" => track.dir,
                             "store" => store, "file" => files)
end

# After drawing: every input file read again; one that changed during the render fails it (nothing is written). A
# verified render also checks its report once more (the files now are the files drawn).
function _check_unchanged(spec, track::_FileTrack, cache, changed_while, vreport, store)
    after = Dict{String, Any}(x.file => _fingerprint(x.file) for x in track.order)
    lines = String[]
    for x in track.order
        if after[x.file] != cache[x.file]
            push!(lines, "$(x.role) $(x.path) ($(x.file)): before drawing $(_fp_text(cache[x.file])), after drawing " *
                         _fp_text(after[x.file]))
        elseif x.file in changed_while
            push!(lines, "$(x.role) $(x.path) ($(x.file)): its time stamp or size changed after the render started " *
                         "(now $(_fp_text(after[x.file])))")
        end
    end
    isempty(lines) ||
        error("figure $(basename(spec.path)): input files changed during the render (nothing was written):\n  - " *
              join(lines, "\n  - ") * "\n  repair: render again when nothing writes into the figure's folder or the " *
              "store (a solver, a sync, an export), or render a copy of them")
    if !isnothing(vreport)
        v = _verify(spec.path, vreport, store, f -> haskey(after, f) ? after[f] : _fingerprint(f))
        v.ok || error(_verification_text(v; rendering = true))
    end
    return nothing
end

# --- verification ---------------------------------------------------------------------------------------------

"""
    FigureVerification

The result of [`verify_figure`](@ref): `ok` (no drift), `manifest`, `report` and `store` (the files and the store
checked), `files` (how many files the report fingerprints), `drift` (one named tuple per file that differs: `role`,
`path` as recorded, `file` as resolved now, `expected` and `observed` fingerprints) and `notes` (differences that
are information only: a moved tree, another store, other package versions). Printing it gives the readable listing.
"""
struct FigureVerification
    ok::Bool
    manifest::String
    report::String
    store::String
    files::Int
    drift::Vector{NamedTuple{(:role, :path, :file, :expected, :observed), NTuple{5, String}}}
    notes::Vector{String}
end

function _verification_text(v::FigureVerification; rendering::Bool = false)
    io = IOBuffer()
    if v.ok
        print(io, "figure $(basename(v.manifest)) matches its render report $(v.report): $(v.files) files unchanged")
    else
        print(io, "figure $(basename(v.manifest)) differs from its render report $(v.report) in $(length(v.drift)) " *
                  "of $(v.files) files" * (rendering ? " (nothing was drawn or written)" : "") * ":")
        for d in v.drift
            print(io, "\n  - $(d.role) $(d.path) ($(d.file)):\n      expected $(d.expected)\n      observed $(d.observed)")
        end
        print(io, "\n  repair: if the changes are intended, render again with `digests = true` (without `verify`); " *
                  "its report replaces the old one once the render succeeded. Otherwise restore the files listed.")
    end
    foreach(n -> print(io, "\n  note: ", n), v.notes)
    return String(take!(io))
end
Base.show(io::IO, ::MIME"text/plain", v::FigureVerification) = print(io, _verification_text(v))

# Checks the files a report fingerprints, resolved for the manifest `manifest` and the store `store` (`fp`: file ->
# fingerprint); nothing is drawn or written
function _verify(manifest::AbstractString, rfile::AbstractString, store::AbstractString, fp)
    isfile(rfile) || throw(ArgumentError("render report $(repr(rfile)) not found: render the figure with " *
                                         "`digests = true` first"))
    rep = try
        TOML.parsefile(rfile)
    catch e
        e isa InterruptException && rethrow()
        throw(ArgumentError("render report $(repr(rfile)) is not readable: " * _short(sprint(showerror, e), 200)))
    end
    r = get(rep, "render", Dict{String, Any}())
    version = get(r, "report_version", 1)
    (version isa Integer && 1 <= version <= _REPORT_VERSION) ||
        throw(ArgumentError("render report $(basename(rfile)) has report_version = $(repr(version)); this PDEStudio " *
                            "reads versions 1 to $_REPORT_VERSION (render it again with this version)"))
    d = get(rep, "digests", nothing)
    (d isa AbstractDict && get(d, "algorithm", "") == "sha256" && get(d, "file", nothing) isa AbstractVector) ||
        throw(ArgumentError("render report $(basename(rfile)) has no digests (rendered without `digests = true`): " *
                            "there is nothing to verify against; render the figure with `digests = true` first"))
    manifest, store = normpath(abspath(manifest)), normpath(abspath(store))
    dir, data = dirname(manifest), joinpath(store, "data")
    drift = NamedTuple{(:role, :path, :file, :expected, :observed), NTuple{5, String}}[]
    notes = String[]
    for f in d["file"]
        role, path = string(get(f, "role", "")), string(get(f, "path", ""))
        # (the manifest is the one verified, whatever it was called)
        file = role == "manifest" ? manifest : normpath(joinpath(get(f, "base", "") == "store" ? data : dir, path))
        expected = (string(get(f, "sha256", "")), Int(get(f, "bytes", -1)))
        observed = fp(file)
        observed == expected && continue
        push!(drift, (role = role, path = path, file = file, expected = _fp_text(expected), observed = _fp_text(observed)))
    end
    any(f -> get(f, "role", "") == "manifest", d["file"]) ||
        push!(drift, (role = "manifest", path = basename(manifest), file = manifest, expected = "a manifest entry in the report",
                      observed = "none"))
    was = string(get(d, "manifest_folder", dir))
    normpath(was) == dir || push!(notes, "the figure was rendered in $was, now it is in $dir: files compared by content " *
                                         "(paths relative to the manifest)")
    was = string(get(d, "store", store))
    normpath(was) == store || push!(notes, "the report's render used the store $was, this check $store: run files " *
                                           "compared by content")
    loaded, now = get(r, "loaded", Dict{String, Any}()), _loaded_versions()
    for name in sort!(collect(keys(now)))
        info = now[name]
        old = get(loaded, name, nothing)
        oldv = old isa AbstractDict ? get(old, "version", "?") : old
        newv = info isa AbstractDict ? info["version"] : info
        isnothing(oldv) || string(oldv) == string(newv) ||
            push!(notes, "$name $oldv drew the report's render, $newv is loaded now (information: digests check the " *
                         "files, not the code that draws them)")
    end
    return FigureVerification(isempty(drift), manifest, normpath(abspath(rfile)), store, length(d["file"]), drift, notes)
end

"""
    verify_figure(path; report = <path without .figure.toml>.render.toml, save_path = get_save_path())
        -> FigureVerification

Checks the figure manifest `path` against the render report of an earlier `render_figure(...; digests = true)`
**without rendering**: the manifest, the panel CSVs, their blueprint files and the run files the report lists are
read again and their SHA-256 digests and sizes compared with the recorded ones. Paths are resolved as recorded,
relative to the manifest's folder (CSVs, blueprints) and to the store `save_path` (`data/` with the run files), so a
moved tree is compared by content. Nothing is drawn or written, and an open studio is left alone.

Returns a [`FigureVerification`](@ref): `ok` is `true` if every file matches; otherwise `drift` lists each file with
its expected and observed fingerprint (`missing` for a file that is gone), and printing the result gives a readable
listing. Differences that don't decide (another folder or store, other package versions) are listed as `notes`.
A report without digests, of an unknown report version or that can't be read is an `ArgumentError`.

The digests are file-change fingerprints: a CSV exported again with the same settings differs (its time stamp row),
and a run file into which PDEStudioCore cached a conversion differs although its values are the same.

```julia
v = verify_figure("paper/fig3.figure.toml"; save_path = "/data/runs")
v.ok || print(v)
```
"""
function verify_figure(path::AbstractString; report::Union{Nothing, AbstractString} = nothing,
                       save_path::AbstractString = get_save_path())
    file = abspath(path)
    endswith(file, _FIGURE_SUFFIX) ||
        throw(ArgumentError("$(repr(path)): a figure manifest is a TOML file named <name>$(_FIGURE_SUFFIX)"))
    isfile(file) || throw(ArgumentError("figure manifest $(repr(path)) not found"))
    rfile = isnothing(report) ? _figure_base(file, nothing) * ".render.toml" : abspath(report)
    return _verify(file, rfile, abspath(save_path), _fingerprint)
end

# --- batches --------------------------------------------------------------------------------------------------

# The output base of a manifest (`out`: given, or the manifest's path without the suffix)
function _figure_base(file::AbstractString, out)
    base = isnothing(out) ? file[1:end-length(_FIGURE_SUFFIX)] : abspath(out)
    return replace(base, r"\.(png|pdf|svg)$"i => "")
end

function _figure_formats(formats)
    formats isa Union{Symbol, AbstractString} && (formats = [formats])
    fmts = unique(Symbol.(lowercase.(string.(collect(formats)))))
    (!isempty(fmts) && all(in(_FIGURE_FORMATS), fmts)) ||
        throw(ArgumentError("formats = $(repr(formats)): one or more of $(join(repr.(_FIGURE_FORMATS), ", "))"))
    return fmts
end

# The manifests of a folder (all `*.figure.toml` below it, hidden folders skipped, sorted) or of a list of paths
function _figure_manifests(paths)
    paths isa AbstractString || return [abspath(p) for p in paths]
    isdir(paths) || return [abspath(paths)]
    out = String[]
    for (d, dirs, files) in walkdir(abspath(paths))
        filter!(x -> !startswith(x, "."), dirs)
        append!(out, [joinpath(d, f) for f in files if endswith(f, _FIGURE_SUFFIX)])
    end
    return sort!(out)
end

# Why a manifest needs no render (`nothing`: it does): its outputs and report exist and the report's digests match
function _up_to_date(file::AbstractString, store::AbstractString, fmts)
    isfile(file) && endswith(file, _FIGURE_SUFFIX) || return nothing
    base = _figure_base(file, nothing)
    all(f -> isfile(base * ".$f"), fmts) && isfile(base * ".render.toml") || return nothing
    v = try
        _verify(file, base * ".render.toml", store, _fingerprint)
    catch e
        e isa InterruptException && rethrow()
        return nothing   # (no digests, an old or unreadable report: render it)
    end
    return v.ok ? "up to date: outputs and report exist, the $(v.files) files of its report are unchanged" : nothing
end

"""
    render_figures(paths_or_dir; save_path = get_save_path(), formats = [:png, :pdf], digests = false,
                   only_stale = false, io = stdout) -> (; rows, failed, outcome)

Renders several figure manifests one after the other with [`render_figure`](@ref) in this Julia process: a folder
(every `*.figure.toml` below it, hidden folders skipped, in sorted order), one manifest, or a list of them. Each is
written next to its manifest (`<name>.png`, …, `<name>.render.toml`). A failing manifest doesn't stop the batch: its
error is recorded, and its earlier output stays as it was (as with `render_figure`).

- `only_stale = true` (needs `digests = true`) skips a manifest whose outputs (in `formats`) and report exist and
  whose report's digests still match its input files (as [`verify_figure`](@ref) checks); all others are rendered.
- Prints a summary table to `io` (manifest, status `rendered`, `skipped` or `failed`, seconds, the error's first line)
  and returns it: `rows` (one named tuple per manifest: `manifest`, `status`, `seconds`, `error`, `note`), `failed`
  (the number of failures) and `outcome` (`0` if none failed, else `1`; for a script's exit code, which the function
  never sets itself).

```julia
r = render_figures("paper/figures"; save_path = "/data/runs", digests = true, only_stale = true)
exit(r.outcome)   # (in a build script)
```
"""
function render_figures(paths; save_path::AbstractString = get_save_path(), formats = [:png, :pdf],
                        digests::Bool = false, only_stale::Bool = false, io::IO = stdout)
    only_stale && !digests &&
        throw(ArgumentError("only_stale = true needs digests = true: a manifest is up to date when its report's " *
                            "digests match its files"))
    fmts = _figure_formats(formats)
    files = _figure_manifests(paths)
    isempty(files) && throw(ArgumentError("no figure manifests (*$(_FIGURE_SUFFIX)) in $(repr(paths))"))
    store = abspath(save_path)
    rows = NamedTuple{(:manifest, :status, :seconds, :error, :note), Tuple{String, Symbol, Float64, String, String}}[]
    for file in files
        t0 = time()
        status, err, note = :rendered, "", ""
        try
            why = only_stale ? _up_to_date(file, store, fmts) : nothing
            if isnothing(why)
                render_figure(file; save_path = store, formats = fmts, digests = digests)
            else
                status, note = :skipped, why
            end
        catch e
            e isa InterruptException && rethrow()
            status, err = :failed, sprint(showerror, e)
        end
        push!(rows, (manifest = file, status = status, seconds = time() - t0, error = err, note = note))
    end
    failed = count(r -> r.status === :failed, rows)
    _print_batch(io, rows, paths isa AbstractString && isdir(paths) ? abspath(paths) : nothing)
    return (rows = rows, failed = failed, outcome = failed > 0 ? 1 : 0)
end

function _print_batch(io::IO, rows, dir)
    name(r) = isnothing(dir) ? r.manifest : relpath(r.manifest, dir)
    w = max(8, maximum(r -> textwidth(name(r)), rows))
    println(io, rpad("manifest", w), "  status    seconds  error")
    for r in rows
        first_line = isempty(r.error) ? (r.status === :skipped ? "(up to date)" : "") :
                     _short(first(split(r.error, '\n')), 120)
        println(io, rpad(name(r), w), "  ", rpad(string(r.status), 8), lpad(@sprintf("%.1f", r.seconds), 9), "  ",
                first_line)
    end
    n(s) = count(r -> r.status === s, rows)
    println(io, "$(length(rows)) manifests: $(n(:rendered)) rendered, $(n(:skipped)) skipped, $(n(:failed)) failed")
    return nothing
end
