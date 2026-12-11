@testitem "Code quality (Aqua.jl)" begin
    using Aqua, DocProc
    # Docling/OarOCR are local path sources without registry compat entries.
    Aqua.test_all(DocProc; deps_compat = (ignore = [:Docling, :OarOCR], check_extras = false))
end

@testitem "Code linting (JET.jl)" begin
    using JET, DocProc
    JET.test_package(DocProc; target_modules = (DocProc,))
end
