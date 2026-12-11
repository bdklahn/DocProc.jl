const PLAINTEXT_EXTENSIONS = (".md", ".markdown", ".txt", ".text")

# Source code handled by `PlainTextProcessor` (opt-in). Data/config formats such as `.json`,
# `.yaml`, `.toml` are left to Docling, which fences them itself.
const CODE_LANGUAGES = Dict{String,String}(
    ".jl" => "julia", ".py" => "python", ".rs" => "rust", ".go" => "go", ".c" => "c",
    ".h" => "c", ".cpp" => "cpp", ".hpp" => "cpp", ".cc" => "cpp", ".cs" => "csharp",
    ".java" => "java", ".kt" => "kotlin", ".swift" => "swift", ".js" => "javascript",
    ".mjs" => "javascript", ".ts" => "typescript", ".tsx" => "tsx", ".jsx" => "jsx",
    ".css" => "css", ".sql" => "sql", ".sh" => "bash", ".bash" => "bash", ".zsh" => "bash",
    ".rb" => "ruby", ".php" => "php", ".lua" => "lua", ".r" => "r", ".scala" => "scala",
)

"""
    classify_extension(ext) -> Symbol

Coarse file kind from an extension (case-insensitive, leading dot):
`:text`, `:code`, `:pdf`, `:image`, `:document` (Docling formats) or `:unknown`.
"""
function classify_extension(ext::AbstractString)::Symbol
    e = lowercase(String(ext))
    e in PLAINTEXT_EXTENSIONS && return :text
    haskey(CODE_LANGUAGES, e) && return :code
    e == ".pdf" && return :pdf
    # Check OarOCR before Docling: Docling.SUPPORTED_EXTENSIONS also lists images/.pdf (which require ONNX models there).
    e in OarOCR.INPUT_EXTENSIONS && return :image
    e in Docling.SUPPORTED_EXTENSIONS && return :document
    return :unknown
end

"""
    Router(; include_code = false, pdf_strategy = :ocr, overrides = Dict())

Chooses a backend per [`DocInput`](@ref). [`route`](@ref) returns one of
`:plaintext`, `:docling`, `:ocr` or `:skip`.

- `pdf_strategy`: `:ocr` (OarOCR), `:text_layer` (Docling text layer only) or `:auto`
  (Docling text layer first; the caller falls back to OCR when no text layer exists).
- `overrides`: extension (e.g. `".log"`) => target, replacing the default routing.
"""
struct Router
    include_code::Bool
    pdf_strategy::Symbol
    overrides::Dict{String,Symbol}
end

const _TARGETS = (:plaintext, :docling, :ocr, :skip)

function Router(;
    include_code::Bool = false,
    pdf_strategy::Symbol = :ocr,
    overrides::AbstractDict = Dict{String,Symbol}(),
)
    pdf_strategy in (:ocr, :text_layer, :auto) ||
        throw(ArgumentError("pdf_strategy must be :ocr, :text_layer or :auto, got :$pdf_strategy"))
    ov = Dict{String,Symbol}()
    for (k, v) in overrides
        v in _TARGETS || throw(ArgumentError("override target must be one of $_TARGETS, got :$v"))
        ov[lowercase(String(k))] = v
    end
    return Router(include_code, pdf_strategy, ov)
end

"""
    route(router, input::DocInput) -> Symbol
"""
function route(r::Router, input::DocInput)::Symbol
    haskey(r.overrides, input.ext) && return r.overrides[input.ext]
    kind = input.kind
    kind === :text && return :plaintext
    kind === :code && return r.include_code ? :plaintext : :skip
    kind === :image && return :ocr
    kind === :document && return :docling
    kind === :pdf && return r.pdf_strategy === :ocr ? :ocr : :docling
    return :skip
end
