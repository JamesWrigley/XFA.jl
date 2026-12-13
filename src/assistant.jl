# The assistant panel: pi (https://pi.dev) runs on the engine host in a PTY
# over SSH, with XfaMCP as its MCP server, and is drawn with TerminalWidget.
# pi edits the context file itself, and the engine's watcher of the context file
# brings its changes into the editor.

# Write pi's MCP config and start it in the context file's directory. Runs in a
# background task since it goes over SSH.
function start_assistant(client::ClientState, fonts)
    assistant = client.assistant
    info = client.assistant_info
    session = client.ssh_hops[end].session
    # The working directory may be shared, so each user gets their own directory
    shared_dir = joinpath(client.remote_working_dir, "assistant")
    dir = joinpath(shared_dir, session.user)
    agent_dir = joinpath(dir, "agent")
    sessions_dir = joinpath(dir, "sessions")
    tmp_dir = joinpath(dir, "tmp")
    try
        context_path = resolve_context_path(client)
        home = with_sftp(homedir, client)
        # A writable depot in front, for anything xfa-mcp has to compile
        depot_path = join([joinpath(dir, "depot"); info.depots], ":")
        mcp_args = ["--startup-file=no", "--project=$(info.project)", "-m", "XfaMCP", "--assistant-dir=$(dir)",
                    "--worker-project=$(info.project)",
                    ["--webproxy=$(topic)=$(address)" for (topic, address) in info.webproxies]...]
        # Direct exposure declares the tools to the model like built-in ones, and
        # the first validation can take longer than pi's default timeout.
        mcp_config = Dict("mcpServers" => Dict("xfa" => Dict("command" => info.julia, "args" => mcp_args,
                                                             "env" => Dict("JULIA_DEPOT_PATH" => depot_path),
                                                             "exposure" => "direct", "timeout" => 600)))
        system_prompt = replace(read(joinpath(@__DIR__, "assistant_prompt.md"), String),
                                "{{context_path}}" => context_path, "{{context_dir}}" => client.remote_context_dir,
                                "{{engine_dir}}" => client.remote_engine_dir)
        system_prompt_path = joinpath(agent_dir, "system_prompt.md")
        policy_path = joinpath(agent_dir, "xfa_policy.ts")
        with_sftp(client) do sftp
            # Like /tmp, so every user can create their own directory in it
            if !ispath(shared_dir, sftp)
                mkpath(shared_dir, sftp)
                chmod(shared_dir, sftp, 0o1777)
            end
            for path in (agent_dir, sessions_dir, tmp_dir)
                mkpath(path, sftp; mode=0o700)
            end
            open(joinpath(agent_dir, "mcp.json"), sftp; write=true) do f
                write(f, JSON.json(mcp_config))
            end
            open(system_prompt_path, sftp; write=true) do f
                write(f, system_prompt)
            end
            open(policy_path, sftp; write=true) do f
                write(f, read(joinpath(@__DIR__, "assistant_policy.ts")))
            end

            # An API key from settings.toml goes where pi keeps its logins,
            # merged so that logins made with /login are kept. Unlike a
            # command-line flag, other users can't see it with ps.
            assistant_settings = get(load_settings(), "Assistant", nothing)
            if !isnothing(assistant_settings)
                auth_path = joinpath(agent_dir, "auth.json")
                auth = if isfile(auth_path, sftp)
                    JSON.parse(read(auth_path, sftp, String); dicttype=Dict{String, Any})
                else
                    Dict{String, Any}()
                end
                auth[assistant_settings["provider"]] = Dict("type" => "api_key", "key" => assistant_settings["api_key"])
                open(auth_path, sftp; write=true) do f
                    write(f, JSON.json(auth))
                end
                chmod(auth_path, sftp, 0o600)
            end
        end

        # pi, xfa-mcp and the worker share one memory limit. bwrap shows them a
        # read-only root with $HOME hidden, except for the depots and info.paths, and lets them
        # write only to the context file's directory and the assistant directory.
        # It's the directory rather than the file because the GUI saves by
        # renaming a new file over it, which a file bind wouldn't follow. The
        # policy extension narrows pi's own file tools to the context file.
        env = ["HOME" => home, "PATH" => "/usr/bin:/bin", "LANG" => "C.UTF-8", "TERM" => "xterm-256color",
               "COLORTERM" => "truecolor", "TMPDIR" => tmp_dir, "JULIA_DEPOT_PATH" => depot_path,
               "PI_OFFLINE" => "1", "XFA_CONTEXT_PATH" => context_path]
        if !isnothing(info.http_proxy)
            # xfa-mcp reaches the webproxies directly
            no_proxy = join(["localhost"; [HTTP.URI(address).host for address in values(info.webproxies)]], ",")
            append!(env, ["http_proxy" => info.http_proxy, "https_proxy" => info.http_proxy, "no_proxy" => no_proxy])
        end
        args =["systemd-run", "--user", "--scope", "-q", "-p", "MemoryMax=8G", "-p", "MemorySwapMax=0", "--",
                "bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--unshare-pid",
                "--die-with-parent", "--clearenv", "--tmpfs", home,
                collect(Iterators.flatten(("--ro-bind-try", path, path) for path in [info.depots; info.paths]))...,
                "--bind", dir, dir, "--bind", dirname(context_path), dirname(context_path), "--chdir", dirname(context_path),
                collect(Iterators.flatten(("--setenv", key, value) for (key, value) in env))...,
                "--", info.pi, "--agent-dir", agent_dir, "--session-dir", sessions_dir, "--exclude-tools", "bash",
                "--no-context-files", "--no-approve", "--system-prompt", system_prompt_path,
                # Only MCP support and the policy: nothing pi discovers in its agent dir
                "--no-extensions", "--extension", "builtin:mcp", "--extension", policy_path]
        cmd = join(Base.shell_escape.(args), " ")
        cols, rows = 100, 30
        process = open(cmd, session; pty=true, term="xterm-256color", cols, rows)
        assistant.view = TerminalWidget.TermView(process, (cols, rows) -> ssh.change_pty_size(process, cols, rows),
                                                 fonts; cols, rows)
    catch ex
        assistant.error = Util.exception2str(ex, catch_backtrace())
    finally
        assistant.starting = false
    end
