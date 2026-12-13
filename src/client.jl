const BASTION = "bastion.desy.de"
const GATEWAY = "exflgateway.desy.de"
const DISPLAY_JUMP = "max-exfl-display003.desy.de"

# Append a log record, merging it into the last one if it's a repeat
function push_log!(logs::CircularBuffer{Protocol.LogRecord}, record::Protocol.LogRecord)
    if !isempty(logs) && logs[end].key == record.key
        logs[end] = @set record.count = record.count + logs[end].count
    else
        push!(logs, record)
    end
end

function send(client::ClientState, msg::AbstractMessage)
    id = Protocol.client_send(client.websocket, msg)
    client.pending_requests[id] = PendingRequest(typeof(msg), time())
    return id
end

function is_pending(client::ClientState, id::Union{MessageId, Nothing})
    !isnothing(id) && haskey(client.pending_requests, id)
end

# Send a request to the engine with a callback that will be executed when the
# response arrives. Returns the message ID.
function send_with_callback(client::ClientState, msg::AbstractMessage, callback::Function)
    id = send(client, msg)
    client.engine_request_callbacks[id] = callback
    return id
end

function peekall(buffer::IOBuffer)
    return String(take!(copy(buffer)))
end

# Try connecting to the SSH port with a 1s timeout; used to detect whether we
# can skip bastion/gateway jumps. Some hosts answer pings but firewall SSH.
function is_directly_reachable(address::AbstractString)
    sock = Sockets.TCPSocket()
    timer = Timer(_ -> close(sock), 1)
    try
        Sockets.connect(sock, address, 22)
        # A timed-out connect returns normally with the socket closed
        isopen(sock)
    catch
        false
    finally
        close(timer)
        close(sock)
    end
end

# The jump hosts needed to reach `address` from this machine. Blocks for up to
# 1s on the reachability check.
function default_jump_hops(address::AbstractString)
    address = last(split(address, "@"))
    hops = String[]

    if endswith(address, ".desy.de") && address != GATEWAY && address != BASTION && !is_directly_reachable(address)
        local_host = first(split(gethostname(), "."))
        if startswith(local_host, "max-exfl-display") && local_host != first(split(DISPLAY_JUMP, "."))
            push!(hops, DISPLAY_JUMP)
        else
            push!(hops, BASTION)
            # Maxwell nodes (max-*) are reachable from bastion, the online cluster
            # needs the gateway hop too.
            if !startswith(address, "max-")
                push!(hops, GATEWAY)
            end
        end
    end

    return hops
end

function detect_jump_hops(state::GuiState)
    address = state.address
    hops = default_jump_hops(address)

    @lock state begin
        state.detecting_jump_hops = false
        # Drop the result if the address was edited in the meantime, the GUI
        # will start a new detection.
        if state.address == address
            state.jump_hops = hops
        end
    end
end

# Split an optional `user@` prefix off an address
function split_user(address)
    if occursin("@", address)
        user, host = split(address, "@")
        return String(user), String(host)
    else
        return nothing, address
    end
end

function ssh_initialize(state::GuiState)
    client = state.client
    client.status = RemoteStatus_Connecting
    user, address = split_user(state.address)

    for hop in state.jump_hops
        if !isempty(hop)
            hop_user, hop_address = split_user(hop)
            push!(client.ssh_hops, SshState(; address=hop_address, user=hop_user))
        end
    end

    # This is the blocking SSH session used for SFTP
    push!(client.ssh_hops, SshState(; address, user))
    # And this is the regular, non-blocking SSH session
    push!(client.ssh_hops, SshState(; address, user))

    # Start by initializing the first hop
    ssh_initialize_hop(state, 1, user)
end

# Pin the SSH sessions' tasks to thread 1, which runs the libuv event loop, so
# their hand-offs with libuv don't wake other threads.
ssh_pin_tid() = 1

function ssh_open_session(client::ClientState, hop_idx, user)
    ssh_state = client.ssh_hops[hop_idx]
    forwarder_idx = findlast(x -> !isnothing(x.forwarder), client.ssh_hops)

    if !isnothing(forwarder_idx) # hop_idx > firstindex(client.ssh_hops)
        # Connect to the forwarded port 22
        forwarder = client.ssh_hops[forwarder_idx].forwarder
        session = ssh.Session(forwarder.localinterface, forwarder.localport;
                               user, pin_tid=ssh_pin_tid())

        # Reset the host so that GSSAPI auth works
        session.host = ssh_state.address

        return session
    else
        return ssh.Session(ssh_state.address, ssh_state.port;
                           user, pin_tid=ssh_pin_tid())
    end
end

function ssh_initialize_hop(state, hop_idx, user)
    client = state.client
    # Hops without an explicit user inherit the previous hop's
    if !isnothing(client.ssh_hops[hop_idx].user)
        user = client.ssh_hops[hop_idx].user
    end
    client.ssh_hops[hop_idx].session = ssh_open_session(client, hop_idx, user)

    ssh_authenticate_hop(state, hop_idx)
end

# Authenticate with GSSAPI, or `password` if the server asks for one and it's
# been entered already.
function ssh_authenticate_noninteractive(session, password)
    status = ssh.authenticate(session; throw=false)
    if status == ssh.AuthMethod_Password && !isempty(password)
        status = ssh.authenticate(session; password, throw=false)
    end

    return status
end

# Replace a dropped SFTP session. The SFTP hop is behind the bastion's 2FA so it
# only ever needs GSSAPI or the password the user already entered.
function reconnect_sftp(client::ClientState)
    hop_idx = lastindex(client.ssh_hops) - 1
    ssh_state = client.ssh_hops[hop_idx]
    user = ssh_state.session.user
    close(ssh_state.session)

    session = ssh_open_session(client, hop_idx, user)
    ssh_state.session = session
    status = ssh_authenticate_noninteractive(session, ssh_state.password[])
    if status != ssh.AuthStatus_Success
        error("Couldn't re-authenticate the SFTP session to $(ssh_state.address): $(status)")
    end

    client.sftp = ssh.SftpSession(session)
    @info "Reconnected the SFTP session to $(ssh_state.address)"
end

# Call `f(sftp)`, reconnecting and retrying once if the SFTP connection has
# dropped.
function with_sftp(f, client::ClientState)
    @lock client.ssh_hops[end - 1] begin
        if !ssh.isconnected(client.sftp.session)
            reconnect_sftp(client)
        end

        try
            return f(client.sftp)
        catch
            if ssh.isconnected(client.sftp.session)
                rethrow()
            end
        end

        reconnect_sftp(client)
        return f(client.sftp)
    end
end

function ssh_fully_authenticated(client::ClientState)
    hops = client.ssh_hops
    return !isempty(hops) && all([hop.auth_state == ssh.AuthStatus_Success for hop in hops])
end

