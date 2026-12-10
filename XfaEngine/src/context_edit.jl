# Source transformations of a context file, shared by the GUI (which writes
# user edits) and the engine (which writes parameters chosen by
# `device_classes`). Every function takes and returns the source as a string.
module ContextEdit

using Base.JuliaSyntax: @K_str, parseall, SyntaxNode, children, is_leaf, kind, byte_range
using XfaContext: XfaContext as ctx


# Resolve a macrocall name child to its @-symbol across JuliaSyntax versions.
# Julia 1.13 turned the K"MacroName" leaf into a K"macro_name" wrapper node
# around an Identifier, so we match on the kind name string rather than a
# K"..." literal (the latter errors at macroexpand time on the wrong version).
function macro_name_symbol(c)
    kc = string(kind(c))
    if kc == "MacroName"        # Julia < 1.13: leaf token, val like Symbol("@Variable")
        return c.val
    elseif kc == "macro_name"   # Julia >= 1.13: wrapper around an Identifier
        cs = children(c)
        return isnothing(cs) || isempty(cs) ? nothing : Symbol("@", cs[1].val)
    else
        return nothing
    end
end


"""
    replace_variable_name(source, old_name, new_name) -> String

Rename a variable in the context source code. Replaces the variable's definition
name and all references to it in other @Variable definitions. A group/input,
whose definition is a `name = Constructor(...)` assignment rather than a
@Variable, is renamed by its assignment name. Returns the modified source, or
the original source unchanged if the variable was not found.
"""
function replace_variable_name(source::String, old_name::String, new_name::String)
    tree = parseall(SyntaxNode, source; ignore_errors=true)

    # Find all identifier leaves with the old name inside @Variable macrocalls
    variable_macros = find_nodes(tree) do node
        kind(node) == K"macrocall" && any(children(node)) do c
            macro_name_symbol(c) == Symbol("@Variable")
        end
    end

    targets = UnitRange{Int}[]
    for vm in variable_macros
        append!(targets, byte_range.(find_nodes(vm) do node
            is_leaf(node) && kind(node) == K"Identifier" && node.val == Symbol(old_name)
        end))
    end

    # Groups and inputs are defined by assignment, so they have no @Variable to
    # rename; the references above still cover uses inside other variables.
    assign_node = find_assignment_call(tree, old_name)
    if !isnothing(assign_node)
        push!(targets, byte_range(children(assign_node)[1]))
    end

    # Dependency("old_name") or Dependency("old_name.sub") references, e.g. in
    # group constructor kwargs. Only the old_name prefix of the string is replaced.
    dep_strings = find_nodes(tree) do node
        if kind(node) == K"call" && length(children(node)) == 2
            func, arg = children(node)
            if kind(func) == K"Identifier" && func.val == :Dependency &&
                    kind(arg) == K"string" && length(children(arg)) == 1
                str = children(arg)[1]
                return kind(str) == K"String" &&
                    (str.val == old_name || startswith(str.val, old_name * "."))
            end
        end
        return false
    end
    for node in dep_strings
        start = first(byte_range(children(children(node)[2])[1]))
        push!(targets, start:start + ncodeunits(old_name) - 1)
    end

    if isempty(targets)
        @warn "No occurrences of '$(old_name)' found in context file"
        return source
    end

    # Replace in reverse byte order to preserve offsets
    sort!(targets; by=first, rev=true)
    for br in targets
        source = source[1:first(br)-1] * new_name * source[last(br)+1:end]
    end

    return source
end

"""
Find all descendant nodes matching a predicate.
"""
function find_nodes(pred, node::SyntaxNode, results=SyntaxNode[])
    if pred(node)
        push!(results, node)
    end
    if !is_leaf(node)
        for child in children(node)
            find_nodes(pred, child, results)
        end
    end
    return results
end

