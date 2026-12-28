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

const _REPORT_VERSION = 4   # (1: no `report_version` key and no digests; 2: `digests`, `report_version`; 3: the outputs
                            # with their sizes and SHA-256, font files (role "font", base "file"); 4: written only
                            # when a panel has a store of its own (`[[panel]] save_path`): its run files have base
                            # "manifest", its report entry `save_path_in_manifest`)
const _DIGEST_ROLES = ("manifest" => "manifest", "csv" => "manifest", "blueprint" => "manifest", "run" => "store",
                       "font" => "file")   # (role => the base its path is relative to)
const _DIGEST_NOTE = "file-change fingerprints: the SHA-256 of each input file's bytes, not of the plotted values. " *
    "Any byte changes a digest: a panel CSV exported again has a new time stamp row, and a run file grows when " *
    "PDEStudioCore caches a conversion in it (its enable_cache!) although its values are unchanged. Paths are " *
    "relative to the manifest's folder (base = \"manifest\"; also the run files of a panel's own store, its " *
    "save_path in the manifest) or to the store's data folder (base = \"store\"); font files the panels name are " *
    "recorded with their absolute path (base = \"file\")."

# A test seam: called with the panel id after each panel is drawn (`nothing`: not called)
const _FIGURE_PANEL_HOOK = Ref{Any}(nothing)

# The SHA-256 (hex) and size of a file, or `nothing` if it doesn't exist
_fingerprint(file::AbstractString) = isfile(file) ? (bytes2hex(open(SHA.sha256, file)), Int(filesize(file))) : nothing
_fingerprint_bytes(bytes::AbstractVector{UInt8}) = (bytes2hex(SHA.sha256(bytes)), length(bytes))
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
    byfile::Dict{Tuple{String, String}, _Tracked}   # ((the base of a run file, "" for the other roles; file) => entry)
end
_FileTrack(dir, data) = _FileTrack(dir, data, _Tracked[], Dict{Tuple{String, String}, _Tracked}())

# (`base`: that of the role; a run file of a panel's own store has base "manifest". A run file is listed once per base
# and normalized path, so a panel store that is also the render's store gives each panel the entry its report expects:
# the one exception to "each file once"; the file itself is still read once before and once after drawing, both
# entries get that fingerprint, and verification checks both.)
function _track!(t::_FileTrack, role::String, file::AbstractString, panel; base::String = Dict(_DIGEST_ROLES)[role])
    file = normpath(abspath(file))
    k = (role == "run" ? base : "", file)
    x = get(t.byfile, k, nothing)
    if isnothing(x)
        x = _Tracked(role, base, base == "file" ? file : relpath(file, base == "store" ? t.data : t.dir), file, String[])
        push!(t.order, x)
        t.byfile[k] = x
    end
    isnothing(panel) || panel in x.panels || push!(x.panels, panel)
    return x
end

# The files of a panel state file's blueprint folder (its blueprint.csv, sources and extra files), or none
function _blueprint_files(csv::AbstractString)
    bp = try
        parsed, raw = _read_state(csv)
        _blueprint(parsed, raw, csv)
    catch e
        e isa InterruptException && rethrow()
        nothing   # (the panel's load reports the problem)
    end
    (isnothing(bp) || isempty(bp.dir)) && return String[]
    return unique(String[joinpath(bp.dir, _BLUEPRINT_FILE); bp.sources; bp.extras])
end

# A file's time stamp, size and inode (a file replaced by another one of the same size and time stamp has another
# inode), or `nothing`
_file_stat(f::AbstractString) = (st = stat(f); isfile(st) ? (Float64(st.mtime), Int(st.size), UInt(st.inode)) : nothing)

# The time stamps, sizes and inodes of the run files in the store at the start of a render
function _store_stats(data::AbstractString)
    out = Dict{String, Tuple{Float64, Int, UInt}}()
    isdir(data) || return out
    for f in readdir(data; join = true)
        st = _file_stat(f)
        isnothing(st) || (out[normpath(f)] = st)
    end
    return out
end