function ssh_authenticate_hop(state::GuiState, hop_idx)
    client = state.client
    ssh_state = client.ssh_hops[hop_idx]
    session = ssh_state.session
    auth_method = ssh_state.auth_method

    ssh_state.auth_state = :authenticating

    new_auth_state = if hop_idx == lastindex(client.ssh_hops) && isnothing(auth_method)
        # The last hop is the same host as the SFTP hop, so reuse its credentials
        ssh_authenticate_noninteractive(session, client.ssh_hops[end - 1].password[])
    elseif auth_method == ssh.AuthMethod_Password
        ssh.authenticate(session; password=ssh_state.password[], throw=false)
    elseif auth_method == ssh.AuthMethod_Interactive
        kbdint_answers = [prompt.answer for prompt in ssh_state.kbdint_prompts]

        ssh.authenticate(session; kbdint_answers, throw=false)
    else
        ssh.authenticate(session; throw=false)
    end

    # If we're doing interactive auth and the server asks more questions then we
    # update the prompts.
    if new_auth_state == ssh.AuthMethod_Interactive
        update_auth_prompts(ssh_state)
    end

    # At this point we're done handling the response from the server so update
    # the state for the GUI.
    if new_auth_state isa ssh.AuthMethod
        ssh_state.auth_method = new_auth_state
        ssh_state.auth_state = nothing
    elseif new_auth_state isa ssh.AuthStatus
        ssh_state.auth_state = new_auth_state
    elseif new_auth_state isa ssh.KnownHosts
        ssh_state.auth_state = new_auth_state
    else
        @error "Unsupported result from ssh.authenticate(): $(new_auth_state)"
    end

    if new_auth_state == ssh.AuthStatus_Success
        last_idx = lastindex(client.ssh_hops)
        sftp_idx = last_idx - 1

        if hop_idx == last_idx
            # If we're the last hop in the SSH chain and authentication succeeded, start
            # the engine too.
            initialize_engine(state)
        else
            next_hop = client.ssh_hops[hop_idx + 1]
            next_hop.auth_state = :connecting

            if hop_idx < sftp_idx
                # If we haven't gotten to the final node yet, create a forwarder
                localport = getavailableport(1332; interface=Sockets.localhost)
                ssh_state.forwarder = ssh.Forwarder(session, localport,
                                                    next_hop.address, next_hop.port;
                                                    localinterface=Sockets.localhost)
            elseif hop_idx == sftp_idx
                # If we're at the SFTP hop then we can create an SFTP session
                client.sftp = ssh.SftpSession(session)
            end

            ssh_initialize_hop(state, hop_idx + 1, session.user)
        end
    end
end

function update_auth_prompts(ssh_state)
    session = ssh_state.session
    prompts = ssh.userauth_kbdint_getprompts(session)

    ssh_state.kbdint_prompts = [KbdintPromptState(prompt.msg, prompt.display, "") for prompt in prompts]
end

function auth_supported(auth_method)
    if auth_method in (ssh.AuthMethod_Password, ssh.AuthMethod_Interactive)
        true
    elseif auth_method == ssh.AuthMethod_GSSAPI_MIC
        ssh.Gssapi.isavailable()
    else
        false
    end
end

# The sources of the package at `dir` that differ from HEAD, staged or not, as
# paths relative to `dir`. Untracked files aren't included.
function changed_sources(dir)
    repo = LibGit2.GitRepoExt(dir)
    # The default flags would also report untracked files
    status = LibGit2.GitStatus(repo; status_opts=LibGit2.StatusOptions(; flags=0))
    # Status paths are relative to the repository
    prefix = normpath(joinpath(relpath(dir, LibGit2.workdir(repo)), "src")) * "/"

    sources = String[]
    try
        for i in 1:length(status)
            entry = status[i]
            delta = entry.index_to_workdir == C_NULL ? entry.head_to_index : entry.index_to_workdir
            path = unsafe_string(unsafe_load(delta).new_file.path)
            if startswith(path, prefix)
                push!(sources, joinpath("src", chopprefix(path, prefix)))
            end
        end
    finally
        close(status)
        close(repo)
    end

    return sources
end

function sync_files()
    client = state[].client
    if client.embedded_engine
        return
    end

    client.syncing = true
    try
        synced = 0
        for (local_dir, remote_dir) in ((pkgdir(XfaEngine), client.remote_engine_dir),
                                        (pkgdir(XfaContext), client.remote_context_dir))
            for path in changed_sources(local_dir)
                local_path = joinpath(local_dir, path)
                # Deleted files are in the diff too, there's nothing to send for them
                if !isfile(local_path)
                    continue
                end

                # Note that we read `local_path` before opening the remote path.
                # This to avoid the file getting truncated by `open(; write=true)`
                # if we're SSH'ing locally.
                data = read(local_path)
                with_sftp(client) do sftp
                    open(joinpath(remote_dir, path), sftp; write=true) do f
                        write(f, data)
                    end
                end
                synced += 1
            end
        end

        if synced == 0
            @info "No files to sync"
        else
            @info "Synced $(synced) file(s) to the engine"
        end
    finally
        client.syncing = false
    end
end


function initialize_engine(state)
    client = state.client
    client.status = RemoteStatus_Connecting
    is_local = client.embedded_engine || state.address == "localhost"

    julia_module_prefix = if is_local
        "true"
    else
        "source /etc/profile.d/modules.sh; SASE=0 module load $(state.julia_module) > /dev/null 2>&1"
    end

    bootstrap_process = nothing

    try
        if client.embedded_engine
            client.engine = XfaEngine.main(; wait=false)
        else
            address = state.address
            ssh_state = client.ssh_hops[end]
            session = ssh_state.session

            working_dir = is_local ? pwd() : state.engine_working_dir
            remote_working_dir = if working_dir == "~" || startswith(working_dir, "~/")
                homedir(client.sftp) * working_dir[2:end]
            else
                working_dir
            end
            client.remote_working_dir = remote_working_dir
            bootstrap_jl = joinpath(remote_working_dir, "bootstrap.jl")
            code = read(joinpath(@__DIR__, "bootstrap.jl"))

            mkpath(dirname(bootstrap_jl), client.sftp)
            open(bootstrap_jl, client.sftp; write=true) do f
                write(f, code)
            end

            bootstrap_env = Dict("XFA_WORKING_DIR" => remote_working_dir)
            bootstrap_env_str = join(["$(key)=$(value)" for (key, value) in bootstrap_env], " ")
            project_arg = if isempty(state.engine_environment)
                ""
            else
                "--project=$(state.engine_environment)"
            end
            bootstrap_cmd = "$(bootstrap_env_str) bash -c '$(julia_module_prefix); julia $(project_arg) --color=no $(bootstrap_jl)'"
            bootstrap_process = run(bootstrap_cmd, session; wait=false)

            while !process_exited(bootstrap_process)
                client.cmd_output = String(copy(bootstrap_process.out))
                sleep(0.5)
            end
            client.cmd_output = String(copy(bootstrap_process.out))

            # Read the worker info
            output = client.cmd_output
            find_start = findfirst(">>>", output)
            if isnothing(find_start)
                error("Empty output from bootstrap command")
            end
            find_end = findfirst("<<<", output)
            if isnothing(find_end)
                error("Couldn't read worker info from bootstrap command")
            end

            toml_str = output[find_start.stop + 1:find_end.start - 1]
            worker_info = TOML.parse(toml_str)
            client.worker_info = worker_info

            ws_port = worker_info["1"]["websocket-port"]
            bridge_port = worker_info["1"]["karabo-bridge-port"]

            local_ws_port = getavailableport(ws_port; interface=Sockets.localhost)
            client.ws_forwarder = ssh.Forwarder(session, local_ws_port, ssh_state.address, ws_port;
                                                localinterface=Sockets.localhost)
        end

        @guiasync handle_server(state)
    catch ex
        output_str = if isnothing(bootstrap_process)
            ""
        else
            "Command output:\n" * String(copy(bootstrap_process.out)) * "\n\n"
        end

        backtrace = Util.exception2str(ex, catch_backtrace())
        full_error = output_str * "Exception:\n" * backtrace

        client.last_error = full_error
        client.status = RemoteStatus_Error
    end
end

function connect_engine()
    client = state[].client
    if client.embedded_engine
        initialize_engine(state[])
    else
        ssh_initialize(state[])
    end
end

function disconnect_engine(state, shutdown_engine)
    client = state.client
    client.status = RemoteStatus_Disconnecting

    if shutdown_engine && !isnothing(client.websocket)
        if !WebSockets.isclosed(client.websocket)
            send(client, Shutdown())
        end

        # Wait for the websocket to be closed before killing the connection
        timedwait(() -> WebSockets.isclosed(client.websocket), 10)
    end

    if client.embedded_engine
        rm("worker-info.toml"; force=true)
    end

    close(state.client)
    # Swap under the GuiState lock only, so the render loop doesn't lock the old
    # client and unlock the new one. lock(state) would take the old client's lock
    # and release the new one's, so we take state.lock directly.
    new_client = ClientState(load_settings())
    @lock state.lock setfield!(state, :client, new_client)
