# Fast structural check of a repository, without loading or precompiling the package.
#
#   julia .github/scripts/syntax_check.jl [ROOT]
#
# Fails (exit code 1, `file:line` in the message) when
#   * a .jl file under src/, test/ or docs/ does not parse (also a missing `end`),
#   * a top-level @testset of test/runtests.jl has the same name as another one,
#   * a top-level testset of test/runtests.jl does not belong to exactly one test group of
#     TEST_GROUPS (`ingroup("<group>") && @testset ...`; the testsets inside the shared UI
#     testset each to one of UI_TEST_GROUPS), a group has no testset, or the `test-groups` lists
#     of the workflows calling the shared Julia CI (.github/workflows/julia-ci.yml: the full
#     groups on Julia 1.12, julia-ci-latest.yml: `smoke` on the latest release) together differ
#     from TEST_GROUPS (a group in none of them silently doesn't run in CI),
#   * a tracked text file (md, jl, toml, yml) contains merge conflict markers.
# Uses only the standard library, so it runs in a bare Julia in a few seconds.

const ROOT = abspath(isempty(ARGS) ? joinpath(@__DIR__, "..", "..") : ARGS[1])
const errors = String[]
fail(msg) = push!(errors, msg)

# --- tracked files ------------------------------------------------------------------------
function tracked_files()
    try
        out = read(setenv(`git ls-files -z`; dir = ROOT), String)
        return [f for f in split(out, '\0'; keepempty = false) if isfile(joinpath(ROOT, f))]
    catch
        files = String[]
        for (dir, ds, fs) in walkdir(ROOT)
            filter!(d -> d ∉ (".git", "node_modules", ".julia"), ds)
            append!(files, relpath.(joinpath.(dir, fs), ROOT))
        end
        return files
    end
end
const FILES = tracked_files()

# --- 1. parse every .jl file --------------------------------------------------------------
# Position of a parse error: `showerror` of the ParseError says "line:col"; the :error node
# itself carries no LineNumberNode, so fall back to the last one seen before it.
function find_errors!(found, ex, lastline)
    if ex isa LineNumberNode
        return ex.line
    elseif ex isa Expr
        if ex.head === :error || ex.head === :incomplete
            push!(found, (lastline, ex))
            return lastline
        end
        for a in ex.args
            lastline = find_errors!(found, a, lastline)
        end
    end
    return lastline
end

describe(ex) = (io = IOBuffer(); a = isempty(ex.args) ? nothing : ex.args[1];
    a isa Exception ? showerror(io, a) : print(io, ex.head, " ", a); strip(String(take!(io))))

parsed = Dict{String,Any}()
for f in FILES
    endswith(f, ".jl") && any(startswith(f, d * "/") for d in ("src", "test", "docs")) || continue
    ex = Meta.parseall(read(joinpath(ROOT, f), String); filename = f)
    found = Tuple{Int,Expr}[]
    find_errors!(found, ex, 0)
    for (line, e) in found
        fail("$f:$line: syntax error ($(e.head)): " * replace(describe(e), '\n' => "\n    "))
    end
    isempty(found) && (parsed[f] = ex)
end

# --- 2. duplicate top-level testset names in test/runtests.jl ---------------------------------
function testset_name(ex)
    ex isa Expr || return nothing
    # `ingroup("x") && @testset "name" begin ... end`
    ex.head === :&& && length(ex.args) == 2 && return testset_name(ex.args[2])
    if ex.head === :macrocall && ex.args[1] === Symbol("@testset")
        for a in ex.args[2:end]
            a isa AbstractString && return String(a)
            a isa Expr && a.head === :string && return join(string.(a.args), "")
        end
    end
    return nothing
end

if haskey(parsed, "test/runtests.jl")
    let seen = Dict{String,Int}(), line = 0
        for ex in parsed["test/runtests.jl"].args
            if ex isa LineNumberNode
                line = ex.line
                continue
            end
            name = testset_name(ex)
            name === nothing && continue
            if haskey(seen, name)
                fail("test/runtests.jl:$line: duplicate top-level @testset \"$name\" (first at line $(seen[name]))")
            else
                seen[name] = line
            end
        end
    end
end

# --- 3. every top-level testset in exactly one test group ------------------------------------
# A top-level item of test/runtests.jl is `ingroup("g") && <testset or include>`; the shared UI
# testset is `any(ingroup, UI_TEST_GROUPS) && @testset ...` and its own top-level items are
# `ingroup("g") && @testset ...` with g in UI_TEST_GROUPS (the base plot loop selects its
# groups itself). An unguarded @testset would run in every group.
function string_list(ex, name)
    ex isa Expr && ex.head === :const && return string_list(ex.args[1], name)
    ex isa Expr && ex.head === :(=) && ex.args[1] === name && ex.args[2] isa Expr &&
        ex.args[2].head === :vect && all(a -> a isa AbstractString, ex.args[2].args) &&
        return String.(ex.args[2].args)
    return nothing
end
ingroup_arg(ex) = ex isa Expr && ex.head === :call && ex.args[1] === :ingroup && length(ex.args) == 2 &&
    ex.args[2] isa AbstractString ? String(ex.args[2]) : nothing
is_testset(ex) = ex isa Expr && ex.head === :macrocall && ex.args[1] === Symbol("@testset")
testset_body(ex) = (b = ex.args[end]; b isa Expr && b.head === :block ? b : nothing)