"""
Find the `@Variable` macrocall node that defines a given variable name.
"""
function find_variable_node(tree::SyntaxNode, var_name::String)
    variable_macros = find_nodes(tree) do node
        kind(node) == K"macrocall" && any(children(node)) do c
            macro_name_symbol(c) == Symbol("@Variable")
        end
    end

    for vm in variable_macros
        vm_children = children(vm)
        isnothing(vm_children) && continue

        for child in vm_children
            # Shorthand form: @Variable name -> karabo"..."
            # Tree: [macrocall @Variable [-> [tuple name] ...]]
            if kind(child) == K"->"
                cs = children(child)
                isnothing(cs) && continue
                tuple_node = cs[1]
                tuple_cs = children(tuple_node)
                if !isnothing(tuple_cs) && !isempty(tuple_cs)
                    first_child = tuple_cs[1]
                    if is_leaf(first_child) && first_child.val == Symbol(var_name)
                        return vm
                    end
                end
            end

            # Call form: @Variable name(arg -> karabo"...") ... end
            # Tree: [macrocall @Variable [call name [-> ...]]]
            if kind(child) == K"call"
                cs = children(child)
                if !isnothing(cs) && !isempty(cs)
                    name_node = cs[1]
                    if is_leaf(name_node) && name_node.val == Symbol(var_name)
                        return vm
                    end
                end
            end

            # Function form: @Variable function name(...) ... end
            # Tree: [macrocall @Variable [function [call name [-> ...]] ...]]
            if kind(child) == K"function"
                cs = children(child)
                if !isnothing(cs) && !isempty(cs)
                    call_node = cs[1]
                    call_cs = children(call_node)
                    if !isnothing(call_cs) && !isempty(call_cs)
                        name_node = call_cs[1]
                        if is_leaf(name_node) && name_node.val == Symbol(var_name)
                            return vm
                        end
                    end
                end
            end
        end
    end

    return nothing
end

# Return the string content inside a Karabo string macro literal, i.e. the
# dependency string without the topic prefix.
karabo_dep_content(dep::ctx.Dependency) = ctx.karabo_dep_string(nothing, dep.source, dep.property, dep.proxy)

# Convert a Dependency to its source code representation.
function dep_to_source(dep::ctx.Dependency)
    if dep.kind == ctx.DepKind_Karabo
        content = karabo_dep_content(dep)
        if isnothing(dep.topic)
            "karabo\"$(content)\""
        else
            "karabo\"$(dep.topic)//$(content)\""
        end
    else
        dep.name
    end
end

# Convert a Dependency to source code for use as a group constructor kwarg value.
# Variable deps need to be wrapped in Dependency("...") since they can't
# appear as bare identifiers inside a constructor kwarg.
function parameter_dep_to_source(dep::ctx.Dependency)
    if dep.kind == ctx.DepKind_Karabo
        dep_to_source(dep)
    else
        "Dependency(\"$(dep.name)\")"
    end
end

# Find the arrow node for a specific argument in a @Variable definition.
function find_arg_arrow(var_node::SyntaxNode, variable_name::String, arg_name::String)
    # LHS leaf symbol of an arrow node, or nothing if not a simple arrow.
    arrow_lhs_sym(node) = begin
        kind(node) == K"->" || return nothing
        cs = children(node)
        isnothing(cs) && return nothing
        lhs = cs[1]
        if kind(lhs) == K"tuple"
            tuple_cs = children(lhs)
            (isnothing(tuple_cs) || isempty(tuple_cs) || !is_leaf(tuple_cs[1])) && return nothing
            tuple_cs[1].val
        elseif is_leaf(lhs)
            lhs.val
        else
            nothing
        end
    end

    # Prefer an arrow whose LHS is the requested arg_name. Fall back to a
    # variable_name match only for the shorthand `@Variable name -> ...` form
    # (where the caller may pass a placeholder arg_name like "data"), and only
    # when no arg_name match exists — otherwise a nested `arg -> karabo"..."`
    # inside the body would lose to the outer arrow.
    by_arg = find_nodes(n -> arrow_lhs_sym(n) == Symbol(arg_name), var_node)
    !isempty(by_arg) && return by_arg[1]

    by_var = find_nodes(n -> arrow_lhs_sym(n) == Symbol(variable_name), var_node)
    return isempty(by_var) ? nothing : by_var[1]
