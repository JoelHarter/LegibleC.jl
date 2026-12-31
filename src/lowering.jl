# Julia 1.14 lowers a function in a new way (`JuliaLowering`, in Julia itself), and the code
# that comes out says the same with other statements. Everything after this file reads the
# shapes of Julia 1.13, so what is new is put back into those here, as soon as Julia
# hands a function over (`typed`), and there is one shape to know:
#
#     what the author wrote       Julia 1.13                      Julia 1.14
#
#     x + 1                       %1 = x                          x + 1
#                                 %1 + 1
#
#     y::Float64 = x              a variable without a name       a variable named `tmp`
#
#     g = y -> a * y              hidden = %new(T, a)             %1 = %new(T, a)
#                                                                 hidden = %1
#
#     if a && (b || c)            the value of `b || c` in a      jumps from test to test,
#                                 variable without a name,        and no value anywhere
#                                 and that is tested
#
#     @inbounds for …             the value of the loop, which    `nothing` stored where the
#                                 is `nothing`                    loop ends and again where it
#                                                                 never starts, then read
#
# Each is recognised by its shape and by nothing else, so what isn't exactly that is left as
# it is, and the rest of the transpiler refuses it or not as it always did. No rule here changes
# what the function does: a statement is added, taken out or put where its value is used, and
# every jump still goes where it went.

# What Julia infers for a call of these types: the code, and the type it returns.
function typed(@nospecialize(T))
    ci, R = only(Base.code_typed_by_type(T; optimize=false))
    VERSION >= v"1.14-" && familiar!(ci)
    return ci, R
end

# The statement of Julia's own code that each statement comes from, and how many Julia had: what
# it takes to find the line of a statement (`statementlines`) in code that was put together anew
# here. Such code carries it along, in a field that means something to Julia only while it infers.
struct Origin
    from::Vector{Int}
    n::Int
end
origin(ci::Core.CodeInfo) = (o = ci.method_for_inference_limit_heuristics; o isa Origin ? o : Origin(1:length(ci.code), length(ci.code)))

function familiar!(ci::Core.CodeInfo)
    dropped = falses(length(ci.code))
    typedby = unnamed!(ci)
    stores!(ci, dropped, typedby)
    valueless!(ci, dropped)
    return rebuild!(ci, dropped, conditions(ci), typedby)
end

drop!(ci, dropped, ks...) = foreach(k -> (ci.code[k] = nothing; dropped[k] = true), ks)

# A statement without the wrapper Julia puts around one it knows is never reached.
bared(st) = st isa Core.Const ? st.val : st

own(ci, s) = s > ci.nargs && isempty(string(ci.slotnames[s]))         # a variable of Julia's own

# The variable a value goes through on its way into a declared type, `y::Float64 = x` or the
# `x` of `f(x)::Float64 = x`, is called `tmp`, as one of the author's may be. Julia's is the
# one asked for its type by a call that names `Core.isa` and the variable themselves: what an
# author writes looks `isa` up first, in a statement of its own. Returns the variables it found.
function unnamed!(ci)
    found = Set{Int}()
    for st in ci.code
        st = bared(st)
        st isa Expr && st.head === :call && length(st.args) == 3 && st.args[1] == GlobalRef(Core, :isa) || continue
        s = st.args[2]
        s isa Core.SlotNumber && s.id > ci.nargs && ci.slotnames[s.id] === :tmp || continue
        ci.slotnames[s.id] = Symbol("")
        push!(found, s.id)
    end
    return found
end

# What is stored in a variable of Julia's own, and nowhere else, is stored without a stop on
# the way: `hidden = f(x)` for `%1 = f(x);  hidden = %1`, and a function made here likewise,
# whatever the name of the variable: `g = %new(T, a)`. But what is computed on its way into a
# declared type keeps a statement of its own, since the conversion after it reads that.
#
# And `b = c ? 3 : 4` as a function's last line stores the value it chose in `b` and returns
# that value. It is what `b` holds, so the return is of the store, as `canonical!` has it.
function stores!(ci, dropped, typedby)
    code = ci.code
    users = usersof(code)
    for (k, st) in enumerate(code)
        st isa Expr && st.head === :(=) && st.args[2] isa Core.SSAValue || continue
        v = st.args[2]
        def = code[v.id]
        mine = own(ci, st.args[1].id)
        if length(users[v.id]) == 1 && (def isa Number && mine || v.id == k - 1 && def isa Expr && (def.head === :new || def.head === :call && mine && !(st.args[1].id in typedby)))
            code[k] = Expr(:(=), st.args[1], def)
            drop!(ci, dropped, v.id)
        elseif !mine && def isa Core.SlotNumber && own(ci, def.id) && v.id == k - 1 && users[v.id] == [k, k + 1] && code[k+1] isa Core.ReturnNode
            code[k+1] = Core.ReturnNode(Core.SSAValue(k))
        end
    end