# The digests of a drawn panel's files into its report entry; its run files are read here (after its load and draw),
# and one whose time stamp, size or inode changed since the render started is noted in `changed_while`; so are the
# font files the panel names
function _panel_digests!(entry, p::_FigurePanel, track::_FileTrack, cache, stats0, changed_while)
    entry["csv_sha256"] = something(_fingerprint!(cache, normpath(p.csv)), ("",))[1]
    bpf = [x.path for x in track.order if x.role == "blueprint" && p.id in x.panels]
    haskey(entry, "blueprint") && (entry["blueprint"]["files"] = bpf)
    for rf in entry["run_files"]
        x = _track!(track, "run", joinpath(_store_of(p, dirname(track.data)), "data", rf["name"]), p.id;
                    base = isempty(p.store) ? "store" : "manifest")
        fp = _fingerprint!(cache, x.file)
        rf["sha256"] = isnothing(fp) ? "" : fp[1]
        get(stats0, x.file, nothing) == _file_stat(x.file) || x.file in changed_while || push!(changed_while, x.file)
    end
    foreach(f -> _fingerprint!(cache, _track!(track, "font", f, p.id).file), entry["font_files"])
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
function _check_unchanged(spec, track::_FileTrack, cache, changed_while, baseline, store)
    after = Dict{String, Any}()   # (each file read once, also one listed under two bases)
    foreach(x -> _fingerprint!(after, x.file), track.order)
    lines = String[]
    for x in track.order
        if after[x.file] != cache[x.file]
            push!(lines, "$(x.role) $(x.path) ($(x.file)): before drawing $(_fp_text(cache[x.file])), after drawing " *
                         _fp_text(after[x.file]))
        elseif x.file in changed_while
            push!(lines, "$(x.role) $(x.path) ($(x.file)): its time stamp, size or inode changed after the render started " *
                         "(now $(_fp_text(after[x.file])))")
        end
    end
    isempty(lines) ||
        error("figure $(basename(spec.path)): input files changed during the render (nothing was written):\n  - " *
              join(lines, "\n  - ") * "\n  repair: render again when nothing writes into the figure's folder or the " *
              "store (a solver, a sync, an export), or render a copy of them")
    if !isnothing(baseline)   # (the same report, read once before drawing)
        # the files this render used are the report's (a run file the report lists and the render didn't resolve, or
        # one it resolved and the report doesn't list, is a different figure even if every listed file is unchanged)
        key(role, path) = role == "manifest" ? ("manifest", "") : (role, role == "font" ? path : normpath(path))
        was = Set(key(f["role"], f["path"]) for f in baseline.entries)
        now = Set(key(x.role, x.path) for x in track.order)
        if was != now
            fmt(set) = join(sort!(["$(k[1]) $(k[2])" for k in set]), ", ")
            msg = String[]
            isempty(setdiff(now, was)) || push!(msg, "used now, not in the report: " * _short(fmt(setdiff(now, was)), 300))
            isempty(setdiff(was, now)) || push!(msg, "in the report, not used now: " * _short(fmt(setdiff(was, now)), 300))
            error("figure $(basename(spec.path)): the render's input files are not those of the report " *
                  "$(basename(baseline.file)) (nothing was written):\n  - " * join(msg, "\n  - ") * "\n  repair: " *
                  "check the store and the panels' runs; to accept the new inputs render with `digests = true` " *
                  "without `verify`")
        end
        v = _verify(spec.path, baseline, store, f -> haskey(after, f) ? after[f] : _fingerprint(f), spec.bytes)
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

# A render report, read and checked once (`_load_report`): what a verification compares against
struct _RenderReport
    file::String
    version::Int
    render::Dict{String, Any}
    digests::Dict{String, Any}
    entries::Vector{Any}        # (the digest entries, each with a valid role, base, path, sha256 and bytes)
    panels::Vector{Any}
end

_is_whole(x) = x isa Integer && !(x isa Bool)
_is_texts(x) = x isa AbstractVector && all(y -> y isa AbstractString, x)
const _SHA_HEX = r"^[0-9a-f]{64}$"

# Whether `path` is a path a report may record for a file of `role` relative to `base`: relative and normalized for
# the manifest's folder (`../` allowed: the CSVs may be beside it), a plain file name in the store's data folder (and
# for the manifest), absolute and normalized for a font file. Checked before any file is opened.
function _report_path_ok(role::AbstractString, base::AbstractString, path::AbstractString)
    (isempty(path) || occursin('\0', path) || endswith(path, '/')) && return false
    base == "file" && return isabspath(path) && normpath(path) == path
    (isabspath(path) || normpath(path) != path || path in (".", "..")) && return false
    base == "store" && return path == basename(path)
    role == "manifest" && return path == basename(path) && endswith(path, _FIGURE_SUFFIX)
    return true
end

