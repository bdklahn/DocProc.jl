"""
    DocInput(path; root = dirname(path))

Descriptor of a file to process. `kind` is the coarse type from [`classify_extension`](@ref):
`:text`, `:code`, `:pdf`, `:image`, `:document`, or `:unknown`.
"""
struct DocInput
    path::String
    relpath::String
    ext::String
    kind::Symbol
    size::Int
end

function DocInput(path::AbstractString; root::AbstractString = dirname(abspath(path)))
    p = String(path)
    ext = lowercase(splitext(p)[2])
    return DocInput(p, relpath(abspath(p), abspath(root)), ext, classify_extension(ext), Int(filesize(p)))
end

"""
    ProcessedDoc

Normalized result of processing one file. `format` is one of `:markdown`, `:text`, `:json`.
`content` may be empty when output was written to `output_path` and content is not retained.
"""
struct ProcessedDoc
    content::String
    format::Symbol
    source_path::String
    output_path::Union{Nothing,String}
    processor::Symbol
    metadata::Dict{Symbol,Any}
end

function ProcessedDoc(
    content::AbstractString,
    source_path::AbstractString,
    processor::Symbol;
    format::Symbol = :markdown,
    output_path::Union{Nothing,AbstractString} = nothing,
    metadata::AbstractDict{Symbol} = Dict{Symbol,Any}(),
)
    return ProcessedDoc(
        String(content), format, String(source_path),
        output_path === nothing ? nothing : String(output_path),
        processor, Dict{Symbol,Any}(metadata),
    )
end

"""
    BatchResult

Outcome of a directory run: processed `docs`, `skipped` (`path => reason`, e.g. `:unsupported`,
`:up_to_date`, `:too_large`) and `failed` (`path => exception`).
"""
struct BatchResult
    docs::Vector{ProcessedDoc}
    skipped::Vector{Pair{String,Symbol}}
    failed::Vector{Pair{String,Exception}}
end

BatchResult() = BatchResult(ProcessedDoc[], Pair{String,Symbol}[], Pair{String,Exception}[])

"""
    AbstractProcessor

Backend interface. Implement [`processor_name`](@ref), [`supports`](@ref) and [`process`](@ref).
"""
abstract type AbstractProcessor end

"""
    processor_name(proc) -> Symbol
"""
function processor_name end

"""
    supports(proc, input::DocInput) -> Bool
"""
function supports end

"""
    process(proc, input::DocInput) -> ProcessedDoc
"""
function process end

"""
    process_batch(proc, inputs::Vector{DocInput}; kwargs...) -> Vector{ProcessedDoc}

Process several inputs with one processor. Defaults to a sequential loop; backends may override.
"""
process_batch(proc::AbstractProcessor, inputs::AbstractVector{DocInput}; kwargs...) =
    ProcessedDoc[process(proc, i; kwargs...) for i in inputs]