end

# The statements that read the value of each statement.
function usersof(code)
    users = [Int[] for _ in code]
    mark(x, k) = x isa Core.SSAValue ? (k in users[x.id] || push!(users[x.id], k)) :
                 x isa Expr ? foreach(a -> mark(a, k), x.args) :
                 x isa Core.GotoIfNot ? mark(x.cond, k) : x isa Core.ReturnNode && isdefined(x, :val) && mark(x.val, k)
    foreach(k -> mark(code[k], k), eachindex(code))
    return users
end

# A loop where a value is wanted, as `@inbounds for …` is: its value is `nothing`, which Julia
# stores in a variable of its own where the loop ends, and after it if a `break` came first:
#
#        hidden = nothing
#     M: goto L if not isdefined(hidden)
#        goto N
#     L: hidden = nothing
#     N: hidden
#
# All of that goes, and what reads the variable is `nothing` itself; so every way out of the
# loop leads to one place again.
function valueless!(ci, dropped)
    code, types = ci.code, ci.ssavaluetypes
    isnothing_(v) = v === nothing || v isa Core.SSAValue && types[v.id] === Core.Const(nothing)
    touched = false
    for slot in unique(st.args[1] for st in code if st isa Expr && st.head === :(=) && own(ci, st.args[1].id) && isnothing_(st.args[2]))
        # A store Julia knows is never reached is kept in a wrapper (`Core.Const`).
        isstore(k) = (st = bared(code[k]); st isa Expr && st.head === :(=) && st.args[1] == slot)
        used = [k for k in eachindex(code) if isstore(k) || holding(code[k], slot)]
        stores = filter(isstore, used)
        all(k -> code[k] isa Core.Const || isnothing_(code[k].args[2]), stores) || continue
        reads = filter(k -> code[k] == slot, used)
        asks = filter(k -> code[k] isa Expr && code[k].head === :isdefined, used)
        length(stores) + length(reads) + length(asks) == length(used) || continue
        # The question is asked for the store after it, and for nothing else.
        all(k -> k + 3 in stores && code[k+1] == Core.GotoIfNot(Core.SSAValue(k), k + 3) && code[k+2] == Core.GotoNode(k + 4) &&
                 count(st -> holding(st, Core.SSAValue(k)), code) == 1, asks) || continue
        for k in reads
            foreach(j -> code[j] = replaced(code[j], Core.SSAValue(k), nothing), eachindex(code))
        end
        drop!(ci, dropped, stores..., reads..., (j for k in asks for j in k:k+2)...)
        touched = true
    end
    # A jump over nothing but what has gone is no jump.
    for k in (touched ? reverse(eachindex(code)) : ())
        code[k] isa Core.GotoNode && code[k].label > k && all(j -> dropped[j], k+1:code[k].label-1) && drop!(ci, dropped, k)
    end
end

# Is the value or the variable `x` anywhere in the statement?
holding(st, x) = st == x || st isa Expr && any(a -> holding(a, x), st.args) ||
    st isa Core.GotoIfNot && holding(st.cond, x) || st isa Core.ReturnNode && isdefined(st, :val) && holding(st.val, x)

# A condition as Julia 1.14 lowers it, `a && (b || c)`, taken apart again. The statements
# `lo:hi` end in a test: where the condition holds, control goes on to `hi + 1`, and where it
# doesn't, to one other place. One part with no `op` is an operand, whatever it takes to compute
# it; else the parts are the operands of an `&&` or an `||`, in Julia's order.
struct Condition
    op::Symbol
    parts::Vector{Condition}
    lo::Int
    hi::Int
end