# A folder's path, normalized, without a trailing separator (`seps`: those of the platform, `/` and also `\` on
# Windows, whose `normpath` keeps a folder's trailing `\`); a root (`/`, `C:\`) stays as it is. Rendering
# (`_panel_store`) and verification compare stores in this form.
const _PATH_SEPS = Sys.iswindows() ? ('/', '\\') : ('/',)
function _norm_dir(x::AbstractString; seps = _PATH_SEPS)
    n = normpath(x)
    s = rstrip(n, seps)
    return isempty(s) || endswith(s, ':') ? n : String(s)
end

# The path of a panel's CSV relative to the manifest's folder `mdir` (as the report's digest entry has it), from the path
# the manifest gives (`csv_in_manifest`, e.g. `../paper/heat.csv` for `heat.csv` beside a manifest in `paper/`):
# resolved against the folder the report recorded, lexically (also after the tree was moved)
_report_csv_path(mdir::AbstractString, given::AbstractString) = relpath(normpath(joinpath(mdir, given)), mdir)

"""
    _load_report(rfile) -> _RenderReport

Reads a render report and checks it before anything it names is opened: a supported `report_version` (a whole
number, not `true`), a `[digests]` table of SHA-256 entries with known roles, the base belonging to each role, valid
path syntax, digests and sizes, no file twice, exactly one manifest, and complete coverage: every panel's CSV, run
files (at least one), blueprint files (and font files) have an entry, every entry belongs to a panel with the role and
the panels the render gives it, and a panel's `csv_sha256` and run file `sha256` are its entries'. Version and schema
must go together (`render.digests = true`, no version 1 with digests, a version 3 report lists its outputs). A panel's
`csv_in_manifest` is resolved against the recorded `manifest_folder`, and so are the run files of a panel with a store of
its own (`save_path_in_manifest`, version 4: base "manifest"). A report without digests, of an unknown version,
unreadable or malformed is an `ArgumentError` saying so.
"""
function _load_report(rfile::AbstractString)
    rfile = normpath(abspath(rfile))
    name = basename(rfile)
    isfile(rfile) || throw(ArgumentError("render report $(repr(rfile)) not found: render the figure with " *
                                         "`digests = true` first"))
    rep = try
        TOML.parsefile(rfile)
    catch e
        e isa InterruptException && rethrow()
        throw(ArgumentError("render report $(repr(rfile)) is not readable: " * _short(sprint(showerror, e), 200)))
    end
    bad(msg) = throw(ArgumentError("render report $name is malformed: $msg (it was edited, or is no render report " *
                                   "of PDEStudio; render the figure again with `digests = true`)"))
    r = get(rep, "render", nothing)
    r isa AbstractDict || bad("it has no [render] table")
    version = get(r, "report_version", 1)
    (_is_whole(version) && 1 <= version <= _REPORT_VERSION) ||
        throw(ArgumentError("render report $name has report_version = $(_short(repr(version), 40)); this PDEStudio " *
                            "reads versions 1 to $_REPORT_VERSION (render it again with this version)"))
    d = get(rep, "digests", nothing)
    d isa AbstractDict ||
        throw(ArgumentError("render report $name has no digests (rendered without `digests = true`): " *
                            "there is nothing to verify against; render the figure with `digests = true` first"))
    # (combinations no render writes: version 1 had no digests; from version 2 on `render.digests` says there are)
    version >= 2 || bad("report_version = $version has no digests, but the report has a [digests] table")
    get(r, "digests", nothing) === true ||
        bad("render.digests = $(_short(repr(get(r, "digests", nothing)), 40)), but the report has a [digests] table")
    mdir = get(d, "manifest_folder", nothing)
    (mdir isa AbstractString && isabspath(mdir) && !occursin('\0', mdir)) ||
        bad("digests.manifest_folder = $(_short(repr(mdir), 80)) (the absolute folder of the manifest expected)")
    get(d, "algorithm", nothing) == "sha256" || bad("digests.algorithm = $(_short(repr(get(d, "algorithm", nothing)), 40)) (\"sha256\" expected)")
    entries = get(d, "file", nothing)
    (entries isa AbstractVector && all(e -> e isa AbstractDict, entries)) ||
        bad("`digests.file` must be a list of tables ([[digests.file]])")
    roles = Dict(_DIGEST_ROLES)
    listed = Set{Tuple{String, String}}()
    byname = Dict{Tuple{String, String}, Any}()   # ((base, path) => its entry)
    for (i, e) in enumerate(entries)
        role, base, path = get(e, "role", nothing), get(e, "base", nothing), get(e, "path", nothing)
        what = "digest entry $i"
        (role isa AbstractString && haskey(roles, role)) ||
            bad("$what: role = $(_short(repr(role), 40)) is not one of $(join(repr.(first.(_DIGEST_ROLES)), ", "))")
        # (from version 4 a run file of a panel's own store is relative to the manifest's folder)
        base == roles[role] || (version >= 4 && role == "run" && base == "manifest") ||
            bad("$what: a $role file has base = $(repr(roles[role])), not $(_short(repr(base), 40))")
        (path isa AbstractString && _report_path_ok(role, base, path)) ||
            bad("$what: path = $(_short(repr(path), 80)) is no valid path of a $role file (base \"$base\")")
        sha, bytes = get(e, "sha256", nothing), get(e, "bytes", nothing)
        (sha isa AbstractString && _is_whole(bytes) &&
         ((bytes >= 0 && occursin(_SHA_HEX, sha)) || (bytes == -1 && isempty(sha)))) ||
            bad("$what ($path): sha256 = $(_short(repr(sha), 80)), bytes = $(_short(repr(bytes), 40)) (64 hex digits " *
                "and a size ≥ 0 expected)")
        _is_texts(get(e, "panels", String[])) || bad("$what ($path): `panels` must be a list of panel ids")
        (base, path) in listed && bad("$path (base \"$base\") is listed twice")
        push!(listed, (base, path))
        byname[(base, path)] = e
    end
    nm = count(e -> e["role"] == "manifest", entries)
    nm == 1 || bad("it has $nm manifest entries (one expected)")
    # coverage: what the panels used has entries, and every entry was used by a panel (or is the manifest), with the
    # role and the panels the render gives it (the first role met: the manifest, then each panel's CSV and blueprint
    # files in order, then its run and font files), and the fingerprints a panel repeats are those of the entries
    panels = get(rep, "panel", nothing)
    (panels isa AbstractVector && !isempty(panels) && all(p -> p isa AbstractDict, panels)) ||
        bad("it has no [[panel]] entries")
    mentry = only(e for e in entries if e["role"] == "manifest")
    if version >= 4   # (the render's store and the manifest, each recorded twice: both copies agree)
        rs, ds, rman = get(r, "store", nothing), get(d, "store", nothing), get(r, "manifest", nothing)
        absdir(x) = x isa AbstractString && isabspath(x) && !occursin('\0', x)
        (absdir(rs) && absdir(ds) && _norm_dir(rs) == _norm_dir(ds)) ||
            bad("render.store = $(_short(repr(rs), 120)) and digests.store = $(_short(repr(ds), 120)) (the render's " *
                "store, recorded twice: the same absolute folder expected)")
        (absdir(rman) && _norm_dir(dirname(rman)) == _norm_dir(mdir) && basename(rman) == mentry["path"]) ||
            bad("render.manifest = $(_short(repr(rman), 120)) is not the manifest $(_short(repr(mentry["path"]), 80)) " *
                "in digests.manifest_folder = $(_short(repr(mdir), 120))")
    end
    want = Dict{Tuple{String, String}, Tuple{String, Vector{String}}}((mentry["base"], mentry["path"]) => ("manifest", String[]))
    ids = String[]
    function use!(role, k, id)
        k in listed || bad("panel \"$id\" used $(_short(k[2], 120)), which has no digest entry")
        known_role, users = get!(() -> (role, String[]), want, k)   # (names of the closure's own: not `r` of the report)
        known_role == "manifest" || id in users || push!(users, id)
        return nothing
    end
    parsed = Any[]
    for (i, p) in enumerate(panels)
        id, given, rfs = get(p, "id", nothing), get(p, "csv_in_manifest", nothing), get(p, "run_files", nothing)
        (id isa AbstractString && given isa AbstractString && !isabspath(given)) ||
            bad("panel $i has no `id` or no relative `csv_in_manifest`")
        (rfs isa AbstractVector && all(f -> f isa AbstractDict && get(f, "name", nothing) isa AbstractString, rfs)) ||
            bad("panel \"$id\": `run_files` must be a list of tables with a `name`")
        # (every panel draws stored data: a reference needs the domain of a stored run)
        isempty(rfs) && bad("panel \"$id\" lists no run files")
        push!(ids, id)
        bpf = String[]
        bp = get(p, "blueprint", nothing)
        if bp isa AbstractDict && haskey(bp, "files")
            _is_texts(bp["files"]) || bad("panel \"$id\": `blueprint.files` must be a list of paths")
            bpf = String.(bp["files"])
        end
        fonts = get(p, "font_files", String[])
        _is_texts(fonts) || bad("panel \"$id\": `font_files` must be a list of paths")
        # (the digest key of each run file: in the render's store, or in the panel's own store (version 4), relative to
        # the manifest's folder as `csv_in_manifest` is)
        own = get(p, "save_path_in_manifest", nothing)
        if !isnothing(own)
            (version >= 4 && own isa AbstractString && !isempty(own) && !isabspath(own) && !occursin('\0', own)) ||
                bad("panel \"$id\": save_path_in_manifest = $(_short(repr(own), 80)) (a relative path, from " *
                    "report_version 4 on)")
        end
        if version >= 4   # (the panel's store as recorded: present, absolute, and the one its save_path names)
            st = get(p, "store", nothing)
            (st isa AbstractString && isabspath(st) && !occursin('\0', st)) ||
                bad("panel \"$id\" has no absolute `store` (report_version 4 records each panel's store)")
            recorded = isnothing(own) ? get(d, "store", nothing) : joinpath(mdir, own)
            (recorded isa AbstractString && _norm_dir(st) == _norm_dir(recorded)) ||
                bad("panel \"$id\": store = $(_short(repr(st), 120)) is not " *
                    (isnothing(own) ? "the render's store $(_short(repr(recorded), 120)) (a panel without " *
                                      "save_path_in_manifest uses it)" :
                                      "$(_short(repr(_norm_dir(recorded)), 120)), its save_path_in_manifest from the manifest's folder"))
            allunique(f["name"] for f in rfs) || bad("panel \"$id\" lists a run file twice")
        end
        runkey(name) = isnothing(own) ? ("store", name) :
                       (name == basename(name) && !(name in (".", "..")) ||
                            bad("panel \"$id\": run file $(_short(repr(name), 80)) is no file name");
                        ("manifest", _report_csv_path(mdir, joinpath(own, "data", name))))
        push!(parsed, (id, _report_csv_path(mdir, given), rfs, bpf, String.(fonts), p, runkey))
    end
    allunique(ids) || bad("a panel id is listed twice")
    for (id, csv, _, bpf, _, _, _) in parsed   # (the CSVs and blueprints of all panels are met before any run file)
        use!("csv", ("manifest", csv), id)
        foreach(f -> use!("blueprint", ("manifest", f), id), bpf)
    end
    for (id, _, rfs, _, fonts, _, runkey) in parsed
        foreach(f -> use!("run", runkey(f["name"]), id), rfs)
        foreach(f -> use!("font", ("file", f), id), fonts)
    end
    for e in entries
        k = (e["base"], e["path"])
        haskey(want, k) || bad("the digest entry of $(_short(e["path"], 120)) belongs to no panel of the report")
        role, ps = want[k]
        e["role"] == role || bad("the digest entry of $(_short(e["path"], 120)) has role \"$(e["role"])\"; the " *
                                 "report's panels use it as a $role file")
        Set(String.(get(e, "panels", String[]))) == Set(ps) ||
            bad("the digest entry of $(_short(e["path"], 120)) lists the panels $(_short(repr(get(e, "panels", String[])), 80)); " *
                "the report's panels using it are $(_short(repr(ps), 80))")
    end
    for (id, csv, rfs, _, _, p, runkey) in parsed   # (the fingerprints a panel repeats)
        sha = get(p, "csv_sha256", nothing)
        isnothing(sha) || sha == byname[("manifest", csv)]["sha256"] ||
            bad("panel \"$id\": csv_sha256 is not the sha256 of its CSV's digest entry")
        for f in rfs
            fsha, e = get(f, "sha256", nothing), byname[runkey(f["name"])]
            if version >= 4   # (a version 4 render repeats both, from the files it read: present and the entry's)
                fbytes = get(f, "bytes", nothing)
                (fsha isa AbstractString && fsha == e["sha256"] && _is_whole(fbytes) && fbytes == e["bytes"]) ||
                    bad("panel \"$id\": its run file $(_short(f["name"], 80)) repeats sha256 = $(_short(repr(fsha), 80)), " *
                        "bytes = $(_short(repr(fbytes), 40)); its digest entry has $(e["sha256"]), $(e["bytes"])")
            else
                isnothing(fsha) || fsha == e["sha256"] ||
                    bad("panel \"$id\": the sha256 of its run file $(_short(f["name"], 80)) is not that of its digest entry")
            end
        end
    end
    if version >= 3   # (the outputs: format, file name, size and SHA-256)
        outs = get(r, "outputs", nothing)
        (outs isa AbstractVector && !isempty(outs) && all(o -> o isa AbstractDict && get(o, "format", nothing) in string.(_FIGURE_FORMATS) &&
                                             get(o, "path", nothing) isa AbstractString &&
                                             _report_path_ok("output", "store", o["path"]) &&
                                             get(o, "sha256", nothing) isa AbstractString &&
                                             occursin(_SHA_HEX, o["sha256"]) && _is_whole(get(o, "bytes", nothing)),
                                        outs)) ||
            bad("`render.outputs` must list each image with its format, file name, sha256 and bytes")
    end
    return _RenderReport(rfile, version, Dict{String, Any}(r), Dict{String, Any}(d), collect(Any, entries),
                         collect(Any, panels))
