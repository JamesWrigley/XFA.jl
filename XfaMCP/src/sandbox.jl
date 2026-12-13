# The persistent Julia session, run under bwrap with no network and a read-only
# filesystem except the assistant's scratch directories.
mutable struct Worker
    const command::Cmd
    const lock::ReentrantLock
    process::Union{Base.Process, Nothing}
end

Worker(command) = Worker(command, ReentrantLock(), nothing)

# The worker project and the path-sourced packages in its manifest, which the
# sandbox has to expose because $HOME is hidden.
function project_paths(project)
    paths = [project]
    manifest = joinpath(project, "Manifest-v$(VERSION.major).$(VERSION.minor).toml")
    if !isfile(manifest)
        manifest = joinpath(project, "Manifest.toml")
    end
    if isfile(manifest)
        for (_, entries) in TOML.parsefile(manifest)["deps"]
            for entry in entries
                if haskey(entry, "path")
                    push!(paths, normpath(joinpath(project, entry["path"])))
                end
            end
        end
    end

    return paths
end

function worker_command(config::Config)
    dirs = [joinpath(config.assistant_dir, name) for name in ("depot", "tmp", "cwd")]
    depot, tmp, cwd = dirs
    readonly = filter(ispath, [dirname(Sys.BINDIR); @__DIR__; Base.DEPOT_PATH;
                               project_paths(config.worker_project); config.readonly_paths])

    args = ["--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
            "--unshare-net", "--unshare-pid", "--die-with-parent", "--new-session",
            "--tmpfs", homedir()]
    for path in readonly
        append!(args, ["--ro-bind", path, path])
    end
    for path in dirs
        mkpath(path)
        append!(args, ["--bind", path, path])
    end
    # Only the tmpfs itself, the binds on top of it keep their modes
    append!(args, ["--remount-ro", homedir()])

    julia = joinpath(Sys.BINDIR, "julia")
    script = joinpath(@__DIR__, "worker.jl")
    cmd = `bwrap $args --chdir $cwd $julia --project=$(config.worker_project) --startup-file=no $script`
    # An explicit environment, so secrets in ours (e.g. API keys) don't reach the worker
    env = ["HOME" => homedir(), "PATH" => ENV["PATH"], "TMPDIR" => tmp,
           "JULIA_DEPOT_PATH" => join([depot; Base.DEPOT_PATH], ':')]

    # CondaPkg locks the read-only .CondaPkg even when there's nothing to
    # resolve, so use the project's Python directly (pixi or micromamba layout).
    pythons = [joinpath(config.worker_project, ".CondaPkg", env, "bin", "python")
               for env in (".pixi/envs/default", "env")]
    python = findfirst(isfile, pythons)
    if !isnothing(python)
        append!(env, ["JULIA_CONDAPKG_BACKEND" => "Null", "JULIA_PYTHONCALL_EXE" => pythons[python]])
    end

    return setenv(cmd, env)
end

# Start the worker and wait for it to load XfaContext.
function start!(w::Worker)
    w.process = open(pipeline(w.command; stderr), "r+")
    try
        deserialize(w.process)
    catch
        # It exited before saying it was ready
        w.process = nothing
        error("The Julia worker failed to start, see the xfa-mcp log for its output")
    end
end

# Send a request to the worker and return its `(ok, text)` reply. On timeout the
# worker is killed, and it's restarted by the next call.
function call(w::Worker, op, arg, timeout)
    @lock w.lock begin
        if isnothing(w.process) || !process_running(w.process)
            start!(w)
        end
        proc = w.process

        serialize(proc, (op, arg))
        reply = @async deserialize(proc)
        timed_out = timedwait(() -> istaskdone(reply), timeout) == :timed_out
        if timed_out
            kill(proc)
        end

        try
            return fetch(reply)
        catch
            # The read fails once the worker has died or been killed
            w.process = nothing
            reason = timed_out ? "Timed out after $(timeout) s" : "The Julia worker died"
            return (false, "$(reason); the session was restarted and its state was lost.")
        end
    end
end

function stop!(w::Worker)
    @lock w.lock begin
        if !isnothing(w.process)
            kill(w.process)
            w.process = nothing
        end
    end
end