# The statements `lo:hi` of `code` as a condition that leads to `out` where it doesn't hold, or nothing.
# `lines` are the statements that are no part of an expression (`linesof`).
#
#     a && b                          a || b
#
#        goto out if not a               goto L if not a
#        goto out if not b               goto hi + 1
#                                     L: goto out if not b
function condition(code, lines, lo, hi, out)
    code[hi] isa Core.GotoIfNot && code[hi].dest == out || return nothing
    parts(op, sides...) = Condition(op, reduce(vcat, c.op === op ? c.parts : [c] for c in sides), lo, hi)
    for g in lo+1:hi-1
        code[g] isa Core.GotoNode && code[g].label == hi + 1 && code[g-1] isa Core.GotoIfNot && code[g-1].dest == g + 1 || continue
        a = condition(code, lines, lo, g - 1, g + 1)
        b = a === nothing ? nothing : condition(code, lines, g + 1, hi, out)
        b === nothing || return parts(:||, a, b)
    end
    for t in lo:hi-1
        code[t] isa Core.GotoIfNot && code[t].dest == out || continue
        a = condition(code, lines, lo, t, out)
        b = a === nothing ? nothing : condition(code, lines, t + 1, hi, out)
        b === nothing || return parts(:&&, a, b)
    end
    # An operand: computed by statements control never leaves on the way. A line of the author's
    # before a test is the body of an `if`, with another in it or after it.
    all(k -> !lines[k] && (!isjump(code[k]) || lo <= aim(code[k]) <= hi), lo:hi-1) || return nothing
    return Condition(Symbol(""), Condition[], lo, hi)
end

# Which statements are lines of the author's and not a part of an expression: a store in a
# variable with a name, a call whose value nothing reads, and a `return`.
function linesof(ci, code)
    users = usersof(code)
    return [st isa Core.ReturnNode || st isa Expr && (st.head === :(=) ? !own(ci, st.args[1].id) : st.head in (:call, :foreigncall) && isempty(users[k])) for (k, st) in enumerate(code)]
end

alive(ci, k) = !(ci.code[k] isa Core.Const)
alive(ci, c::Condition) = isempty(c.parts) ? alive(ci, c.hi) : alive(ci, c.parts[1])
# Is what the test at `k` asks a truth value? Of one never reached nothing is known, or asked.
function boolean(ci, code, k)
    code[k] isa Core.GotoIfNot && alive(ci, k) || return true
    t = valuetype_ir(ci, code[k].cond)
    return t === Bool || t isa Core.Const && t.val isa Bool
end

# Every condition that has an `&&` or an `||` as an operand of the other, or an `||` in brackets
# as an operand of an `||`, whose jump goes to the outer one's. Any other is the same jumps in
# every Julia. What Julia knows is never reached, `b` after `a` in `true || b`, is part of the
# condition as it was written, and is looked at without its wrapper (`Core.Const`).
function conditions(ci)
    code = map(bared, ci.code)
    found = Dict{Int, Condition}()
    tests = [k for (k, st) in enumerate(code) if st isa Core.GotoIfNot]
    # The jump of an `||`, past the tests after it, without which no two are mixed.
    any(k -> k < length(code) && code[k+1] isa Core.GotoNode && code[k].dest == k + 2 && code[k+1].label > k + 2 && code[k+1].label - 1 in tests, tests) || return found
    lines = linesof(ci, code)
    past = 0
    for lo in tests, hi in reverse(tests[searchsortedfirst(tests, lo + 1):searchsortedlast(tests, something(findnext(lines, lo), length(code)))])
        lo > past && alive(ci, lo) && code[hi].dest > hi + 1 && (code[lo].dest <= hi || code[lo].dest == code[hi].dest) || continue
        c = condition(code, lines, lo, hi, code[hi].dest)
        c !== nothing && (any(p -> !isempty(p.parts), c.parts) || c.op === :|| && any(p -> code[p.hi+1] != Core.GotoNode(hi + 1), c.parts[1:end-1])) && all(k -> boolean(ci, code, k), lo:hi) || continue
        any(k -> isjump(code[k]) && !(lo <= k <= hi) && lo < aim(code[k]) <= hi, eachindex(code)) && continue       # one way in
        found[lo] = c
        past = hi
    end
    return found
end

# The code put together anew. While it is, a statement of Julia's and a place to jump to are
# known by their old numbers, and a new statement or place by a number below zero.
struct Rebuilt
    ci::Core.CodeInfo
    typedby::Set{Int}              # the variables a value goes through on its way into a declared type
    code::Vector{Any}
    types::Vector{Any}
    from::Vector{Int}              # the statement of Julia's each one comes from
    at::Dict{Int, Int}             # a statement of Julia's -> where it is now
    place::Dict{Int, Int}          # a place to jump to -> where it is now
    before::Vector{Vector{Int}}    # the statements control comes to each statement of Julia's from
end