end

# Restart the engine by shutting it down, waiting for it to die, and then
# re-initializing it. The SSH session is kept alive.
function restart_engine(state)
    client = state.client
    if client.status ∉ (RemoteStatus_Connected, RemoteStatus_Initializing)
        @warn "The engine has status $(client.status), it's not valid to restart in that state"
        return
    end

    client.status = RemoteStatus_Disconnecting

    # Send the shutdown message
    if !isnothing(client.websocket) && !WebSockets.isclosed(client.websocket)
        send(client, Shutdown())
        timedwait(() -> WebSockets.isclosed(client.websocket), 10)
    end

    # Wait for the engine process to die
    pid = Int(client.worker_info["1"]["pid"])
    if client.embedded_engine
        if !isnothing(client.engine)
            notify(client.engine.stop_event)
            wait(client.engine.stop_task)
        end
        rm("worker-info.toml"; force=true)
    else
        session = client.ssh_hops[end].session
        run("for i in \$(seq 1 20); do kill -0 $(pid) 2>/dev/null || break; sleep 0.5; done", session; wait=true)
    end

    # Close the websocket and forwarder but keep SSH alive
    if !isnothing(client.websocket)
        close(client.websocket)
    end
    if !isnothing(client.ws_forwarder)
        close(client.ws_forwarder)
    end

    client.websocket = nothing
    client.ws_forwarder = nothing
    client.worker_info = Dict()
    client.engine = nothing
    @lock client.lock empty!(client.variable_data)

    # Re-initialize the engine
    initialize_engine(state)
end

# 32-bit hash for ImPlot drag-tool ids, whose id parameter is a C int. Node
# editor ids use hash() directly (a Csize_t-width, content-derived id).
int32_hash(x, y) = reinterpret(Cint, crc32c(y, crc32c(x)))

# Add a subvariable of `var_name` to its node: a plain output pin, or a
# postprocessor entry with its own parameters. `node_name` is the node the pin
# lives on, which for a group variable is the group.
function add_subvariable!(node, ctx_info, node_name, var_name, subvar, pp_names)
    subvar_id = hash("$(var_name).outputs.$(subvar)")
    if subvar in pp_names
        pp_prefix = "$(subvar)."
        pp_params = Dict{String, Any}()
        for (param_name, param) in ctx_info["parameters"]
            field = chopprefix(param_name, pp_prefix)
            # A dotted remainder belongs to a postprocessor chained onto this one
            if startswith(param_name, pp_prefix) && !occursin('.', field)
                pp_params[field] = param
            end
        end
        push!(node["postprocessors"], PostprocessorInfo(;
            id = subvar_id,
            name = subvar,
            var_name,
            var_postprocessors = pp_names,
            display_name = chopprefix(subvar, "$(node_name)."),
            tree_id_suffix = "###pp_$(subvar)",
            plot_id = "Plot##pp_plot_$(subvar)",
            params = pp_params,
            origin = ctx_info["postprocessor_origins"][subvar],
        ))
    else
        push!(node["outputs"], OutputPin(subvar_id, chopprefix(subvar, "$(node_name)."), true))
    end
    return subvar_id
end

