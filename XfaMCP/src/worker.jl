# The sandboxed Julia session behind xfa-mcp. It reads serialized `(op, arg)`
# requests from stdin and answers each with an `(ok, text)` tuple on stdout.
# User code is evaluated in Main, so the session behaves like a REPL.
module XfaMCPWorker

using Serialization: serialize, deserialize
using XfaContext: XfaContext as Ctx

# The protocol uses private copies of fds 0 and 1, so that code which prints or
# reads stdin can't corrupt it. Stray output goes to stderr, i.e. the xfa-mcp log.
const proto_in = fdio((@ccall dup(0::Cint)::Cint), true)
const proto_out = fdio((@ccall dup(1::Cint)::Cint), true)
redirect_stdin(devnull)
redirect_stdout(stderr)

# Run f() with stdout and stderr captured, returning the output followed by the
# result or the error.
function captured(f; backtrace)
    path = tempname()
    ok, result = open(path, "w") do io
        redirect_stdio(; stdout=io, stderr=io) do
            try
                (true, f())
            catch ex
                (false, sprint() do io
                     # Unwrapped, because the backtrace already has the line numbers
                     showerror(io, ex isa LoadError ? ex.error : ex)
                     if backtrace
                         # Only the frames of the user's code, not the worker's
                         frames = stacktrace(catch_backtrace())
                         stop = findfirst(frame -> frame.func == :include_string, frames)
                         Base.show_backtrace(io, frames[1:something(stop, length(frames) + 1) - 1])
                     end
                 end)
            end
        end
    end
    output = read(path, String)
    rm(path)

    if isempty(output) || isempty(result)
        return (ok, output * result)
    else
        return (ok, output * "\n" * result)
    end
end

function eval_code(code)
    result = include_string(Main, code, "julia_eval")
    if isnothing(result)
        return ""
    else
        return @invokelatest repr(MIME"text/plain"(), result; context=:limit => true)
    end
end

function validate_context(text)
    # The same prelude as the engine, so contexts can use KaraboInput, unless
    # the environment is XfaContext-only.
    prelude = if isnothing(Base.find_package("XfaEngine"))
        Expr[]
    else
        [:(using XfaEngine: KaraboInput)]
    end
    ctx = Ctx.load_from_string(text; prelude)
    return """
        The context loaded successfully.
        Variables: $(join(sort!(collect(keys(ctx.dag))), ", "))
        Inputs: $(join(sort!(collect(keys(ctx.inputs))), ", "))
        Parameters: $(join(sort!(collect(keys(ctx.parameters))), ", "))"""
end

function available_variables()
    io = IOBuffer()
    for spec in Ctx.available_variables()
        println(io, spec.origin, " (", chopprefix(string(spec.kind), "VariableKind_"), ")")
        for (arg, dep) in spec.dependencies
            println(io, "  argument ", arg, ": ", dep)
        end
        if !isempty(spec.subvariables)
            println(io, "  subvariables: ", join(spec.subvariables, ", "))
        end
        if !isempty(spec.postprocessors)
            println(io, "  postprocessors: ", join(spec.postprocessors, ", "))
        end
        if !isempty(spec.group_parameters)
            println(io, "  parameters: ", join(keys(spec.group_parameters), ", "))
        end
    end
    return String(take!(io))
end

function handle(op, arg)
    if op == :eval
        return captured(() -> eval_code(arg); backtrace=true)
    elseif op == :validate
        return captured(() -> validate_context(arg); backtrace=false)
    elseif op == :variables
        return captured(available_variables; backtrace=false)
    else
        return (false, "Unknown worker request: $(op)")
    end
end

function main()
    # Tells xfa-mcp that XfaContext is loaded
    serialize(proto_out, :ready)
    flush(proto_out)

    while !eof(proto_in)
        op, arg = deserialize(proto_in)
        # Requests can load packages, so later ones need the newest world
        serialize(proto_out, @invokelatest handle(op, arg))
        flush(proto_out)
    end
end

end

XfaMCPWorker.main()