end

# Checks the files a report fingerprints, resolved for the manifest `manifest` (whose bytes, read once, are `mbytes`)
# and the store `store` (`fp`: file -> fingerprint); nothing is drawn or written
function _verify(manifest::AbstractString, rep::_RenderReport, store::AbstractString, fp, mbytes::AbstractVector{UInt8})
    manifest, store = normpath(abspath(manifest)), _norm_dir(abspath(store))
    dir, data = dirname(manifest), joinpath(store, "data")
    drift = NamedTuple{(:role, :path, :file, :expected, :observed), NTuple{5, String}}[]
    notes = String[]
    mfp = _fingerprint_bytes(mbytes)
    # (the run files of a panel's own store: where the panel's `save_path` leads from the manifest's folder now, as a
    # render resolves it. A recorded path that leads elsewhere now (a tree moved away from a store named with `../`),
    # or that panels sharing it would now read in different folders, is drift: the binding changed)
    rebound = Dict{String, Vector{String}}()   # (entry path => why each using panel now resolves it elsewhere)
    mdir = string(get(rep.digests, "manifest_folder", dir))
    # (a link before `..` is judged on the path as the fingerprinted manifest spells it, not on the report's spelling:
    # `via/../runs` and `runs` are the same folder lexically, but only the first goes through the link `via`)
    spelled = _manifest_save_paths(mbytes)
    for p in rep.panels
        own = get(p, "save_path_in_manifest", nothing)
        own isa AbstractString || continue
        given = get(spelled, string(p["id"]), own)
        _norm_dir(given) == _norm_dir(own) || (given = own)   # (another folder: `_check_report_panels` refuses it)
        why = _store_path_ambiguity(dir, given)
        for f in p["run_files"]
            path = _report_csv_path(mdir, joinpath(own, "data", f["name"]))
            now = normpath(joinpath(dir, own, "data", f["name"]))
            if !isnothing(why)
                push!(get!(rebound, path, String[]), "panel \"$(p["id"])\": its save_path $(repr(given)) $why")
            elseif now != normpath(joinpath(dir, path))
                push!(get!(rebound, path, String[]), "panel \"$(p["id"])\": its save_path $(repr(given)) now leads to $now")
            end
        end
    end
    # (the manifest first: when it is the one rendered, its panels must be the report's before any other file the report
    # names is opened)
    for f in sort(rep.entries; by = f -> f["role"] != "manifest")
        role, base, path = f["role"], f["base"], f["path"]
        # (the manifest is the one verified, whatever it was called)
        file = role == "manifest" ? manifest : base == "file" ? path :
               normpath(joinpath(base == "store" ? data : dir, path))
        expected = (f["sha256"], Int(f["bytes"]))
        if role == "run" && base == "manifest" && haskey(rebound, path)
            push!(drift, (role = role, path = path, file = file, expected = _fp_text(expected),
                          observed = "not the file the panels read now (" * _short(join(rebound[path], "; "), 300) * ")"))
            continue
        end
        observed = role == "manifest" ? mfp : fp(file)
        if observed == expected
            # (the manifest as rendered: its panels must be the report's; else the report doesn't describe this render)
            role == "manifest" && _check_report_panels(rep, mbytes)
            continue
        end
        push!(drift, (role = role, path = path, file = file, expected = _fp_text(expected), observed = _fp_text(observed)))
    end
    d = rep.digests
    was = string(get(d, "manifest_folder", dir))
    normpath(was) == dir || push!(notes, "the figure was rendered in $was, now it is in $dir: files compared by content " *
                                         "(paths relative to the manifest)")
    was = string(get(d, "store", store))
    _norm_dir(was) == store || push!(notes, "the report's render used the store $was, this check $store: run files " *
                                           "compared by content")
    loaded, now = get(rep.render, "loaded", Dict{String, Any}()), _loaded_versions()
    loaded isa AbstractDict || (loaded = Dict{String, Any}())
    for name in sort!(collect(keys(now)))
        info = now[name]
        old = get(loaded, name, nothing)
        oldv = old isa AbstractDict ? get(old, "version", "?") : old
        newv = info isa AbstractDict ? info["version"] : info
        isnothing(oldv) || string(oldv) == string(newv) ||
            push!(notes, "$name $oldv drew the report's render, $newv is loaded now (information: digests check the " *
                         "files, not the code that draws them)")
    end
    return FigureVerification(isempty(drift), manifest, rep.file, store, length(rep.entries), drift, notes)