end

"""
    replace_dep(source, variable_name, arg_name, new_dep) -> String

Replace the dependency for a specific argument within a `@Variable` definition
or a group constructor call in the source code. Works for both Karabo and
variable dependencies by replacing the entire RHS of the arrow expression (for
variables) or the kwarg value (for group kwargs). Returns the modified source,
or the original source unchanged if the variable or argument was not found.
"""
function replace_dep(source::String, variable_name::String, arg_name::String, new_dep::ctx.Dependency)
    tree = parseall(SyntaxNode, source; ignore_errors=true)

    # Try @Variable definition first
    var_node = find_variable_node(tree, variable_name)
    if !isnothing(var_node)
        arrow = find_arg_arrow(var_node, variable_name, arg_name)
        if isnothing(arrow)
            @warn "No argument '$(arg_name)' found in @Variable definition for '$(variable_name)'"
            return source
        end

        rhs = children(arrow)[2]
        br = byte_range(rhs)
        return source[1:first(br)-1] * dep_to_source(new_dep) * source[last(br)+1:end]
    end

    # Fall back to group constructor kwarg
    new_source = replace_constructor_kwarg(source, variable_name, arg_name,
                                           parameter_dep_to_source(new_dep);
                                           warn=false)
    if new_source == source
        @warn "Could not find @Variable definition or group assignment for '$(variable_name)'"
    end
    return new_source
end

# Find an assignment node `name = SomeConstructor(...)` in the AST.
function find_assignment_call(tree::SyntaxNode, name::String)
    assignments = find_nodes(tree) do node
        kind(node) == K"=" || return false
        cs = children(node)
        (isnothing(cs) || length(cs) < 2) && return false

        lhs = cs[1]
        is_leaf(lhs) && lhs.val == Symbol(name) && kind(cs[2]) == K"call"
    end

    return isempty(assignments) ? nothing : assignments[1]
end

# Replace a keyword argument value in a constructor call assigned to `var_name`.
# Handles patterns like: `my_group = Foo(; x=old_value)`
# If the kwarg doesn't exist, it is appended. If there are no kwargs at all,
# a new parameter section is inserted.
function replace_constructor_kwarg(source::String, var_name::AbstractString,
                                   kwarg_name::AbstractString, new_value::AbstractString;
                                   warn::Bool=true)
    tree = parseall(SyntaxNode, source; ignore_errors=true)
    assign_node = find_assignment_call(tree, var_name)
    if isnothing(assign_node)
        if warn
            @warn "Could not find constructor assignment for '$(var_name)'"
        end
        return source
    end

    return replace_call_kwarg(source, children(assign_node)[2], kwarg_name, new_value)
end

# Replace a keyword argument value in a call node, accepting kwargs both after
# a `;` and without one. A missing kwarg is appended after the existing ones.
function replace_call_kwarg(source::String, call_node::SyntaxNode,
                            kwarg_name::AbstractString, new_value::AbstractString)
    cs = children(call_node)
    params_idx = findfirst(c -> kind(c) == K"parameters", cs)
    params_node = isnothing(params_idx) ? nothing : cs[params_idx]
    kwarg_nodes = filter(c -> kind(c) == K"=", cs)
    if !isnothing(params_node)
        append!(kwarg_nodes, filter(c -> kind(c) == K"=", children(params_node)))
    end
    kwarg_node = findfirst(kwarg_nodes) do c
        is_leaf(children(c)[1]) && children(c)[1].val == Symbol(kwarg_name)
    end
    new_kwarg = "$(kwarg_name)=$(new_value)"

    if !isnothing(kwarg_node)
        # Replace the entire RHS of the kwarg with the new value
        br = byte_range(children(kwarg_nodes[kwarg_node])[2])
        return source[1:first(br)-1] * new_value * source[last(br)+1:end]
    elseif !isempty(kwarg_nodes)
        last_end = last(byte_range(kwarg_nodes[end]))
        return source[1:last_end] * ", $(new_kwarg)" * source[last_end+1:end]
    else
        # No kwargs at all, insert before the closing paren
        call_end = last(byte_range(call_node))
        return source[1:call_end-1] * "; $(new_kwarg)" * source[call_end:end]
    end