function rebuild!(ci, dropped, conditions, typedby)
    n = length(ci.code)
    new = Rebuilt(ci, typedby, Any[], Any[], Int[], Dict{Int, Int}(), Dict{Int, Int}(), comingfrom(ci))
    k = 1
    while k <= n
        if haskey(conditions, k)
            jumps!(new, conditions[k])
            k = conditions[k].hi + 1
        else
            dropped[k] ? here!(new, k) : keep!(new, k)
            k += 1
        end
    end
    isempty(conditions) && new.from == 1:n && return ci
    ci.code = Any[renumbered(st, new) for st in new.code]
    ci.ssavaluetypes = new.types
    resize!(empty!(ci.ssaflags), length(new.code)) .= 0
    ci.method_for_inference_limit_heuristics = Origin(new.from, n)
    return ci
end

# `lost`, in a statement never reached: a value it uses may be gone.
renumbered(x, new; lost::Bool=false) =
    x isa Core.SSAValue ? (x.id < 0 ? Core.SSAValue(-x.id) : lost && !haskey(new.at, x.id) ? x : Core.SSAValue(new.at[x.id])) :
    x isa Expr ? Expr(x.head, (renumbered(a, new; lost) for a in x.args)...) :
    x isa Core.GotoNode ? Core.GotoNode(new.place[x.label]) :
    x isa Core.GotoIfNot ? Core.GotoIfNot(renumbered(x.cond, new; lost), new.place[x.dest]) :
    x isa Core.ReturnNode && isdefined(x, :val) ? Core.ReturnNode(renumbered(x.val, new; lost)) :
    x isa Core.EnterNode && x.catch_dest > 0 ? Core.EnterNode(x, new.place[x.catch_dest]) :
    x isa Core.Const ? Core.Const(renumbered(x.val, new; lost=true)) : x

here!(new::Rebuilt, place) = get!(new.place, place, length(new.code) + 1)

function add!(new::Rebuilt, st, type, from)
    push!(new.code, st); push!(new.types, type); push!(new.from, from)
    return Core.SSAValue(-length(new.code))
end

# Statement `k` as it was, but for the variables it uses, which are read before it.
function keep!(new::Rebuilt, k)
    here!(new, k)
    st = reading!(new, k, new.ci.code[k])
    add!(new, st, new.ci.ssavaluetypes[k], k)
    new.at[k] = length(new.code)
end

# `f(x, 1)` with `x` a variable of the function's own is `%1 = x;  f(%1, 1)`. A parameter is
# used by name in every Julia, and so is a variable that is only copied, `y = x`.
function reading!(new::Rebuilt, k, st)
    ci = new.ci
    read(a) = a isa Core.SlotNumber && a.id > ci.nargs ? add!(new, a, readtype(new, k, a), k) : a
    if st isa Expr && st.head === :(=) && st.args[2] isa Expr
        v = reading!(new, k, st.args[2])
        # A number on its way into a declared type is computed first and then stored.
        st.args[1].id in new.typedby && v.head === :call && !converting(ci, v) && (v = add!(new, v, ci.ssavaluetypes[k], k))
        return Expr(:(=), st.args[1], v)
    end
    st isa Expr && st.head in (:call, :new, :foreigncall) && return Expr(st.head, map(read, st.args)...)
    st isa Core.GotoIfNot && return Core.GotoIfNot(read(st.cond), st.dest)
    st isa Core.ReturnNode && isdefined(st, :val) && return Core.ReturnNode(read(st.val))
    return st
end

# Is it the end of a conversion to a declared type, `typeassert(%k, T)`, or `convert(T, …)` alone?
converting(ci, v) = v.args[1] in (GlobalRef(Core, :typeassert), GlobalRef(Base, :convert))

# The statements control comes to each statement from. A test Julia has decided goes one way.
function comingfrom(ci)
    code = ci.code
    before = [Int[] for _ in code]
    for (k, st) in enumerate(code)
        c = st isa Core.GotoIfNot ? st.cond : nothing
        t = c isa Core.SSAValue ? ci.ssavaluetypes[c.id] : nothing
        held = c isa Bool ? c : t isa Core.Const ? t.val : nothing
        isjump(st) && held !== true && push!(before[aim(st)], k)
        k == length(code) || st isa Core.GotoNode || st isa Core.ReturnNode || st isa Core.Const || held === false || push!(before[k+1], k)
    end
    return before
end

# What Julia knows of a variable where statement `k` uses it: what every store that can have
# been the last one put there, if that is one type, else what it holds anywhere.
function readtype(new::Rebuilt, k, slot)
    code, types = new.ci.code, new.ci.ssavaluetypes
    found = Any[]
    seen = Set{Int}()
    todo = [k]
    while !isempty(todo)
        j = pop!(todo)
        j in seen && continue
        push!(seen, j)
        for i in new.before[j]
            st = code[i]
            st isa Expr && st.head === :(=) && st.args[1] == slot ? push!(found, types[i]) : push!(todo, i)
        end
    end
    return !isempty(found) && all(t -> t == found[1], found) ? found[1] : new.ci.slottypes[slot.id]
