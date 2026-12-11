using DocProc
using Test
using Aqua
using JET

@testset "DocProc.jl" begin
    @testset "Code quality (Aqua.jl)" begin
        Aqua.test_all(DocProc)
    end
    @testset "Code linting (JET.jl)" begin
        JET.test_package(DocProc; target_defined_modules = true)
    end
    # Write your tests here.
end
