# Read-only queries to the Karabo webproxies, keyed by topic.

# The webproxy for a device: the topic its name starts with, or the only
# webproxy if there's just one (e.g. a local test setup).
function webproxy_for(webproxies, device)
    if length(webproxies) == 1
        return only(values(webproxies))
    end
    for (topic, address) in webproxies
        if startswith(device, topic)
            return address
        end
    end
    error("No webproxy found for device '$(device)', the known topics are: $(join(keys(webproxies), ", "))")
end

function get_text(address, path)
    io = IOBuffer()
    Downloads.download("$(address)$(path)", io; timeout=10)
    return String(take!(io))
end

get_json(address, path) = JSON.parse(get_text(address, path), Dict{String, Any})

# Replace each {value, timestamp, tid} node with its value.
function strip_metadata!(x)
    for key in keys(x)
        if x[key] isa AbstractDict && keys(x[key]) == Set(["value", "timestamp", "tid"])
            x[key] = x[key]["value"]
        end

        if x[key] isa AbstractDict || x[key] isa Vector
            strip_metadata!(x[key])
        end
    end
end

function list_devices(webproxies, filter)
    lines = String[]
    for (topic, address) in webproxies
        for (name, info) in get_json(address, "/devices.json")["devices"]
            if occursin(lowercase(filter), lowercase(name))
                push!(lines, "$(name) ($(info["classId"]), topic $(topic))")
            end
        end
    end

    return join(sort!(lines), '\n')
end

function get_configuration(webproxies, device, paths)
    config = get_json(webproxy_for(webproxies, device), "/devices/$(device)/config.json")
    strip_metadata!(config)
    if isempty(paths)
        return JSON.json(config)
    end

    selected = Dict{String, Any}()
    for path in paths
        value = config
        for key in split(path, '.')
            value = value[key]
        end
        selected[path] = value
    end
    return JSON.json(selected)
end

get_schema(webproxies, device) = get_text(webproxy_for(webproxies, device), "/devices/$(device)/schema.json")