if haskey(parsed, "test/runtests.jl")
    let top = parsed["test/runtests.jl"].args, groups = nothing, ui = nothing, headless = String[], line = 0,
        members = Dict{String,Vector{String}}()
        for ex in top
            groups === nothing && (groups = string_list(ex, :TEST_GROUPS))
            ui === nothing && (ui = string_list(ex, :UI_TEST_GROUPS))
            h = string_list(ex, :HEADLESS_TEST_GROUPS)
            h === nothing || (headless = h)
        end
        if groups === nothing || ui === nothing
            fail("test/runtests.jl: no literal `const TEST_GROUPS = [...]` / `const UI_TEST_GROUPS = [...]`")
        else
            for g in [ui; headless]
                g in groups || fail("test/runtests.jl: test group \"$g\" of UI_TEST_GROUPS/HEADLESS_TEST_GROUPS is not in TEST_GROUPS")
            end
            add!(g, what, line, allowed) = g in allowed ?
                push!(get!(members, g, String[]), what) :
                fail("test/runtests.jl:$line: $what is in group \"$g\", which is not in $(allowed === ui ? "UI_TEST_GROUPS" : "TEST_GROUPS")")
            for ex in top
                ex isa LineNumberNode && (line = ex.line; continue)
                if is_testset(ex)
                    fail("test/runtests.jl:$line: top-level @testset \"$(testset_name(ex))\" has no `ingroup(\"<group>\") &&` (it would run in every group)")
                    continue
                end
                ex isa Expr && ex.head === :&& && length(ex.args) == 2 || continue
                cond, item = ex.args
                what = is_testset(item) ? "testset \"$(testset_name(item))\"" : string(item)
                g = ingroup_arg(cond)
                if g !== nothing
                    add!(g, what, line, groups)
                elseif cond == :(any(ingroup, UI_TEST_GROUPS)) && is_testset(item) && testset_body(item) !== nothing
                    inner = 0
                    for sub in testset_body(item).args
                        sub isa LineNumberNode && (inner = sub.line; continue)
                        if is_testset(sub)
                            fail("test/runtests.jl:$inner: @testset \"$(testset_name(sub))\" in the UI testset has no `ingroup(\"<group>\") &&` (it would run in every UI group)")
                        elseif sub isa Expr && sub.head === :&& && length(sub.args) == 2 && is_testset(sub.args[2])
                            sg = ingroup_arg(sub.args[1])
                            sg === nothing ? fail("test/runtests.jl:$inner: unexpected test group condition `$(sub.args[1])`") :
                                add!(sg, "testset \"$(testset_name(sub.args[2]))\"", inner, ui)
                        end
                    end
                else
                    is_testset(item) && fail("test/runtests.jl:$line: testset \"$(testset_name(item))\" has the unknown group condition `$cond`")
                end
            end
            for g in groups
                haskey(members, g) || fail("test/runtests.jl: test group \"$g\" has no testset")
            end
            # every workflow calling the shared Julia CI: each has one `test-groups: '[...]'` line, and together
            # they list every group of TEST_GROUPS (a group may be in more than one)
            wfdir = joinpath(ROOT, ".github", "workflows")
            callers = isdir(wfdir) ? sort!([f for f in readdir(wfdir) if endswith(f, ".yml") &&
                occursin(r"^\s*uses:\s*\S*/\.github/workflows/julia-ci\.yml@"m, read(joinpath(wfdir, f), String))]) : String[]
            if !isempty(callers)
                listed = Dict{String, Vector{String}}()   # group => the workflows listing it
                for f in callers
                    ms = collect(eachmatch(r"^\s*test-groups:\s*'(\[.*\])'"m, read(joinpath(wfdir, f), String)))
                    if length(ms) != 1
                        fail(".github/workflows/$f: $(isempty(ms) ? "no" : "more than one") `test-groups: '[...]'` line")
                        continue
                    end
                    for x in eachmatch(r"\"([^\"]*)\"", only(ms).captures[1])
                        push!(get!(listed, x.captures[1], String[]), f)
                    end
                end
                where = join(".github/workflows/" .* callers, ", ")
                for g in setdiff(groups, keys(listed))
                    fail("$where: test group \"$g\" of TEST_GROUPS is in no test-groups list (it would not run in CI)")
                end
                for g in setdiff(keys(listed), groups)
                    fail(".github/workflows/$(first(listed[g])): test-groups lists \"$g\", which is not in TEST_GROUPS")
                end
            end
            ntop = sum(length, values(members); init = 0)
            isempty(errors) && println("test groups: ", join(("$g ($(length(get(members, g, String[]))))" for g in groups), ", "),
                "; $ntop testsets/includes, each in exactly one group")
        end
    end
end

# --- 4. merge conflict markers ---------------------------------------------------------------
for f in FILES
    any(endswith(f, e) for e in (".md", ".jl", ".toml", ".yml", ".yaml")) || continue
    for (i, l) in enumerate(eachline(joinpath(ROOT, f)))
        (startswith(l, "<<<<<<< ") || startswith(l, ">>>>>>> ") || l in ("<<<<<<<", ">>>>>>>")) &&
            fail("$f:$i: merge conflict marker: $(first(l, 40))")
    end
end

if isempty(errors)
    println("syntax check passed: $(length(parsed)) Julia files parsed, $(length(FILES)) tracked files scanned")
else
    foreach(e -> println(stderr, "ERROR: ", e), errors)
    println(stderr, "\nsyntax check failed with $(length(errors)) problem(s)")
    exit(1)
end