end

# Replace a keyword argument of the postprocessor constructor in the
# `@postprocess` call defining `pp_name`. `var_postprocessors` are the
# variable's postprocessors in declaration order, which is also the order of its
# `@postprocess` calls. Only variables defined in the context source itself can
# be edited, so library references and group members are left alone.
function replace_postprocess_kwarg(source::String, var_name::AbstractString,
                                   var_postprocessors::Vector{String}, pp_name::AbstractString,
                                   kwarg_name::AbstractString, new_value::AbstractString)
    tree = parseall(SyntaxNode, source; ignore_errors=true)
    var_node = find_variable_node(tree, var_name)
    pp_nodes = if isnothing(var_node)
        SyntaxNode[]
    else
        find_nodes(var_node) do node
            kind(node) == K"macrocall" && macro_name_symbol(children(node)[1]) == Symbol("@postprocess")
        end
    end

    if length(pp_nodes) != length(var_postprocessors)
        @warn "Could not find the @postprocess calls of '$(var_name)' in the context file"
        return source
    end

    # Check that the call's source subvariable and name agree with pp_name
    pp_args = children(pp_nodes[findfirst(==(pp_name), var_postprocessors)])[2:end]
    positional = filter(c -> kind(c) ∉ (K"=", K"parameters"), pp_args)
    name_kwargs = filter(pp_args) do c
        kind(c) == K"=" && children(c)[1].val == :name
    end
    subvar = length(positional) == 2 ? children(positional[1])[1].val : nothing
    name = isempty(name_kwargs) ? nothing : children(children(only(name_kwargs))[2])[1].val
    prefix = isnothing(subvar) ? "$(var_name)." : "$(var_name).$(subvar)."
    rest = chopprefix(pp_name, prefix)
    matches = startswith(pp_name, prefix) && !occursin('.', rest) && (isnothing(name) || rest == name)

    if !matches
        @warn "The @postprocess calls of '$(var_name)' don't match the loaded context"
        return source
    elseif kind(positional[end]) != K"call"
        @warn "Postprocessor '$(pp_name)' isn't defined by a constructor call"
        return source
    else
        return replace_call_kwarg(source, positional[end], kwarg_name, new_value)
    end
end

# Format a parameter value as its Julia source representation for embedding as
# a group constructor kwarg value or a Parameter positional argument. Returns
# nothing for value types that aren't persistable to source.
format_param_value(s::String) = "\"$(escape_string(s))\""
format_param_value(roi::ctx.RectROI) =
    "RectROI($(roi.corner_x), $(roi.corner_y), $(roi.width), $(roi.height))"
format_param_value(roi::ctx.LinearROI) = "LinearROI($(roi.start), $(roi.length); axis=:$(roi.axis))"
format_param_value(x::Union{Integer, AbstractFloat, Bool}) = repr(x)
format_param_value(d::ctx.KaraboDevice) = "KaraboDevice(\"$(d.topic)\", \"$(d.name)\")"
format_param_value(v::Vector{<:Union{Integer, AbstractFloat}}) = repr(v)
format_param_value(t::Tuple{Vararg{Union{Integer, AbstractFloat}}}) = repr(t)
format_param_value(d::ctx.OptionalDims) = format_param_value(d.dims)
format_param_value(sel::ctx.IndexSelection) = "IndexSelection(\"$(sel)\")"
format_param_value(dep::ctx.Dependency) = parameter_dep_to_source(dep)
format_param_value(_) = nothing

