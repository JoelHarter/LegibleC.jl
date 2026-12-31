# What Julia 1.14 lowers in another way than 1.13 (`src/lowering.jl`): conditions that mix `&&`
# and `||`, variables of Julia's own beside one of the author's called `tmp`, functions made
# inside a function, loops that are a value, the lines under a docstring. Every answer is the
# same on every Julia, and so is the C where its text is tested.
module Lowering
using Test, StaticArrays
import Main: Case, check, csource

# `tmp` is what Julia 1.14 calls the variable a value goes through on its way into a declared type.
swapped(a::Float64, b::Float64) = (tmp = a; a = b; b = tmp; a - 2b)
tmpargument(tmp::Int64) = (tmp = tmp + 1; tmp * tmp)
function tmpdeclared(x::Int64)
    tmp::Float64 = x
    y::Float64 = tmp + 1
    tmp = 2y
    return tmp + y
end
function tmpreturned(tmp::Int64)::Float64
    tmp > 3 && return tmp
    tmp += 1
    return tmp / 2
end
function tmploop(n::Int64)
    tmp = 0
    for k in 1:n
        tmp += k
    end
    return tmp
end

function mixed(a::Bool, b::Bool, c::Bool, d::Bool)
    r = 0
    if a && (b || c && d)
        r += 1
    end
    if (a || b) && (c || d)
        r += 2
    else
        r += 4
    end
    if (a && b || c) && d || a && !c
        r += 8
    elseif a || (b && (c || d))
        r += 16
    else
        r += 32
    end
    return r
end
function nestedif(a::Bool, b::Bool, c::Bool)
    r = 1
    if a
        r = 2
        if b || c
            r = 3
        end
    end
    return r
end
function nestedalone(a::Bool, b::Bool, c::Bool)
    r = 1
    if a
        if b || c
            r = 3
        end
    end
    return r
end
function heavypart(a::Bool, b::Bool, v::SVector{3, Float64})
    r = 0
    if a && (b || sum(v .* v) > 2.0)      # the last part needs a line of its own
        r = 1
    else
        r = 2
    end
    return r
end
function chosenpart(a::Bool, x::Float64, y::Float64)
    a && ((x > 0 ? x : -x) > y || y < 0) && return 1
    return 2
end
function bracketed(a::Bool, b::Bool, c::Bool, d::Bool)
    r = 0
    if c
        if ((a || c) || b) || d              # Julia knows that `c` holds, and that nothing after it is asked
            r += 1
        end
        r = 3r + 1
    end
    ((a && !b) && (a || c) || (c || d) && (b && !a)) && return r
    if !a && (b || (c || d) && !b)
        r += 7
    end
    return -r
end
function mixedwhile(n::Int64, a::Bool)
    k = 0
    while k < n && (a || k < 3) || k == 0
        k += 1
        k % 4 == 3 && (a || k > 5) && continue
        k > 20 && break
    end
    return k
end
flagged(x::Float64, y::Float64) = (big = x > y; small = x < -y; both = big || small; both && (big || y > 0) ? 1.0 : 2.0)

function captured(a::Float64, v::SVector{3, Float64})
    g = x -> a * x + 1.0
    w = map(x -> g(x) - a, v)
    return w[1] + g(w[2]) + sum(x -> x * a, v)
end
function looped(v::SVector{4, Float64})
    s = 0.0
    @inbounds for k in 1:4
        v[k] < 0 && break
        s += v[k]
    end
    @inbounds for i in 1:2, j in 3:4
        s += v[i] * v[j]
    end
    return s
end
function looplast!(v::MVector{4, Float64})
    @inbounds for k in 2:4
        v[k] += v[k-1]
    end
end

"""
A docstring is a macro around the function.
"""
function documented(x::Float64)
    # First.
    y = 2x      # twice
    # Then.
    return y + 1
end

const B = (false, true)
@testset "lowering" begin
    src = check("lowering", [Case(swapped, 1.0, 5.0); Case(tmpargument, 4); Case(tmpdeclared, 3); [Case(tmpreturned, n) for n in (2, 5)]; Case(tmploop, 4);
        [Case(f, a, b, c, d) for f in (mixed, bracketed) for a in B for b in B for c in B for d in B];
        [Case(f, a, b, c) for f in (nestedif, nestedalone) for a in B for b in B for c in B];
        [Case(heavypart, a, b, v) for a in B for b in B for v in (SVector(0.1, 0.2, 0.3), SVector(1.0, 2.0, 3.0))];
        [Case(chosenpart, a, x, y) for a in B for x in (-2.0, 0.5) for y in (-1.0, 1.0)];
        [Case(mixedwhile, n, a) for n in (0, 2, 9, 40) for a in B];
        [Case(flagged, x, y) for x in (-3.0, 0.0, 3.0) for y in (-1.0, 1.0)];
        Case(captured, 2.0, SVector(1.0, -2.0, 0.5)); Case(looped, SVector(1.0, 2.0, 3.0, 4.0)); Case(looped, SVector(1.0, -2.0, 3.0, 4.0));
        Case(looplast!, MVector(1.0, 2.0, 3.0, 4.0)); Case(documented, 1.5)])
    @test occursin("if (a && (b || (c && d))) {", src) && occursin("if ((a || b) && (c || d)) {", src)
    @test occursin("} else if (a || (b && (c || d))) {", src)
    @test occursin("double tmp = (double)x;", src) && occursin("double y = tmp + 1;", src)
    text = csource("documentedtext", documented)
    @test occursin("{\n    // First.\n    // y = 2x      # twice\n    double y = 2 * x;\n\n    // Then.\n", text)
end

# `max` and `min` of a signed and an unsigned integer: compared as the numbers they are from
# Julia 1.14 on, and converted to one type first before that, where a negative number is an error.
larger(a::Int64, b::UInt64) = max(a, b)
smaller(a::Int64, b::UInt64) = min(a, b)
larger32(a::UInt32, b::Int32) = max(a, b)
smaller32(a::UInt32, b::Int32) = min(a, b)
largest(a::UInt64, b::Int64, c::UInt8) = max(a, b, c)
smallest8(a::Int8, b::UInt64) = min(a, b)
largereach(a::SVector{3, Int64}, b::SVector{3, UInt64}) = max.(a, b)
smallereach(a::SVector{3, UInt32}, b::SVector{3, Int32}) = min.(a, b)
answers(f, x...) = try f(x...); true catch; false end
@testset "signed and unsigned" begin
    signed, unsigned = (0, 5, 7, typemax(Int64), -1, typemin(Int64)), (UInt64(0), UInt64(6), typemax(UInt64))
    # Before 1.14 the C of `max.(a, b)` compares two types too, and `gcc -Wall` warns.
    vectors = Main.LegibleC.truemax ? signed : ()
    cases = [[Case(f, a, b) for f in (larger, smaller) for a in signed for b in unsigned];
             [Case(f, b % UInt32, a % Int32) for f in (larger32, smaller32) for a in signed for b in unsigned];
             [Case(largest, b, a, 0x06) for a in signed for b in unsigned]; [Case(smallest8, a % Int8, b) for a in signed for b in unsigned];
             [Case(largereach, SVector(0, a, 3), SVector{3, UInt64}(1, 2, b)) for a in vectors for b in unsigned];
             [Case(smallereach, SVector{3, UInt32}(1, 9, b % UInt32), SVector{3, Int32}(0, a % Int32, 3)) for a in vectors for b in unsigned]]
    check("signs", filter(c -> answers(c.f, c.args...), cases))
end
end
