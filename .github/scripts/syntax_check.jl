# Fast structural check of a repository, without loading or precompiling the package.
#
#   julia .github/scripts/syntax_check.jl [ROOT]
#
# Fails (exit code 1, `file:line` in the message) when
#   * a .jl file under src/, test/ or docs/ does not parse (also a missing `end`),
#   * a top-level @testset of test/runtests.jl has the same name as another one,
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

# --- 3. merge conflict markers ---------------------------------------------------------------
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