function build_context_state(state, ctx_info)
    ctx_state = Dict{String, Any}()
    # Drop all per-widget editing state so freshly-loaded parameter values
    # overwrite anything the user had typed but not committed.
    empty!(state.client.parameter_states)
    empty!(state.client.karabo_dep_states)
    empty!(state.client.dep_text_states)
    empty!(state.client.ne_dep_pins)
    empty!(state.client.ne_output_pins)
    empty!(state.client.pending_nodes)
    empty!(safe_input_text_cache)

    group_names = Set(ctx_info["groups"])
    is_group_var(name) = any(startswith(name, "$(g).") for g in group_names)
    group_of(name) = first(g for g in group_names if startswith(name, "$(g)."))

    postprocessors_info = get(ctx_info, "postprocessors", Dict{String, Vector{String}}())
    # Parameters overlaid on a plot are edited there, so nodes don't show them
    displayed = Set{String}(Iterators.flatten(values(ctx_info["displays"])))

    # Build regular (non-group) variable nodes
    for (name, deps) in ctx_info["dag"]
        if is_group_var(name)
            continue
        end

        ctx_state[name] = Dict{String, Any}("id" => hash(name))

        ctx_state[name]["dependencies"] = []
        ctx_state[name]["outputs"] = []
        ctx_state[name]["postprocessors"] = []
        ctx_state[name]["type"] = :variable
        ctx_state[name]["origin"] = ctx_info["origins"][name]
        ctx_state[name]["draw_parameters"] = true

        for (arg_name, dep) in deps
            attr_id = hash("$(name).dependencies.$(arg_name => dep)")
            push!(ctx_state[name]["dependencies"], DependencyPin(; id=attr_id, arg_name, dep))
            if dep isa Dependency
                state.client.ne_dep_pins[attr_id] = DepPinInfo(name, arg_name, name, dep)
            end
        end

        # The variable itself is always the first output
        output_id = hash("$(name).outputs.")
        push!(ctx_state[name]["outputs"], OutputPin(output_id, ""))
        state.client.ne_output_pins[output_id] = OutputPinInfo(name, name)

        pp_names = get(postprocessors_info, name, String[])
        for subvar in ctx_info["subvariables"][name]
            subvar_id = add_subvariable!(ctx_state[name], ctx_info, name, name, subvar, pp_names)
            state.client.ne_output_pins[subvar_id] = OutputPinInfo(name, subvar)
        end

        # Its @parameter's. A dotted remainder belongs to a postprocessor, which
        # draws it in its own tree.
        params = Dict{String, Any}()
        for (param_name, param) in ctx_info["parameters"]
            field = chopprefix(param_name, "$(name).")
            if startswith(param_name, "$(name).") && !occursin('.', field) && param_name ∉ displayed
                params[field] = param
            end
        end
        if !isempty(params)
            ctx_state[name]["parameters"] = params
        end
    end

    # Build group nodes with member variables folded in as inputs/outputs
    for name in ctx_info["groups"]
        group_filter = startswith("$(name).")

        ctx_state[name] = Dict{String, Any}("id" => hash(name))
        ctx_state[name]["dependencies"] = []
        ctx_state[name]["outputs"] = []
        ctx_state[name]["postprocessors"] = []
        ctx_state[name]["type"] = :group
        ctx_state[name]["origin"] = ctx_info["origins"][name]
        ctx_state[name]["draw_parameters"] = true
        ctx_state[name]["links"] = LinkInfo[]
        ctx_state[name]["parameters"] = Dict{String, Any}()
        ctx_state[name]["displayables"] = Dict{String, Any}(chopprefix(d_name, "$(name).") => d
                                                            for (d_name, d) in ctx_info["displayables"]
                                                            if group_filter(d_name))
        ctx_state[name]["callbacks"] = OrderedDict{String, String}(cb_name => title
                                                                   for (cb_name, title) in ctx_info["callbacks"]
                                                                   if group_filter(cb_name))

        group_param_args = get(ctx_info, "group_parameter_args", Dict{String, Dict{String, String}}())

        # Add Parameter{Dependency} fields of the group struct as inputs. Member
        # variable dependencies that don't bind to a group field are excluded:
        # they're either group-internal references or static (and editable via
        # parameters).
        dep_param_names = Set{String}()
        seen_field_names = Set{String}()
        for (var_name, deps) in ctx_info["dag"]
            if !group_filter(var_name)
                continue
            end

            for (arg_name, dep) in deps
                field_name = get(get(group_param_args, var_name, Dict{String, String}()), arg_name, nothing)
                if isnothing(field_name)
                    continue
                end
                if field_name in seen_field_names
                    continue
                end
                push!(seen_field_names, field_name)
                attr_id = hash("$(var_name).dependencies.$(arg_name => dep)")
                push!(ctx_state[name]["dependencies"],
                      DependencyPin(; id=attr_id, arg_name, dep, field=field_name,
                                    optional=ctx_info["parameters"]["$(name).$(field_name)"].optional))
                push!(dep_param_names, field_name)
                # The group's kwarg is what gets rewritten, not the member
                # variable's argument.
                if dep isa Dependency
                    state.client.ne_dep_pins[attr_id] = DepPinInfo(name, field_name, var_name, dep)
                end
            end
        end

        # Add group inputs as outputs
        inputs = filter(group_filter, keys(ctx_info["inputs"]))
        for input_name in inputs
            stripped_name = chopprefix(input_name, "$(name).")
            push!(ctx_state[name]["outputs"], OutputPin(hash(input_name), stripped_name))
        end

        # Add group variables from the DAG as outputs
        for (var_name, _) in ctx_info["dag"]
            if !group_filter(var_name)
                continue
            end
            stripped_name = chopprefix(var_name, "$(name).")

            # The variable itself
            attr_id = hash("$(var_name).outputs.")
            push!(ctx_state[name]["outputs"], OutputPin(attr_id, stripped_name))
            state.client.ne_output_pins[attr_id] = OutputPinInfo(var_name, var_name)

            # Its subvariables
            pp_names = get(postprocessors_info, var_name, String[])
            for subvar in ctx_info["subvariables"][var_name]
                subvar_id = add_subvariable!(ctx_state[name], ctx_info, name, var_name, subvar, pp_names)
                state.client.ne_output_pins[subvar_id] = OutputPinInfo(var_name, subvar)
            end
        end

        for (param_name, param) in ctx_info["parameters"]
            if !group_filter(param_name) || param_name in displayed
                continue
            end

            stripped_name = chopprefix(param_name, "$(name).")
            if stripped_name in dep_param_names
                # Already shown as a dependency input
                continue
            end

            # Drawn in the postprocessor's own tree
            if any(pp -> startswith(param_name, "$(pp.name)."), ctx_state[name]["postprocessors"])
                continue
            end

            if param isa Parameter{Dependency} && param.optional
                # An unwired optional dependency is absent from the DAG, but it
                # still gets a pin so a link can be dragged onto it.
                attr_id = hash("$(name).dependencies.$(stripped_name)")
                dep = Dependency("")
                # The member variable consuming the field, for the cycle check
                # when a link is dropped on the pin.
                owner = name
                for (var_name, mapping) in group_param_args
                    if group_filter(var_name) && stripped_name in values(mapping)
                        owner = var_name
                        break
                    end
                end
                push!(ctx_state[name]["dependencies"],
                      DependencyPin(; id=attr_id, arg_name=stripped_name, dep, field=stripped_name, optional=true))
                state.client.ne_dep_pins[attr_id] = DepPinInfo(name, stripped_name, owner, dep)
            else
                ctx_state[name]["parameters"][stripped_name] = param
            end
        end
    end

    for name in keys(ctx_info["inputs"])
        # Inputs that are part of groups will have been added before
        if any(startswith(name, "$(group).") for group in ctx_info["groups"])
            continue
        end

        if !haskey(ctx_info, name)
            ctx_state[name] = Dict{String, Any}("id" => hash(name))
            ctx_state[name]["dependencies"] = []
            ctx_state[name]["outputs"] = [OutputPin(hash(name), name)]
            ctx_state[name]["type"] = :input
            ctx_state[name]["links"] = LinkInfo[]
        end
    end

    node_dag = Dict(name => String[] for name in keys(ctx_state))

    # Reverse lookup: (group_name, field_name) -> the single attr_id used as the
    # group's pin for that field. Multiple member-variable deps bound to the
    # same group field collapse to one link.
    group_field_pins = Dict{Tuple{String, String}, UInt}()
    for gname in ctx_info["groups"]
        for pin in ctx_state[gname]["dependencies"]
            group_field_pins[(gname, pin.field)] = pin.id
        end
    end
    group_param_args_all = get(ctx_info, "group_parameter_args", Dict{String, Dict{String, String}}())

    new_links = LinkInfo[]
    seen_link_ids = Set{UInt}()
    for (name, deps) in ctx_info["dag"]
        # Determine which node this variable belongs to
        node_name = is_group_var(name) ? group_of(name) : name

        for (arg_name, dep) in deps
            # Skip deps that weren't added as pins
            if is_group_var(name) && dep isa Dependency && dep.kind == DepKind_Group
                continue
            end

            link_end_id = if is_group_var(name)
                field_name = get(get(group_param_args_all, name, Dict{String, String}()), arg_name, nothing)
                isnothing(field_name) ? nothing : get(group_field_pins, (node_name, field_name), nothing)
            else
                hash("$(name).dependencies.$(arg_name => dep)")
            end
            if isnothing(link_end_id)
                continue
            end

            if dep isa Dependency && dep.kind in (DepKind_Variable, DepKind_Subvariable)
                owner, pin_suffix = dep.kind == DepKind_Variable ? (dep.name, "") : (dep.parent, dep.name)
                link_start_id = hash("$(owner).outputs.$(pin_suffix)")
                dep_node = is_group_var(owner) ? group_of(owner) : owner
                link_id = hash("$(link_start_id)->$(link_end_id)")
                if !(link_id in seen_link_ids)
                    push!(seen_link_ids, link_id)
                    push!(new_links, LinkInfo(link_id, link_start_id, link_end_id, (dep.name, name)))
                end

                if dep_node != node_name
                    push!(node_dag[node_name], dep_node)
                end
            elseif dep isa Dependency && dep.kind == DepKind_Karabo
                input_name = ctx_info["dep_to_input"][dep.name]
                link_start_id = hash(input_name)
                link_id = hash("$(link_start_id)->$(link_end_id)")
                if !(link_id in seen_link_ids)
                    push!(seen_link_ids, link_id)
                    push!(new_links, LinkInfo(link_id, link_start_id, link_end_id, (dep.name, name)))
                end

                input_node_name = split(input_name, ".")[1]
                if input_node_name != node_name
                    push!(node_dag[node_name], input_node_name)
                end
            end
        end

        ctx_state[node_name]["links"] = new_links
    end

    # positions = NetworkLayout.squaregrid(adj_matrix) .* 200
    # positions[node2index[name]]
    new_positions = Dict{String, Point2d}()
    levels = coffman_graham(node_dag)
    for (level, nodes) in levels
        x_pos = level * 400
        for (i, node) in enumerate(nodes)
            new_positions[node] = Point2d(x_pos + i * 300, i * 200)
        end
    end

    state.client.context.node_positions = merge(new_positions, state.client.context.node_positions)

    for var_data in values(ctx_state)
        var_data["renaming"] = false
    end

    # Build variable names list for DepText autocompletion
    var_names = String[]
    for (name, _) in ctx_info["dag"]
        push!(var_names, name)
        for subvar in ctx_info["subvariables"][name]
            push!(var_names, subvar)
        end
    end
    sort!(var_names)
    state.client.variable_names = var_names

    for (param_name, param) in ctx_info["parameters"]
        if param isa Parameter{OptionalDims}
            state.client.parameter_states[param_name] = OptionalDimsState(param)
        end
    end

    # Mirror the engine's parameter dict and @display map onto the client
    # context so plot overlays can look up referenced parameters by name.
    state.client.context.dag = ctx_info["dag"]
    state.client.context.parameters = Dict{String, Parameter}(ctx_info["parameters"])
    state.client.context.displays = Dict{String, Vector{String}}(get(ctx_info, "displays", Dict{String, Vector{String}}()))

    return ctx_state