end

# The `save_path` of each panel (id => path, as written) in the manifest bytes `mbytes`; unreadable bytes give none
function _manifest_save_paths(mbytes)
    out = Dict{String, String}()
    toml = try
        TOML.parse(String(copy(mbytes)))
    catch e
        e isa InterruptException && rethrow()
        return out
    end
    mp = toml isa AbstractDict ? get(toml, "panel", nothing) : nothing
    mp isa AbstractVector || return out
    for x in mp
        x isa AbstractDict && get(x, "save_path", nothing) isa AbstractString && (out[string(get(x, "id", ""))] = x["save_path"])
    end
    return out
end

# The panels (id, CSV path) of the manifest bytes a report fingerprints must be the report's panels
function _check_report_panels(rep::_RenderReport, mbytes)
    toml = try
        TOML.parse(String(copy(mbytes)))
    catch
        nothing
    end
    mp = toml isa AbstractDict ? get(toml, "panel", nothing) : nothing
    # (and each panel's own store: `save_path` in the manifest as `save_path_in_manifest` in the report, both present or
    # both absent, the same folder; a report whose stores were redirected doesn't describe this manifest)
    sp(x) = isnothing(x) ? nothing : _norm_dir(string(x))
    now = mp isa AbstractVector ?
          sort!([(string(get(x, "id", "")), normpath(string(get(x, "csv", ""))), sp(get(x, "save_path", nothing)))
                 for x in mp if x isa AbstractDict]; by = string) : nothing
    was = sort!([(string(p["id"]), normpath(string(p["csv_in_manifest"])), sp(get(p, "save_path_in_manifest", nothing)))
                 for p in rep.panels]; by = string)
    now == was ||
        throw(ArgumentError("render report $(basename(rep.file)) is malformed: its panels $(_short(repr(was), 200)) " *
                            "are not those of the manifest it fingerprints ($(_short(repr(now), 200))); render the " *
                            "figure again with `digests = true`"))
    return nothing