end

# A condition written as the jumps of its own operator, with the value of each operand that is
# an `&&` or an `||` itself in a variable of Julia's own.
function jumps!(new::Rebuilt, c::Condition)
    here!(new, c.lo)
    for p in c.parts
        test = bared(new.ci.code[p.hi])
        if isempty(p.parts)
            foreach(k -> keep!(new, k), p.lo:p.hi)
            t = valuetype_ir(new.ci, test.cond)
        else
            v, t = value!(new, p)
            reached!(new, alive(new.ci, p), Core.GotoIfNot(v, test.dest), Any, p.hi)
        end
        # Where it holds, an `||` is done. No other jump comes here now to make this one be reached.
        c.op === :|| && p !== c.parts[end] || continue
        here!(new, p.hi + 1)
        reached!(new, alive(new.ci, p) && t !== Core.Const(false), Core.GotoNode(c.hi + 1), Any, p.hi + 1)
    end
end

# A new statement, in the wrapper Julia puts around one it knows is never reached.
reached!(new::Rebuilt, live::Bool, st, type, from) = live ? add!(new, st, type, from) : add!(new, Core.Const(st), Union{}, from)

# The value of a condition, as `Choice` knows it (`choice.jl`), and its type: stored in a variable
# without a name on both sides of its tests, and read where the sides meet.
#
#     a && b                          a || b
#
#        goto L if not a                 goto L if not a
#        hidden = b                      hidden = a
#        goto M                          goto M
#     L: hidden = false               L: hidden = b
#     M: hidden                       M: hidden
function value!(new::Rebuilt, c::Condition)
    ci = new.ci
    here!(new, c.lo)
    if isempty(c.parts)
        foreach(k -> keep!(new, k), c.lo:c.hi-1)
        here!(new, c.hi)
        v = bared(ci.code[c.hi]).cond
        return v, alive(ci, c) ? valuetype_ir(ci, v) : Union{}
    end
    push!(ci.slotnames, Symbol("")); push!(ci.slottypes, Bool); push!(ci.slotflags, 0x00)
    hidden = Core.SlotNumber(length(ci.slotnames))
    otherwise, meet = -2length(ci.slotnames), -2length(ci.slotnames) - 1        # two places no other variable has
    types = Any[]
    # What was computed last, for this alone, is stored at once; a variable is read by a statement of its own.
    function store!(live, v, t, k)
        live && push!(types, t)
        if v isa Core.SSAValue && v.id > 0 && new.at[v.id] == length(new.code) && new.code[end] isa Expr && new.code[end].head === :call &&
           count(st -> holding(st, v), ci.code) == 1
            new.code[end] = Expr(:(=), hidden, new.code[end])
        else
            v isa Core.SlotNumber && (v = reached!(new, live, v, t, k))
            reached!(new, live, Expr(:(=), hidden, v), t, k)
        end
    end
    tested, rest = c.op === :&& ? (c.parts[1:end-1], c.parts[end:end]) : (c.parts[1:1], c.parts[2:end])
    local v, t
    held = true                 # does Julia know that every test holds?
    for p in tested
        v, t = value!(new, p)
        live = alive(ci, p)
        held &= !live || t === Core.Const(true)
        v isa Core.SlotNumber && v.id > ci.nargs && (v = reached!(new, live, v, t, p.hi))
        reached!(new, live, Core.GotoIfNot(v, otherwise), Any, p.hi)
    end
    k, last = tested[end].hi, rest[end].hi
    side = length(rest) == 1 ? rest[1] : Condition(c.op, rest, rest[1].lo, last)
    if c.op === :&&
        store!(alive(ci, side), value!(new, side)..., last)
        reached!(new, alive(ci, side), Core.GotoNode(meet), Any, last)
        here!(new, otherwise)
        reached!(new, !held, Expr(:(=), hidden, false), Core.Const(false), last)
        held || push!(types, Core.Const(false))
    else
        live = alive(ci, tested[1]) && t !== Core.Const(false)
        store!(live, v, v isa Core.SlotNumber ? Core.Const(true) : t, k)
        reached!(new, live, Core.GotoNode(meet), Any, k)
        here!(new, otherwise)
        store!(alive(ci, side), value!(new, side)..., last)
    end
    here!(new, meet)
    t = isempty(types) ? Union{} : all(t -> t == types[1], types) ? types[1] : Bool
    return reached!(new, alive(ci, c), hidden, t, last), t
end