end

function coffman_graham(dag; W=3)
    order = XfaEngine.Context.topological_sort(dag)
    levels = Dict(0 => String[])
    current_level = 0
    for node in order
        if length(levels[current_level]) < W
            push!(levels[current_level], node)
        else
            current_level += 1
            levels[current_level] = String[node]
        end
    end

    return levels
end

function schema_property_names(schema::AbstractDict)
    props = DeviceProperties()
    collect_properties!(props, "", schema)
    slow_order = sortperm(props.slow.names)
    sorted_slow = PropertyList(props.slow.names[slow_order], props.slow.displayed_names[slow_order],
                               props.slow.descriptions[slow_order], props.slow.value_types[slow_order])
    sorted_fast = Dict{String, PropertyList}()
    for (pipeline, plist) in props.fast
        order = sortperm(plist.names)
        sorted_fast[pipeline] = PropertyList(plist.names[order], plist.displayed_names[order],
                                             plist.descriptions[order], plist.value_types[order])
    end
    return DeviceProperties(sorted_slow, sorted_fast)
end

const NDARRAY_PROPERTIES = ("data", "shape", "type", "isBigEndian")

function collect_properties!(props, prefix, node::AbstractDict, target::PropertyList=props.slow)
    for (key, value) in node
        path = isempty(prefix) ? key : "$(prefix).$(key)"
        if value isa AbstractDict
            if get(value, "nodeType", "") == "Leaf"
                push!(target.names, path)
                push!(target.displayed_names, get(value, "displayedName", ""))
                push!(target.descriptions, get(value, "description", ""))
                push!(target.value_types, get(value, "valueType", ""))
            elseif haskey(value, "noInputShared") && haskey(value, "schema")
                pipeline_props = get!(props.fast, path, PropertyList())
                collect_properties!(props, "", value["schema"], pipeline_props)
            elseif issetequal(keys(value), NDARRAY_PROPERTIES)
                push!(target.names, path)
                push!(target.displayed_names, path)
                push!(target.descriptions, "")
                push!(target.value_types, "NDArray")
            else
                collect_properties!(props, path, value, target)
            end
        end
    end
end

# Store or update a VariableStore for a given variable/subvariable.
function store_variable_data!(client, variable::VariableData)
    data = variable.data
    name = variable.name

    # `nothing` means the engine skipped this train (missing input, failed
    # body, or a variable that opted out by returning nothing). Skip silently.
    if isnothing(data)
        return
    end

    compression_ratio = NaN
    received_bytes = data isa AbstractArray ? sizeof(data) : 0
    if data isa CompressedArray
        # Don't decompress here: the payload is queued onto `store.updates` and
        # draw_plots decompresses only the most recent one, so frames that pile
        # up between renders are dropped before the expensive ZFP decode.
        received_bytes = sizeof(data.data) + (isnothing(data.nonfinite_mask) ? 0 : sizeof(data.nonfinite_mask))
        decompressed_bytes = prod(data.shape) * sizeof(data.original_eltype)
        compression_ratio = decompressed_bytes / received_bytes
    end

    # Unsubscribed array variables arrive as shape-only metadata. We store the
    # ArrayMetadata directly so plot buttons and type labels can read the
    # shape; real data only arrives after the user subscribes by opening a
    # plot. Skip data-flow updates in this path.
    if data isa ArrayMetadata
        if !haskey(client.variable_data, name)
            # The render thread iterates variable_data while holding the lock
            @lock client.lock client.variable_data[name] = VariableStore(; data)
        end
        store = client.variable_data[name]
        store.data = data
        store.type = length(data.size) == 1 ? VariableType_Vector : VariableType_Array
        store.update_rate = variable.update_rate
        store.compression_ratio = compression_ratio
        store.received_bytes = received_bytes
        store.compress = variable.compress
        store.plot_specs = variable.plot_specs
        store.records = variable.records
        return
    end

    if !haskey(client.variable_data, name)
        new_store = if data isa Number
            values = CircularBuffer{Float64}(SCALAR_BUFFER_CAPACITY)
            scalar_history = CircularBuffer{Tuple{Int, Float64}}(SCALAR_BUFFER_CAPACITY)
            VariableStore(; data=values, scalar_history)
        elseif data isa AbstractArray
            VariableStore(; data)
        elseif data isa CompressedArray
            # The buffer is uninitialised, so only decode into it
            VariableStore(; data=ArrayMetadata(data.original_eltype, data.shape),
                          spare_buffer=allocate_array(data))
        else
            @error "Unsupported variable type: $(typeof(data))"
            return
        end
        @lock client.lock client.variable_data[name] = new_store
    end

    store = client.variable_data[name]
    push!(store.updates, variable)
    store.update_rate = variable.update_rate
    store.compression_ratio = compression_ratio
    store.received_bytes = received_bytes
    store.compress = variable.compress
    store.records = variable.records
end

function apply_metadata!(store, variable::VariableData)
    data = variable.data
    name = variable.name
    store.title = if !isnothing(variable.title)
        variable.title
    else
        # An unnamed DimArray has an empty label, which would hide the legend entry
        label = if data isa DimArray
            DD.label(data)
        elseif data isa CompressedArray && !isnothing(data.dims)
            data.dims.name
        else
            ""
        end
        isempty(label) ? name : label
    end
    store.x_axis = variable.x_axis
    store.y_axis = variable.y_axis
    store.unit = variable.unit
    store.bin_resolution = variable.bin_resolution
    store.fixed_aspect = variable.fixed_aspect
    store.plot_type = variable.plot_type
    store.plot_specs = variable.plot_specs

    # Use explicit labels if provided, otherwise derive from DimArray or data type.
    # For 2D+ DimArrays the heatmap maps dim 1 → Y (rows) and dim 2 → X (cols),
    # higher dims are sliced.
    store.xlabel = if !isnothing(variable.xlabel)
        variable.xlabel
    elseif data isa DimArray && ndims(data) >= 2
        DD.label(DD.dims(data)[2])
    elseif data isa DimArray
        DD.label(DD.dims(data)[1])
    elseif data isa CompressedArray && !isnothing(data.dims)
        string(length(data.shape) >= 2 ? data.dims.dim_names[2] : data.dims.dim_names[1])
    elseif data isa Number
        "trainId"
    else
        ""
    end
    store.ylabel = if !isnothing(variable.ylabel)
        variable.ylabel
    elseif data isa DimArray && ndims(data) >= 2
        DD.label(DD.dims(data)[1])
    elseif data isa DimArray
        DD.label(data)
    elseif data isa CompressedArray && !isnothing(data.dims)
        length(data.shape) >= 2 ? string(data.dims.dim_names[1]) : data.dims.name
    else
        ""
    end

    store.type = if data isa Number
        VariableType_Scalar
    elseif data isa AbstractVector
        VariableType_Vector
    elseif data isa AbstractArray
        VariableType_Array
    elseif data isa CompressedArray
        length(data.shape) == 1 ? VariableType_Vector : VariableType_Array
    else
        VariableType_Unknown
    end
end

@enum ParameterOwnerKind ParameterOwner_Group ParameterOwner_Postprocessor ParameterOwner_Global

struct ParameterOwner
    kind::ParameterOwnerKind
    var_name::String
    pp::Maybe{PostprocessorInfo}
    field_name::String
end