end

"""
    verify_figure(path; report = <path without .figure.toml>.render.toml, save_path = get_save_path())
        -> FigureVerification

Checks the figure manifest `path` against the render report of an earlier `render_figure(...; digests = true)`
**without rendering**: the manifest, the panel CSVs, their blueprint files and the run files the report lists are
read again and their SHA-256 digests and sizes compared with the recorded ones. Paths are resolved as recorded,
relative to the manifest's folder (CSVs, blueprints, and the run files of a panel's own store, its `save_path` in the
manifest) and to the store `save_path` (`data/` with the run files of the other panels), so a moved tree is compared
by content. Nothing is drawn or written, and an open studio is left alone.

Returns a [`FigureVerification`](@ref): `ok` is `true` if every file matches; otherwise `drift` lists each file with
its expected and observed fingerprint (`missing` for a file that is gone), and printing the result gives a readable
listing. Differences that don't decide (another folder or store, other package versions) are listed as `notes`.
A report without digests, of an unknown report version, that can't be read or is malformed (checked before any file it
names is opened: roles, bases, path syntax, duplicates, coverage of the panels' files) is an `ArgumentError`.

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
    mbytes = read(file)   # (read once: fingerprinted, and its panels compared with the report's)
    return _verify(file, _load_report(rfile), abspath(save_path), _fingerprint, mbytes)
end

# --- batches --------------------------------------------------------------------------------------------------

# The output base of a manifest: the manifest's path without `.figure.toml` (nothing else is removed: `a.png.figure.toml`
# gives `a.png`), or `out` as given (without a `.png`, `.pdf` or `.svg` it ends in). An empty file name is refused.
function _figure_base(file::AbstractString, out)
    base = isnothing(out) ? chopsuffix(file, _FIGURE_SUFFIX) : replace(abspath(out), r"\.(png|pdf|svg)$"i => "")
    stem = basename(base)
    (isempty(stem) || stem in (".", "..")) &&
        throw(ArgumentError("the output name of $(repr(file)) is empty " * (isnothing(out) ? "(the manifest is named " *
                            "only $(_FIGURE_SUFFIX)): rename it to <name>$(_FIGURE_SUFFIX)" :
                            "(out = $(repr(out))): give out as a folder and a file name, e.g. \"paper/fig3\"")))
    return base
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

# Why a manifest needs no render (`nothing`: it does): its report (of version 3 or later) lists every requested output
# with the size and SHA-256 the file has now, and the report's input digests match
function _up_to_date(file::AbstractString, store::AbstractString, fmts)
    isfile(file) && endswith(file, _FIGURE_SUFFIX) || return nothing
    try
        base = _figure_base(file, nothing)
        rep = _load_report(base * ".render.toml")
        rep.version >= 3 || return nothing   # (no output digests: render it)
        outs = rep.render["outputs"]
        for f in fmts
            i = findfirst(o -> o["format"] == string(f), outs)
            isnothing(i) && return nothing   # (that format wasn't published by this report)
            o = outs[i]
            o["path"] == basename(base) * ".$f" && _fingerprint(base * ".$f") == (o["sha256"], Int(o["bytes"])) ||
                return nothing
        end
        v = _verify(file, rep, store, _fingerprint, read(file))
        return v.ok ? "up to date: the outputs ($(join(fmts, ", "))) are those of its report, the $(v.files) input " *
                      "files of its report are unchanged" : nothing
    catch e
        e isa InterruptException && rethrow()
        return nothing   # (no digests, an old or unreadable report: render it)
    end
end

# The manifests of a batch whose outputs would land on the same file (the same output name, also through a linked
# folder): file => why. None of them is rendered.
function _batch_collisions(files, fmts)
    key(t) = isdir(dirname(t)) ? joinpath(realpath(dirname(t)), basename(t)) : normpath(t)
    owner = Dict{String, String}()
    out = Dict{String, String}()
    for file in files
        base = try
            _figure_base(file, nothing)
        catch e
            e isa InterruptException && rethrow()
            continue   # (its render fails with that error)
        end
        # (an output folder that can't be read: that manifest fails, the others are still checked)
        resolved = try
            [key(t) for t in [[base * ".$f" for f in fmts]; base * ".render.toml"]]
        catch e
            e isa InterruptException && rethrow()
            out[file] = "its outputs can't be checked against the other manifests of the batch (it wasn't " *
                        "rendered): " * _short(sprint(showerror, e), 200)
            continue
        end
        for k in resolved
            other = get!(owner, k, file)
            other == file && continue
            why(a, b) = "its output $k is also an output of $b in this batch (neither was rendered): rename " *
                        "one of the manifests, or render them in separate batches"
            haskey(out, file) || (out[file] = why(file, other))
            haskey(out, other) || (out[other] = why(other, file))
        end
    end
    return out
end

"""
    render_figures(paths_or_dir; save_path = get_save_path(), formats = [:png, :pdf], digests = false,
                   only_stale = false, io = stdout) -> (; rows, failed, outcome)