# Whether `node` calls `Parameter` or `Parameter{T}`.
function is_parameter_call(node::SyntaxNode)
    if kind(node) != K"call"
        return false
    end

    callee = children(node)[1]
    if kind(callee) == K"curly"
        callee = children(callee)[1]
    end
    return is_leaf(callee) && callee.val == :Parameter
end

# Replace the value assigned by `name = rhs`: the value of a `Parameter(...)`
# call (its last positional argument, after any handler, or its `value`
# kwarg), or else the whole rhs.
function replace_assigned_value(source::String, assignment::SyntaxNode, new_value::String)
    rhs = children(assignment)[2]
    target = rhs
    if is_parameter_call(rhs)
        positional = filter(c -> kind(c) ∉ (K"parameters", K"=", K"do"), children(rhs)[2:end])
        if isempty(positional)
            return replace_call_kwarg(source, rhs, "value", new_value)
        end
        target = positional[end]
    end

    br = byte_range(target)
    return source[1:first(br)-1] * new_value * source[last(br)+1:end]
end

# Replace the value of a top-level `name = Parameter(...)` assignment.
function replace_parameter_value(source::String, var_name::String, new_value::String)
    tree = parseall(SyntaxNode, source; ignore_errors=true)
    assign_node = find_assignment_call(tree, var_name)
    if isnothing(assign_node)
        @warn "Could not find Parameter assignment for '$(var_name)'"
        return source
    end

    return replace_assigned_value(source, assign_node, new_value)
end

# Replace the default of `@parameter field = ...` in the @Variable defining
# `var_name`. References and group members share another variable's
# definition, so theirs are left alone.
function replace_variable_parameter(source::String, var_name::AbstractString,
                                    field::AbstractString, new_value::String)
    tree = parseall(SyntaxNode, source; ignore_errors=true)
    # Group members are named "$group_name.$func_name"
    var_node = occursin('.', var_name) ? nothing : find_variable_node(tree, var_name)
    if isnothing(var_node) || !any(c -> kind(c) == K"function", children(var_node))
        return source
    end

    param_macros = find_nodes(var_node) do node
        kind(node) == K"macrocall" && macro_name_symbol(children(node)[1]) == Symbol("@parameter")
    end
    assignments = filter([children(m)[2] for m in param_macros]) do assignment
        kind(assignment) == K"=" && children(assignment)[1].val == Symbol(field)
    end
    if isempty(assignments)
        @warn "Could not find '@parameter $(field)' in '$(var_name)'"
        return source
    end

    return replace_assigned_value(source, only(assignments), new_value)
end

# Write a parameter's new value into the source, picking the edit from its name:
# a top-level `Parameter`, a variable's @parameter (its owner is in `dag`), a
# postprocessor kwarg (`variable_postprocessors` maps each variable to its
# postprocessors) or a group constructor kwarg.
function replace_parameter(source::String, name::String, value,
                           variable_postprocessors::Dict{String, Vector{String}}, dag::AbstractDict)
    new_value = format_param_value(value)
    dot_idx = findlast('.', name)
    if isnothing(new_value)
        @warn "Cannot write parameter '$(name)' (a $(typeof(value))) to the context file"
        return source
    elseif isnothing(dot_idx)
        return replace_parameter_value(source, name, new_value)
    else
        owner_name = name[1:dot_idx-1]
        field = name[dot_idx+1:end]
        var_name = findfirst(pps -> owner_name in pps, variable_postprocessors)
        if haskey(dag, owner_name)
            return replace_variable_parameter(source, owner_name, field, new_value)
        elseif isnothing(var_name)
            return replace_constructor_kwarg(source, owner_name, field, new_value)
        else
            return replace_postprocess_kwarg(source, var_name, variable_postprocessors[var_name],
                                             owner_name, field, new_value)
        end
    end
end