# Locate the node that owns a fully-qualified parameter in the loaded context.
# Returns nothing if not found, otherwise a ParameterOwner describing where
# the parameter lives.
function find_parameter_owner(client, param_name::String)
    for (var_name, var_data) in client.context.context_state
        if var_data["type"] === :group
            for (field_name, stored) in var_data["parameters"]
                if stored.name == param_name
                    return ParameterOwner(ParameterOwner_Group, var_name, nothing, field_name)
                end
            end
        end

        # A group's member variables can have postprocessors too
        for pp in get(var_data, "postprocessors", ())
            for (field_name, stored) in pp.params
                if stored.name == param_name
                    return ParameterOwner(ParameterOwner_Postprocessor, var_name, pp, field_name)
                end
            end
        end
    end
    # Top-level `name = Parameter(...)` — present in context.parameters but not
    # nested under any group or postprocessor.
    if haskey(client.context.parameters, param_name) && !occursin('.', param_name)
        return ParameterOwner(ParameterOwner_Global, param_name, nothing, param_name)
    end
    return nothing
end

# Flatten the sources of all the inputs into a single sorted list for
# autocompletion, marking the sources whose name is served by more than one
# topic as ambiguous so that they're completed topic-qualified.
function build_source_list(sources)
    topics = Dict{String, Set{String}}()
    for source in sources
        push!(get!(Set{String}, topics, source.name), source.topic)
    end

    source_list = [SourceInfo(source.topic, source.name, source.class_id,
                              length(topics[source.name]) > 1)
                   for source in unique(sources)]
    return sort!(source_list; by=source -> source.name)
end

function handle_msg(state, msg, replied_to::Union{PendingRequest, Nothing}=nothing)
    client = state.client

    if msg isa Pong
        nothing

    elseif msg isa Stopped
        client.context.pipeline_status = PipelineStatus_Stopped
        # Stats aren't sent while stopped, so the last status would go stale
        client.context.run_status = nothing

    elseif msg isa InputSources
        if !(msg.input_sources isa ExceptionMessage)
            client.sources_by_input = msg.input_sources
            client.source_list = build_source_list(Iterators.flatten(values(msg.input_sources)))

            sources_by_topic = Dict{String, Vector{SourceInfo}}()
            for source in client.source_list
                if !haskey(sources_by_topic, source.topic)
                    sources_by_topic[source.topic] = SourceInfo[]
                end
                push!(sources_by_topic[source.topic], source)
            end
            client.sources_by_topic = sources_by_topic
        end

    elseif msg isa PackageDirs
        client.remote_engine_dir = msg.engine
        client.remote_context_dir = msg.context

    elseif msg isa AssistantInfo
        client.assistant_info = msg

    elseif msg isa AvailableVariables
        if !(msg.variables isa ExceptionMessage)
            client.available_variables = msg.variables
        end

    elseif msg isa AvailableDevices
        trainmatchers = Dict{String, Vector{String}}()
        for device in msg.devices
            if device.class_id == "TrainMatcher"
                push!(get!(Vector{String}, trainmatchers, device.topic), device.name)
            end
        end
        foreach(sort!, values(trainmatchers))

        client.device_list = build_source_list(msg.devices)
        client.trainmatchers = trainmatchers
        client.whitelisted_devices = msg.whitelisted
        client.devices_request_status = RequestStatus_Idle

    elseif msg isa RoutingRules
        client.routing_rules = msg.rules
        client.routing_rules_request_status = RequestStatus_Idle

    elseif msg isa RemapRules
        client.remap_rules = msg.rules

    elseif msg isa DamnitEnabled
        client.damnit_enabled[] = msg.enabled

    elseif msg isa DamnitVariables
        set_damnit_variables!(client.context, msg.entries, msg.saved_outputs)

    elseif msg isa DeviceSchema
        if !(msg.schema isa ExceptionMessage)
            client.source_properties[(msg.topic, msg.name)] = schema_property_names(msg.schema)
        end
        delete!(client.device_schema_requests, (msg.topic, msg.name))

    elseif msg isa DeviceProperty
        nothing

    elseif msg isa ContextInfo
        if msg.info isa Dict
            client.context.context_state = build_context_state(state, msg.info)
            client.context.source = msg.source
            client.context.input_topics = msg.info["input_topics"]
            client.context.variable_postprocessors = msg.info["postprocessors"]

            saveable_outputs = Set{String}(keys(msg.info["dag"]))
            for subvariables in values(msg.info["subvariables"])
                union!(saveable_outputs, subvariables)
            end
            client.context.saveable_outputs = saveable_outputs
            set_damnit_variables!(client.context, msg.info["damnit_entries"], msg.info["saved_outputs"])
            client.context_path = msg.info["path"]
            client.context.context_path = msg.info["path"]

            # Switch to the pipeline tab when connecting to an engine with a context loaded
            if !isnothing(replied_to) && replied_to.msg_type == GetContextInfo
                state.select_tab = MainTab_Pipeline
            end

            @lock client.lock begin
                filter!(kv -> haskey(client.context.context_state, kv.first), client.variable_data)
                filter!(kv -> haskey(client.context.context_state, kv.first), client.variable_logs)
            end

            # The new context has its own inputs, so the sources we complete
            # against have changed.
            get_input_sources(client)

            # A newly loaded context may pull in packages that register more
            # variables, so refresh the add-variable palette.
            get_available_variables(client)
        end

        client.context.pipeline_status = msg.is_running ? PipelineStatus_Started : PipelineStatus_Stopped
    elseif msg isa Protocol.ContextSource
        # Keep the source in sync with the file since edits are applied to it
        client.context.source = msg.source
    elseif msg isa Protocol.LogMessages
        context_state = client.context.context_state
        for record in msg.records
            is_new_error = record.level >= CoreLogging.Error && !msg.replay

            # Group members log under their group's node, and anything without a node goes to the engine logs
            group = first(split(record.variable, '.'))
            node = if haskey(context_state, record.variable)
                record.variable
            elseif haskey(context_state, group)
                group
            else
                ""
            end

            if isempty(node)
                push_log!(client.engine_logs, record)

                # Errors from before we connected aren't new, so we don't switch tabs for them
                if is_new_error
                    state.show_engine_logs = true
                    state.select_tab = MainTab_EngineLogs
                end
            else
                if !haskey(client.variable_logs, node)
                    # The render thread iterates variable_logs while holding the lock
                    @lock client.lock client.variable_logs[node] = VariableLogs()
                end
                logs = client.variable_logs[node]
                push_log!(logs.records, record)
                if is_new_error && !logs.window_open
                    logs.unseen_errors += record.count
                end
            end
        end
    elseif msg isa TrainData
        for variable in msg.variables
            store_variable_data!(client, variable)

            for subvar in values(variable.subvariables)
                store_variable_data!(client, subvar)
            end
        end
    elseif msg isa DisplayableChanged
        group, field = rsplit(msg.displayable.name, '.'; limit=2)
        if haskey(client.context.context_state, group)
            client.context.context_state[group]["displayables"][field] = msg.displayable
        end
    elseif msg isa ParameterChanged
        param = msg.parameter
        # Top-level dict covers globals (which aren't attached to any node).
        # Group/postprocessor params share instances with the node dicts, so
        # the walk below still updates them.
        if haskey(client.context.parameters, param.name)
            client.context.parameters[param.name].value = param.value
        end
        # The same parameter may appear under a node's "parameters" dict (group
        # params) or inside a postprocessor's `params`. Walk every node and
        # update wherever the full name matches.
        for var_data in values(client.context.context_state)
            params = get(var_data, "parameters", nothing)
            if params isa Dict
                for stored in values(params)
                    if stored isa Parameter && stored.name == param.name
                        stored.value = param.value
                    end
                end
            end
            for pp in get(var_data, "postprocessors", ())
                for stored in values(pp.params)
                    if stored isa Parameter && stored.name == param.name
                        stored.value = param.value
                    end
                end
            end
        end

        # An input's configuration changed (trainmatcher, offline run...), so
        # it may be serving a different set of sources now.
        owner = find_parameter_owner(client, param.name)
        if !isnothing(owner) && owner.kind == ParameterOwner_Group &&
           any(startswith(input, "$(owner.var_name).") for input in keys(client.sources_by_input))
            get_input_sources(client)
        end

        if client.pending_parameter_change == param.name
            client.pending_parameter_change = nothing
        end

        if client.pending_source_edit == param.name
            apply_source_edit(state; reload=false) do source
                edit.replace_parameter(source, param.name, param.value, client.context.variable_postprocessors, client.context.dag)
            end
            client.pending_source_edit = nothing
        end
    elseif msg isa Protocol.Record
        # Handled by the callback of request_record
        nothing
    elseif msg isa PipelineStats
        client.context.channel_stats = msg.channel_stats
        client.context.input_rates = msg.input_rates
        client.context.run_status = msg.run_status
    elseif msg isa Ack
        if !isnothing(replied_to) && replied_to.msg_type == Start
            if isnothing(msg.error)
                client.context.pipeline_status = PipelineStatus_Started
            else
                client.context.pipeline_status = PipelineStatus_Stopped
            end
        end

        # On success, pending_parameter_change is cleared when the engine echoes
        # back a ParameterChanged. On failure, no echo will arrive so clear here.
        if !isnothing(replied_to) && replied_to.msg_type == ChangeParameter && !isnothing(msg.error)
            client.pending_parameter_change = nothing
            client.pending_source_edit = nothing
        end
    else
        @warn "Received unsupported message of type '$(typeof(msg))'"
    end