Renders several figure manifests one after the other with [`render_figure`](@ref) in this Julia process: a folder
(every `*.figure.toml` below it, hidden folders skipped, in sorted order), one manifest, or a list of them. Each is
written next to its manifest (`<name>.png`, …, `<name>.render.toml`). A failing manifest doesn't stop the batch: its
error is recorded, and its earlier output stays as it was (as with `render_figure`).

- `only_stale = true` (needs `digests = true`) skips a manifest whose report lists every output in `formats` with the
  size and SHA-256 the file has now and whose report's digests still match its input files (as
  [`verify_figure`](@ref) checks); all others are rendered.
- Manifests whose outputs would land on the same files fail before anything is written; a manifest given twice is
  rendered once.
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
    files = unique(_figure_manifests(paths))
    isempty(files) && throw(ArgumentError("no figure manifests (*$(_FIGURE_SUFFIX)) in $(repr(paths))"))
    store = abspath(save_path)
    clashes = _batch_collisions(files, fmts)   # (checked for the whole batch before anything is written)
    rows = NamedTuple{(:manifest, :status, :seconds, :error, :note), Tuple{String, Symbol, Float64, String, String}}[]
    for file in files
        t0 = time()
        status, err, note = :rendered, "", ""
        try
            haskey(clashes, file) && error(clashes[file])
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
