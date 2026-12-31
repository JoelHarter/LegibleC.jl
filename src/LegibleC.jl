# Julia in, C out — C that reads as if a careful engineer wrote it by hand. `transpile`
# is the whole interface; everything else is the machinery behind it, in the module so
# that a user's own `shape` or `index` is a different name from the transpiler's.
module LegibleC

# The transpiler's own code is run without type inference. On Julia 1.13.4 to 1.13.6, inferring
# it does not finish in minutes (JuliaLang/julia#65055), and on any version the first call is
# sooner without. The functions being transpiled are inferred as ever: they are in modules of
# their own, and so is the Julia written here to be transpiled (`Power`, in `power.jl`).
Base.Experimental.@compiler_options compile=min infer=false

using StaticArrays
using LinearAlgebra
using Printf

export transpile, @transpile

include("c.jl")          # the emitter, which includes the rest
include("transpile.jl")  # the API: targets to instances, names, the file

end # module LegibleC