end

function handle_server(state)
    client = state.client
    port = client.embedded_engine ? client.engine.websocket_port : client.ws_forwarder.localport

    # If an SSH tunnel is used it can take a couple of seconds to set up, so we
    # allow multiple attempts.
    max_attempts = 10
    attempts = 0
    while attempts < max_attempts
        try
            # Note that we only support websockets available on localhost, either
            # because the server is running locally or because it's running remotely
            # and we've forwarded the port. Connecting to open servers is not
            # support for the moment. Any HTTP_PROXY from the environment is
            # bypassed since it can't reach localhost.
            WebSockets.open("ws://localhost:$(port)"; suppress_close_error=true, proxy=nothing,
                            maxframesize=Protocol.MAX_FRAME_SIZE) do ws
                client.websocket = ws

                # The first message we receive is our client ID
                id = WebSockets.receive(ws)
                client.client_id = id

                client.status = RemoteStatus_Connected
                @guiasync check_context_path(client)
                send(client, GetPackageDirs())
                send(client, GetAssistantInfo())
                get_input_sources(client)
                get_available_variables(client)
                get_devices(client)
                get_routing_rules(client)
                send(client, GetRemapRules())
                send(client, GetDamnitEnabled())
                send(client, GetContextInfo())

                for msg_bytes in ws
                    envelope = Protocol.decode(msg_bytes)

                    replied_to = if !isnothing(envelope.reply_to)
                        pop!(client.pending_requests, envelope.reply_to, nothing)
                    else
                        nothing
                    end

                    callback = if !isnothing(envelope.reply_to)
                        pop!(client.engine_request_callbacks, envelope.reply_to, nothing)
                    else
                        nothing
                    end

                    try
                        @invokelatest handle_msg(state, envelope.msg, replied_to)
                        if !isnothing(callback)
                            @invokelatest callback(envelope.msg)
                        end
                    catch ex
                        @error "Error handling message!" exception=(ex, catch_backtrace())
                    end
                end

                @info "Connection to server closed ❌"
            end

            # Break from the attempt-retry loop after the connection has been
            # closed normally.
            break
        catch ex
            # If the client was already connected then we don't try again
            if !isnothing(client.websocket)
                @error "Client websocket loop exited with exception" exception=(ex, catch_backtrace())
                break
            end

            # If the port is not bound yet (e.g. if the SSH tunnel hasn't been
            # set up), we allow it to fail and retry.
            if ex isa HTTP.ConnectError
                attempts += 1
                @warn "Connection to server attempt $(attempts) failed..."
                sleep(2)
            else
                client.last_error = Util.exception2str(ex, catch_backtrace())
                client.status = RemoteStatus_Error
            end
        end
    end

    # If we've reached the maximum possible number of attempts, error out
    if client.status != RemoteStatus_Connected && attempts == max_attempts
        client.last_error = "Connection to server failed after $(attempts) attempts."
        client.status = RemoteStatus_Error

        # Call the shutdown function to ensure that the tunnel is killed too
        disconnect_engine(state, false)
    elseif client.status != RemoteStatus_Disconnecting
        # Otherwise we've disconnected normally. Don't overwrite
        # RemoteStatus_Disconnecting since disconnect_engine() manages
        # that transition.
        client.status = RemoteStatus_Unconnected
    end
end

function get_input_sources(client)
    send(client, GetInputSources())
end

function get_available_variables(client)
    send(client, GetVariables())
end

function get_devices(client)
    send(client, GetDevices())
    client.devices_request_status = RequestStatus_Waiting
end

function get_routing_rules(client)
    send(client, GetRoutingRules())
    client.routing_rules_request_status = RequestStatus_Waiting
end

# Returns (topic, device, classId) for the device referenced by `source`, or
# ("", device, "") if the device isn't reported by any input.
function source_device_info(client::ClientState, source::String)
    sep = find_separator(source)
    head = isnothing(sep) ? source : source[1:sep-1]
    topic_hint, device = split_topic(head)

    idx = findfirst(client.source_list) do known
        known.name == device && (isempty(topic_hint) || known.topic == topic_hint)
    end
    if isnothing(idx)
        return topic_hint, device, ""
    else
        known = client.source_list[idx]
        return known.topic, device, known.class_id
    end
end

source_device_class(client::ClientState, source::String) = source_device_info(client, source)[3]

# Apply a single rule to `source`. Returns the rewritten string, or nothing
# if the rule's source/device_class regexes don't both match.
# Returns (rewritten, pending). `rewritten` is the new source if the rule
# matched and produced a result, else nothing. `pending` is a request ID if
# the rule needs an in-flight device-property lookup to resolve.
function apply_remap_rule(client::ClientState, rule::RemapRule, source,
                          topic, device, device_class, property_ref::Ref{Any})
    if !occursin(Regex(rule.device_class), device_class)
        return nothing, nothing
    end

    pattern = Regex(rule.source)
    if !occursin(pattern, source)
        return nothing, nothing
    end

    return apply_remap_rule(Val(rule.kind), client, rule, source, topic, device, pattern, property_ref)
end

apply_remap_rule(::Val{RemapKind_Simple}, client, rule, source, topic, device, pattern, property_ref) =
    replace(source, pattern => SubstitutionString(rule.replacement)), nothing

# Rewrite `dev:output[prop]` to `<output>[prop]@dev:output`, where `<output>`
# is the device's `outputSource` property. Returns a pending request ID instead
# of a rewrite while the lookup is in flight; the response callback writes the
# value into `property_ref`.
function apply_remap_rule(::Val{RemapKind_Proxy}, client::ClientState, rule, source,
                          topic, device, pattern, property_ref::Ref{Any})
    if isnothing(property_ref[])
        id = send_with_callback(
            client, GetDeviceProperty(topic, device, "outputSource"),
            msg -> property_ref[] = msg.value)
        return nothing, id
    end

    value = property_ref[]
    if !(value isa AbstractString) || isempty(value)
        return nothing, nothing
    end

    bracket = findfirst('[', source)
    if isnothing(bracket)
        return nothing, nothing
    end

    proxied_source = string(value, source[bracket:end], "@", source[1:bracket-1])

    return proxied_source, nothing
end

