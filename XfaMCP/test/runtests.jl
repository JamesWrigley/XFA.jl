using Test: @testset, @test
using XfaMCP: XfaMCP, Tool, Config, Worker
using XfaMCP.JSON: JSON

const worker_project = normpath(joinpath(@__DIR__, "..", "..", "XfaContext"))

@testset "Protocol" begin
    no_args = XfaMCP.schema(Dict(), [])
    tools = Dict(tool.name => tool for tool in [
        Tool("echo", "Echo", no_args, args -> (true, args["text"])),
        Tool("throw", "Throw", no_args, args -> error("boom"))
    ])
    requests = [
        Dict("id" => 1, "method" => "initialize", "params" => Dict("protocolVersion" => "2025-06-18")),
        Dict("method" => "notifications/initialized"),
        Dict("id" => 2, "method" => "tools/call", "params" => Dict("name" => "echo", "arguments" => Dict("text" => "hi"))),
        Dict("id" => 3, "method" => "tools/call", "params" => Dict("name" => "throw")),
        Dict("id" => 4, "method" => "bogus")
    ]

    output = IOBuffer()
    XfaMCP.serve(tools, IOBuffer(join(JSON.json.(requests), '\n')), output)
    responses = Dict(response["id"] => response for response in JSON.parse.(eachline(IOBuffer(take!(output)))))

    # Everything but the notification gets a reply
    @test length(responses) == 4
    @test responses[1]["result"]["protocolVersion"] == "2025-06-18"
    @test responses[2]["result"]["content"][1]["text"] == "hi"
    @test responses[3]["result"]["isError"]
    @test responses[4]["error"]["code"] == -32601
end

@testset "Karabo" begin
    # Typed like parsed JSON, so the wrapped values can be replaced
    config = Dict{String, Any}("state" => Dict("value" => "ON", "timestamp" => 1.0, "tid" => 5),
                               "roi" => Dict{String, Any}("x" => Dict("value" => 3, "timestamp" => 1.0, "tid" => 5)))
    XfaMCP.strip_metadata!(config)
    @test config == Dict("state" => "ON", "roi" => Dict("x" => 3))

    # The topic prefix picks the webproxy, unless there's only one
    @test XfaMCP.webproxy_for(Dict("MID" => "mid", "SPB" => "spb"), "SPB_IRU/CAM/1") == "spb"
    @test XfaMCP.webproxy_for(Dict("localhost" => "local"), "SPB_IRU/CAM/1") == "local"

    # Addresses get a scheme only if they lack one
    config = XfaMCP.parse_args(["--assistant-dir=a", "--worker-project=p", "--webproxy=MID=mid:8484",
                                "--webproxy=SPB=http://spb:8484"])
    @test config.webproxies == Dict("MID" => "http://mid:8484", "SPB" => "http://spb:8484")
end

@testset "Worker" begin
    # Not in /tmp, the worker may compile packages into its depot
    assistant_dir = mktempdir(@__DIR__)
    worker = Worker(XfaMCP.worker_command(Config(; assistant_dir, worker_project)))
    eval_code(code; timeout=60) = XfaMCP.call(worker, :eval, code, timeout)

    try
        # Output is captured and state persists
        @test eval_code("""x = 1; println("hi"); x + 1""") == (true, "hi\n\n2")
        @test eval_code("x") == (true, "1")

        # The sandbox: no network and a read-only $HOME
        @test !eval_code("using Sockets; connect(ip\"1.1.1.1\", 53)")[1]
        @test !eval_code("touch(joinpath(homedir(), \"xfa-mcp-test\"))")[1]

        # A timeout restarts the worker, losing its state
        @test !eval_code("sleep(60)"; timeout=1)[1]
        @test !eval_code("x")[1]

        @test XfaMCP.call(worker, :validate, "@Variable foo -> karabo\"device.property\"", 600)[1]
        @test !XfaMCP.call(worker, :validate, "@Variable function foo(", 600)[1]
        @test occursin("XfaContext.Correlation", XfaMCP.call(worker, :variables, nothing, 600)[2])
    finally
        XfaMCP.stop!(worker)
        rm(assistant_dir; recursive=true)
    end
end

# pi (https://pi.dev) running xfa-mcp, with a scripted model that edits a context file
@testset "pi" begin
    dir = mktempdir(@__DIR__)
    agent_dir = mkpath(joinpath(dir, "agent"))
    context_dir = mkpath(joinpath(dir, "context"))
    context_path = joinpath(context_dir, "context.jl")
    write(context_path, "# empty\n")
    inode = stat(context_path).inode
    root = dirname(@__DIR__)
    xfa = Dict("command" => joinpath(Sys.BINDIR, "julia"),
               "args" => ["--startup-file=no", "--project=$(root)", "-m", "XfaMCP", "--assistant-dir=$(joinpath(dir, "assistant"))",
                          "--worker-project=$(worker_project)"],
               "exposure" => "direct", "timeout" => 600)
    write(joinpath(agent_dir, "mcp.json"), JSON.json(Dict("mcpServers" => Dict("xfa" => xfa))))

    cmd = `$(XfaMCP.pi_path()) --mode rpc --no-session --agent-dir $(agent_dir) --provider faux --model faux-1
           --exclude-tools bash --no-context-files -e $(joinpath(@__DIR__, "faux_model.ts"))`
    pi = open(addenv(Cmd(cmd; dir=context_dir), "PI_OFFLINE" => "1"), "r+")
    println(pi, JSON.json(Dict("type" => "prompt", "message" => "Add foo")))

    # Collect the model's reply, which repeats the tool results
    text = ""
    for line in eachline(pi)
        event = JSON.parse(line)
        if event["type"] == "message_update" && event["assistantMessageEvent"]["type"] == "text_delta"
            text *= event["assistantMessageEvent"]["delta"]
        elseif event["type"] == "agent_settled"
            break
        end
    end
    close(pi.in)
    wait(pi)

    @test startswith(text, "The context loaded successfully")
    @test read(context_path, String) == "@Variable foo -> karabo\"device.property\"\n"
    # Written in place, which pi's sandbox relies on since it binds only the context file
    @test stat(context_path).inode == inode
    rm(dir; recursive=true)
end