# Replace a dependency inside a group constructor's keyword argument.
# Handles patterns like: `my_group = Foo(; x=karabo"A/B.prop")`
function replace_group_dep(source::String, group_name::String,
                           kwarg_name::String, new_dep::ctx.Dependency)
    replace_constructor_kwarg(source, group_name, kwarg_name,
                              parameter_dep_to_source(new_dep))
end

# Whether a `using`/`import` statement brings the name `mod` itself into scope.
# `using Mod`, `import Mod` and `using X: Mod` do, `using Mod: name` doesn't.
function binds_module(node::SyntaxNode, mod::String)
    sym = Symbol(mod)

    # The name bound by an importpath is its last component (`using A.B` binds B).
    binds(n) = if kind(n) == K"importpath"
        cs = children(n)
        !isnothing(cs) && !isempty(cs) && last(cs).val == sym
    elseif kind(n) == K"as"
        cs = children(n)
        is_leaf(cs[2]) && cs[2].val == sym
    else
        false
    end

    for c in children(node)
        if kind(c) == K":"
            # `using X: a, b` — only the imported names are bound, not X itself
            if any(binds, children(c)[2:end])
                return true
            end
        elseif binds(c)
            return true
        end
    end

    return false
end

# Inject a `using <Module>: <Module>` for the top-level module of a
# module-qualified `origin` (e.g. "XfaEngine.KaraboInput") unless the source
# already brings that module into scope. Bare origins need no import, and every
# context module already imports XfaContext (see load_from_string).
function ensure_import(source::String, origin::String)
    parts = split(origin, ".")
    if length(parts) < 2 || parts[1] == "XfaContext"
        return source
    end
    mod = String(parts[1])

    tree = parseall(SyntaxNode, source; ignore_errors=true)
    imports = find_nodes(n -> kind(n) in (K"using", K"import"), tree)
    if any(n -> binds_module(n, mod), imports)
        return source
    end

    stmt = "using $(mod): $(mod)"
    if isempty(imports)
        return stmt * "\n\n" * source
    else
        # find_nodes walks in document order, so the last match is the last import.
        pos = last(byte_range(last(imports)))
        return source[1:pos] * "\n" * stmt * source[pos+1:end]
    end
end

# Source for a new variable: a @Variable reference to the origin function, with
# each wired dependency passed as an override. Group deps are skipped since the
# origin's own definition supplies them. A spec without an origin (e.g. the
# GUI's Karabo property entry) becomes a function returning its dependency.
function variable_source(spec::ctx.VariableSpec, name::String, dep_values)
    if isempty(spec.origin)
        arg, dep = only(dep_values)
        "@Variable function $(name)($(arg) -> $(dep_to_source(dep)))\n    $(arg)\nend"
    else
        overrides = ["$(arg) -> $(dep_to_source(dep))" for (arg, dep) in dep_values
                     if dep.kind != ctx.DepKind_Group && !isempty(dep.name)]

        if isempty(overrides)
            "@Variable $(name) -> $(spec.origin)"
        else
            "@Variable $(name) -> $(spec.origin)($(join(overrides, ", ")))"
        end
    end
end

# Source for a new group/input: a constructor call assigned to `name`. Only
# wired dependencies and parameters edited away from the spec's defaults are
# passed as kwargs, the rest are left to the constructor's own defaults.
function group_source(spec::ctx.VariableSpec, name::String, dep_values, param_values)
    kwargs = String[]

    for (field, dep) in dep_values
        if !isempty(dep.name)
            push!(kwargs, "$(field)=$(parameter_dep_to_source(dep))")
        end
    end

    for (field, param) in param_values
        if isequal(param.value, spec.group_parameters[field].value)
            continue
        end

        value = format_param_value(param.value)
        if isnothing(value)
            throw(ArgumentError("Cannot represent parameter '$(field)' of '$(name)' " *
                                "(a $(typeof(param.value))) in the context file"))
        end
        push!(kwargs, "$(field)=$(value)")
    end

    if isempty(kwargs)
        "$(name) = $(spec.origin)()"
    else
        "$(name) = $(spec.origin)(; $(join(kwargs, ", ")))"
    end