end

# Hang up pi, in the background since closing waits for the SSH channel
function stop_assistant(assistant::Assistant)
    view = assistant.view
    assistant.view = nothing
    if !isnothing(view)
        @guiasync close(view)
    end
end

function draw_assistant(client::ClientState)
    assistant = client.assistant
    if !assistant.window_open
        stop_assistant(assistant)
        return
    end

    ig.SetNextWindowSize((800, 600), ig.ImGuiCond_FirstUseEver)
    if @c ig.Begin("Assistant###assistant", &assistant.window_open)
        view = assistant.view
        info = client.assistant_info
        if !isnothing(view)
            if @atomic view.exited
                ig.Text("pi has exited.")
                ig.SameLine()
                # The next frame starts a new one
                if ig.Button("Restart")
                    stop_assistant(assistant)
                end
            end
            TerminalWidget.draw_terminal(view)
        elseif client.embedded_engine
            ig.TextWrapped("The assistant isn't supported with an embedded engine yet.")
        elseif client.status != RemoteStatus_Connected || isnothing(info)
            ig.TextWrapped("Connect to an engine to use the assistant.")
        elseif isnothing(info.pi)
            ig.TextWrapped("XfaMCP isn't installed in the engine's project ($(info.project)), so the assistant can't run.")
        elseif isempty(client.context_path)
            ig.TextWrapped("Load a context to use the assistant.")
        elseif !isempty(assistant.error)
            ig.TextWrapped("Failed to start the assistant:")
            if ig.Button("Retry")
                assistant.error = ""
            end
            ig.TextWrapped(assistant.error)
        elseif assistant.starting
            Spinner("Starting pi...")
        else
            assistant.starting = true
            fonts = state[].terminal_fonts
            @guiasync start_assistant(client, fonts)
        end
    end
    ig.End()
end
