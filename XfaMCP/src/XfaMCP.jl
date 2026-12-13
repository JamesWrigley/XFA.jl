# xfa-mcp: the MCP server behind the context editor's LLM assistant. It speaks
# the MCP stdio transport (one JSON-RPC message per line) and serves tools for
# running Julia in a sandboxed worker and querying Karabo. It never evaluates
# user code itself.
module XfaMCP

using Artifacts: @artifact_str
using Downloads: Downloads
using JSON: JSON
using Serialization: serialize, deserialize
using TOML: TOML

@kwdef struct Config
    assistant_dir::String
    worker_project::String
    webproxies::Dict{String, String} = Dict{String, String}()
    readonly_paths::Vector{String} = String[]
end

include("sandbox.jl")
include("karabo.jl")

# The standalone pi binary (https://pi.dev) that runs the assistant
pi_path() = joinpath(artifact"pi", "pi", "pi")

struct Tool
    name::String
    description::String
    input_schema::Dict{String, Any}
    run::Function
end

function schema(properties, required)
    return Dict{String, Any}("type" => "object", "properties" => properties, "required" => required)
end

function tools(config::Config, worker::Worker)
    string_prop(description) = Dict("type" => "string", "description" => description)
    wps = config.webproxies

    karabo(f) = function (args)
        if isempty(wps)
            return (false, "No Karabo webproxies are configured")
        else
            return (true, f(args))
        end
    end

    return [
        Tool("julia_eval",
             "Run Julia code in a persistent session, like a REPL: definitions and loaded packages persist between calls. Returns the printed output and the value of the last expression. The session has no network access and can only write to its working and temporary directories. On timeout the session is restarted and its state is lost.",
             schema(Dict("code" => string_prop("The Julia code to run"),
                         "timeout" => Dict("type" => "number", "description" => "Timeout in seconds, 60 by default")),
                    ["code"]),
             args -> call(worker, :eval, args["code"], get(args, "timeout", 60))),
        Tool("validate_context",
             "Load a context file in the Julia session without running the pipeline, and report parse, DAG and dependency errors. On success it lists the variables, inputs and parameters. The first call loads the context's packages, which can take minutes.",
             schema(Dict("text" => string_prop("The full text of the context file")), ["text"]),
             args -> call(worker, :validate, args["text"], 600)),
        Tool("available_variables",
             "List the @Variable's, @Group's and @Input's defined by XfaContext and loaded packages, which a context can reuse. Packages loaded by validate_context or julia_eval are included.",
             schema(Dict(), []),
             args -> call(worker, :variables, nothing, 600)),
        Tool("list_devices",
             "List the Karabo devices known to the webproxies, with their class IDs.",
             schema(Dict("filter" => string_prop("Only list devices whose name contains this, ignoring case")), []),
             karabo(args -> list_devices(wps, get(args, "filter", "")))),
        Tool("get_configuration",
             "Get the current property values of a Karabo device as JSON.",
             schema(Dict("device" => string_prop("The device ID"),
                         "paths" => Dict("type" => "array", "items" => Dict("type" => "string"),
                                         "description" => "Dot-separated property paths to return, all properties if omitted")),
                    ["device"]),
             karabo(args -> get_configuration(wps, args["device"], get(args, "paths", String[])))),
        Tool("get_schema",
             "Get the schema of a Karabo device as JSON, which describes its properties and slots.",
             schema(Dict("device" => string_prop("The device ID")), ["device"]),
             karabo(args -> get_schema(wps, args["device"])))
    ]
end

function call_tool(tools::Dict{String, Tool}, params)
    ok, text = try
        tools[params["name"]].run(get(params, "arguments", Dict{String, Any}()))
    catch ex
        (false, sprint(showerror, ex))
    end

    if length(text) > 20_000
        text = first(text, 20_000) * "\n[truncated, $(length(text)) characters in total]"
    end
    return Dict("content" => [Dict("type" => "text", "text" => text)], "isError" => !ok)
end

function handle_request(tools::Dict{String, Tool}, method, params)
    if method == "initialize"
        return Dict("protocolVersion" => params["protocolVersion"],
                    "capabilities" => Dict("tools" => Dict()),
                    "serverInfo" => Dict("name" => "xfa-mcp", "version" => string(pkgversion(XfaMCP))))
    elseif method == "tools/list"
        return Dict("tools" => [Dict("name" => tool.name, "description" => tool.description,
                                     "inputSchema" => tool.input_schema)
                                for tool in values(tools)])
    elseif method == "tools/call"
        return call_tool(tools, params)
    elseif method == "ping"
        return Dict()
    else
        return nothing
    end
end

# Serve requests until the input closes. Tool calls run concurrently, so a slow
# evaluation doesn't hold up Karabo queries.
function serve(tools::Dict{String, Tool}, input::IO, output::IO)
    output_lock = ReentrantLock()
    function respond(id, method, params)
        result = handle_request(tools, method, params)
        response = if isnothing(result)
            Dict("jsonrpc" => "2.0", "id" => id,
                 "error" => Dict("code" => -32601, "message" => "Method not found: $(method)"))
        else
            Dict("jsonrpc" => "2.0", "id" => id, "result" => result)
        end
        @lock output_lock begin
            println(output, JSON.json(response))
            flush(output)
        end
    end

    @sync for line in eachline(input)
        msg = JSON.parse(line, Dict{String, Any})
        # Notifications (no id) need no reply, and none of them need handling
        if haskey(msg, "id") && haskey(msg, "method")
            @async respond(msg["id"], msg["method"], get(msg, "params", Dict{String, Any}()))
        end
    end
end

function parse_args(args)
    assistant_dir = nothing
    worker_project = nothing
    webproxies = Dict{String, String}()
    readonly_paths = String[]
    for arg in args
        flag, value = split(arg, '='; limit=2)
        if flag == "--assistant-dir"
            assistant_dir = abspath(value)
        elseif flag == "--worker-project"
            worker_project = abspath(value)
        elseif flag == "--webproxy"
            topic, address = split(value, '='; limit=2)
            # Like the engine's WebProxy, which reports its addresses with the scheme
            webproxies[topic] = startswith(address, "http://") ? address : "http://" * address
        elseif flag == "--ro-bind"
            push!(readonly_paths, abspath(value))
        else
            error("Unknown argument: $(arg)")
        end
    end

    return Config(; assistant_dir, worker_project, webproxies, readonly_paths)
end

# Usage: julia --project=XfaMCP -m XfaMCP --assistant-dir=DIR --worker-project=DIR
#            [--webproxy=TOPIC=[http://]HOST:PORT]... [--ro-bind=PATH]...
function (@main)(args)
    config = parse_args(args)
    worker = Worker(worker_command(config))
    tool_dict = Dict(tool.name => tool for tool in tools(config, worker))

    @sync begin
        # Start the worker straight away so XfaContext is loaded by the first call
        @async @lock worker.lock begin
            try
                start!(worker)
            catch ex
                @error "Failed to start the Julia worker" exception=ex
            end
        end
        serve(tool_dict, stdin, stdout)
        stop!(worker)
    end
    return 0
end

end