# Walks the remap rules in order, applying every rule that matches
# cumulatively. Returns (source, pending); if pending is non-nothing the
# caller should wait for that request before re-running the remap. Proxy
# rules deposit the looked-up property value into `property_ref`.
function remap_source(client::ClientState, source::String, property_ref::Ref{Any})
    topic, device, device_class = source_device_info(client, source)
    for rule in client.remap_rules
        result, pending = apply_remap_rule(client, rule, source, topic, device, device_class,
                                           property_ref)
        if !isnothing(pending)
            return source, pending
        end
        if !isnothing(result)
            source = result
        end
    end
    return source, nothing
end

# Whether `property` is usable with `source`, given the device's schema property
# `names`. A property is valid if it's in the schema, or if it's what a schema
# property becomes once the remap rules run: committed sources store the
# remapped form, which never appears in the schema itself.
function karabo_property_valid(client::ClientState, source::AbstractString, property::AbstractString, names)
    if property in names
        return true
    end

    topic, device, device_class = source_device_info(client, source)
    rules = filter(rule -> rule.kind == RemapKind_Simple, client.remap_rules)
    target = karabo_dep_string(nothing, source, property)

    for name in names
        remapped = karabo_dep_string(nothing, source, name)
        for rule in rules
            result, _ = apply_remap_rule(client, rule, remapped, topic, device, device_class,
                                         Ref{Any}(nothing))
            if !isnothing(result)
                remapped = result
            end
        end
        if remapped == target
            return true
        end
    end

    return false
end

# Resolve the context path the same way the engine does, relative to its
# working directory.
function resolve_context_path(client)
    path = client.context_path
    if client.embedded_engine
        abspath(expanduser(path))
    elseif path == "~" || startswith(path, "~/")
        with_sftp(homedir, client) * path[2:end]
    else
        joinpath(client.remote_working_dir, path)
    end
end

function check_context_path(client)
    path = client.context_path
    valid = if isempty(path)
        false
    elseif client.embedded_engine
        isfile(resolve_context_path(client))
    else
        resolved = resolve_context_path(client)
        with_sftp(sftp -> isfile(resolved, sftp), client)
    end

    # The path may have been edited again while we were checking
    if path == client.context_path
        client.context_path_valid = valid
    end
end

# Write the default context to the context path, or to context.jl in the
# engine working directory if no path is set.
function initialize_context_file(client)
    path = resolve_context_path(client)

    if isempty(client.context_path)
        path = joinpath(path, "context.jl")
        client.context_path = path
    end

    code = read(joinpath(@__DIR__, "default_context.jl"))
    if client.embedded_engine
        if isfile(path)
            @warn "Not overwriting existing context file" path
        else
            mkpath(dirname(path))
            write(path, code)
            chmod(path, 0o666)
        end
    else
        with_sftp(client) do sftp
            if isfile(path, sftp)
                @warn "Not overwriting existing context file" path
            else
                mkpath(dirname(path), sftp)
                open(path, sftp; write=true) do f
                    write(f, code)
                end
                chmod(path, sftp, 0o666)
            end
        end
    end

    check_context_path(client)
end

function load_context(state)
    client = state.client
    # Set before sending, since a fast reply could otherwise be overwritten
    client.context.pipeline_status = PipelineStatus_LoadingContext
    send(client, LoadContext(client.context_path))
end

function revise_engine(state)
    client = state.client
    if client.status == RemoteStatus_Connected && !isnothing(client.websocket)
        send(client, ReviseCode())
    end
end

function change_parameter(param::Parameter)
    client = state[].client
    send(client, ChangeParameter(param))
    client.pending_parameter_change = param.name
end

function invoke_callback(name::String)
    client = state[].client
    client.callback_requests[name] = send(client, InvokeCallback(name))
end

# Fetch the record of a RecordSpec, filling it in when the reply arrives
function request_record(client, source::RecordSpec)
    send_with_callback(client, Protocol.GetRecord(source.output, source.key),
                       msg -> fill_record!(source, msg.data))
end

# Fill in a RecordSpec's store from the record's `data`, or its error. A record
# that isn't a VariableData is shown as its data.
function fill_record!(source::RecordSpec, data)
    if data isa ExceptionMessage
        # The engine logs the backtrace, the first line says what went wrong
        source.error = String(first(eachsplit(data.text, '\n')))
    else
        variable = data isa VariableData ? data : VariableData(; data)
        if !(variable.data isa AbstractArray)
            source.error = "Unsupported record type $(typeof(variable.data)), only arrays can be shown"
        else
            store = VariableStore(; data=variable.data)
            apply_metadata!(store, @set variable.name = source.output)
            source.store = store
        end
    end
end

function start(state)
    for store in values(state.client.variable_data)
        store.update_rate = 0
    end

    state.client.context.pipeline_status = PipelineStatus_Starting
    send(state.client, Start())
end

function stop(state)
    state.client.context.pipeline_status = PipelineStatus_Stopping
    send(state.client, Stop())
end

function set_routing_rules(client, rules::AbstractVector{RoutingRule})
    client.routing_rules_set_request = send(client, SetRoutingRules(collect(rules)))
end

function set_damnit_enabled(client)
    client.damnit_enabled_request = send(client, SetDamnitEnabled(client.damnit_enabled[]))
end

# Store the DAMNIT_VARIABLES entries with the patterns saving each output, so
# the GUI doesn't match them every frame
function set_damnit_variables!(context, entries, saved_outputs)
    regexes = [XfaContext.pattern_regex(entry.pattern) for entry in entries]
    context.damnit_entries = entries
    context.saved_outputs = Dict{String, Vector{String}}(
        name => [entry.pattern for (entry, re) in zip(entries, regexes) if occursin(re, name)]
        for name in saved_outputs)
end

# Replace the context's DAMNIT_VARIABLES, writing them to the context file once
# the engine has accepted them
function request_damnit_variables(state, entries::Vector{DamnitEntry})
    client = state.client
    client.damnit_variables_request = send_with_callback(client, SetDamnitVariables(entries), function (msg)
        if isnothing(msg.error)
            apply_source_edit(source -> edit.set_damnit_entries(source, entries), state; reload=false)
        end
    end)
end

function set_debug_mode(state)
    client = state.client
    client.debug_mode_request = send(client, SetDebugMode(client.debug_mode[]))
end

function send_subscriptions(client)
    variables = Dict{String, Float64}(name => sub.k
                                      for (name, sub) in client.subscriptions
                                      if sub.active)
    send(client, SetVariableSubscriptions(variables))
end

# Update the requested zfp accuracy `k` for a subscribed variable. Callers only
# invoke this on a real change (e.g. InputFloat edit), so we always send.
function set_subscription_k(state, name, k::Float64)
    client = state.client
    if isempty(name) || !haskey(client.subscriptions, name)
        return
    end
    client.subscriptions[name].k = k
    send_subscriptions(client)
end

function subscribe_variable(state, name; k::Maybe{Float64}=nothing)
    if isempty(name)
        return
    end

    client = state.client
    needs_send = false

    if !haskey(client.subscriptions, name)
        client.subscriptions[name] = SubscriptionState(; count=1,
                                                       k=something(k, -1))
        needs_send = true
    else
        sub = client.subscriptions[name]
        sub.count += 1
        if !sub.active
            sub.active = true
            needs_send = true
        end
        if !isnothing(k) && sub.k != k
            sub.k = k
            needs_send = true
        end
    end

    if needs_send
        send_subscriptions(client)
    end
end

# Empty/unknown names are no-ops so callers can pass uninitialised slots safely.
function unsubscribe_variable(state, name)
    if isempty(name) || !haskey(state.client.subscriptions, name)
        return
    end

    sub = state.client.subscriptions[name]
    sub.count -= 1
    if sub.count == 0
        sub.active = false
        send_subscriptions(state.client)
    end
end