end

# Prefix `topic//` to every karabo"..." source that doesn't set a topic.
function add_karabo_topics(source::String, topic::String)
    tree = parseall(SyntaxNode, source; ignore_errors=true)
    strings = find_nodes(tree) do node
        if kind(node) == K"macrocall"
            name = children(node)[1]
            string(kind(name)) == "StrMacroName" && name.val == :karabo
        else
            false
        end
    end

    # Insert in reverse byte order to preserve offsets
    sort!(strings; by=n -> first(byte_range(n)), rev=true)
    for node in strings
        br = byte_range(children(node)[2])
        content = source[first(br)+1:last(br)-1]
        if isnothing(match(ctx.topic_prefix_re, content))
            source = source[1:first(br)] * "$(topic)//" * source[first(br)+1:end]
        end
    end

    return source
end

# Append a definition for a new variable/group/input built from `spec` to the
# context source, injecting an import for its origin module if needed.
function add_variable_source(source::String, spec::ctx.VariableSpec, name::String,
                             dep_values, param_values)
    decl = if spec.kind == ctx.VariableKind_Variable
        variable_source(spec, name, dep_values)
    else
        group_source(spec, name, dep_values, param_values)
    end

    return rstrip(ensure_import(source, spec.origin)) * "\n\n" * decl * "\n"
end

# Replace the value of DAMNIT_VARIABLES with `entries` sorted by pattern, or
# define it at the end of the source if it isn't already. The list is written
# one entry per line if it doesn't fit on one.
function set_damnit_entries(source::String, entries::Vector{ctx.DamnitEntry})
    items = map(sort(entries; by=entry -> entry.pattern)) do entry
        if isnothing(entry.override)
            repr(entry.pattern)
        else
            mode = entry.override == ctx.SaveMode_PerTrain ? "per_train" : "last"
            "$(repr(entry.pattern)) => :$(mode)"
        end
    end
    single_line = "[" * join(items, ", ") * "]"
    value = if length("const DAMNIT_VARIABLES = $(single_line)") <= 92
        single_line
    else
        "[\n" * join("    $(item),\n" for item in items) * "]"
    end

    tree = parseall(SyntaxNode, source; ignore_errors=true)
    assignments = find_nodes(tree) do node
        if kind(node) == K"="
            lhs = children(node)[1]
            is_leaf(lhs) && lhs.val == :DAMNIT_VARIABLES
        else
            false
        end
    end

    if isempty(assignments)
        return rstrip(source) * "\n\nconst DAMNIT_VARIABLES = $(value)\n"
    else
        br = byte_range(children(first(assignments))[2])
        return source[1:first(br)-1] * value * source[last(br)+1:end]
    end
end

# Delete a variable's definition from the context source: the @Variable
# macrocall, or the `name = Constructor(...)` assignment of a group/input. The
# whole line(s) go, leaving the neighbouring declarations separated by a blank
# line. References to the variable elsewhere are left alone.
function remove_variable_source(source::String, name::String)
    tree = parseall(SyntaxNode, source; ignore_errors=true)

    node = find_variable_node(tree, name)
    if isnothing(node)
        node = find_assignment_call(tree, name)
    end
    if isnothing(node)
        throw(ArgumentError("Could not find a definition for '$(name)' in the context file"))
    end

    br = byte_range(node)
    line_start = something(findprev('\n', source, first(br)), 0) + 1
    line_end = something(findnext('\n', source, last(br)), lastindex(source))

    before = rstrip(source[1:line_start-1], '\n')
    after = lstrip(source[line_end+1:end], '\n')
    if isempty(before)
        return after
    elseif isempty(after)
        return before * "\n"
    else
        return before * "\n\n" * after
    end
end

end # module ContextEdit
