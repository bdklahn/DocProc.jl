const CANONICAL_FORMATS = (:markdown, :text, :json)

function _check_format(format::Symbol)::Symbol
    format in CANONICAL_FORMATS ||
        throw(ArgumentError("format must be one of $CANONICAL_FORMATS, got :$format"))
    return format
end

"""
    docling_format(format::Symbol) -> Symbol

Translate a canonical output format (`:markdown`, `:text`, `:json`) to Docling's `to` value.
"""
docling_format(format::Symbol)::Symbol = _check_format(format) === :markdown ? :md : format

"""
    oar_format(mode::Symbol, format::Symbol) -> String

Translate a canonical output format to OarOCR's `format` string. `:text` is only available in
`:indra` mode.
"""
function oar_format(mode::Symbol, format::Symbol)::String
    _check_format(format)
    format === :text && mode !== :indra &&
        throw(ArgumentError("format :text is only supported by OCR mode :indra, not :$mode"))
    return format === :markdown ? "markdown" : String(format)
end

_finish(content::AbstractString, format::Symbol)::String =
    format === :markdown ? normalize_markdown(content) : String(content)

# ---------------------------------------------------------------------------------------------
# Docling

"""
    DoclingProcessor(; convert_fn = Docling.convert_document, options = (;), text_layer_only = false)

Converts Office/iWork/ODF/web/data documents (and PDFs) with `Docling`. `options` are forwarded
as Docling `options` (e.g. `(images = "embedded",)`). With `text_layer_only = true`, PDFs use the
embedded text layer only (no ML models). `convert_fn(path; to, options)` is injectable for tests.
"""
struct DoclingProcessor{F} <: AbstractProcessor
    convert_fn::F
    options::NamedTuple
    text_layer_only::Bool
end

DoclingProcessor(;
    convert_fn = Docling.convert_document,
    options = (;),
    text_layer_only::Bool = false,
) = DoclingProcessor(convert_fn, NamedTuple(options), text_layer_only)

processor_name(::DoclingProcessor) = :docling

supports(::DoclingProcessor, input::DocInput) = input.kind in (:document, :pdf)

function process(proc::DoclingProcessor, input::DocInput; format::Symbol = :markdown)::ProcessedDoc
    supports(proc, input) || throw(ArgumentError("DoclingProcessor cannot handle $(input.path)"))
    to = docling_format(format)
    opts = input.kind === :pdf && proc.text_layer_only ?
        merge(proc.options, (; text_layer_only = true)) : proc.options
    t0 = time()
    out = proc.convert_fn(input.path; to, options = isempty(opts) ? nothing : opts)
    meta = Dict{Symbol,Any}(:size => input.size, :relpath => input.relpath, :seconds => time() - t0)
    return ProcessedDoc(_finish(out, format), input.path, :docling; format, metadata = meta)
end

# ---------------------------------------------------------------------------------------------
# OarOCR

const OCR_MODES = (:parse_doc, :indra, :structure)
const _OAR_PROCESSOR_NAMES = Dict(:parse_doc => :oar_parse, :indra => :oar_indra, :structure => :oar_structure)

function _oar_run(mode::Symbol, path::String; format::String, options...)::String
    mode === :parse_doc && return OarOCR.parse_doc(path; format, options...)
    mode === :indra && return OarOCR.indra(path; format, options...)
    mode === :structure && return OarOCR.structure(path; format, options...)
    throw(ArgumentError("unknown OCR mode :$mode"))
end

function _oar_batch(mode::Symbol, paths::Vector{String}; format::String, options...)::Vector{String}
    fn = mode === :parse_doc ? OarOCR.parse_doc : mode === :indra ? OarOCR.indra :
         mode === :structure ? OarOCR.structure : throw(ArgumentError("unknown OCR mode :$mode"))
    return OarOCR.ocr_batch(fn, paths; format, options...)
end

"""
    OarOCRProcessor(; mode = :structure, options = (;), run_fn = DocProc._oar_run, batch_fn = ...)

OCR for PDFs and raster images via `OarOCR`. `mode` is `:structure` (layout + tables; default,
verified end to end), `:parse_doc` (vision-language model, `PaddlePaddle/PaddleOCR-VL-1.8`; also
verified) or `:indra` (fast ONNX OCR, supports `:text` output and math; currently fails to
download its models with `oar` 0.11.2).
`options` are forwarded as keyword arguments (`pages`, `dpi`, `device`, ...).

`process` runs one `oar` call per file. [`process_batch`](@ref) runs a single call for many files
(model weights load once) via `OarOCR.ocr_batch`; it falls back to per-file calls for `:json`.
`run_fn(mode, path; format, options...)` and `batch_fn(mode, paths; format, options...)` (returning
one string per path) are injectable for tests; a custom `run_fn` without `batch_fn` disables batching.
"""
struct OarOCRProcessor{F,B} <: AbstractProcessor
    run_fn::F
    batch_fn::B
    mode::Symbol
    options::NamedTuple
end

function OarOCRProcessor(;
    mode::Symbol = :structure,
    options = (;),
    run_fn = _oar_run,
    batch_fn = run_fn === _oar_run ? _oar_batch : nothing,
)
    mode in OCR_MODES || throw(ArgumentError("mode must be one of $OCR_MODES, got :$mode"))
    return OarOCRProcessor(run_fn, batch_fn, mode, NamedTuple(options))
end

processor_name(proc::OarOCRProcessor) = _OAR_PROCESSOR_NAMES[proc.mode]

# Point users at `mode` when `oar` fails (e.g. a mode whose models cannot be downloaded).
function _with_mode_hint(f, proc::OarOCRProcessor)
    try
        return f()
    catch err
        err isa OarOCR.OarOCRError || rethrow()
        others = join((":" * String(m) for m in OCR_MODES if m !== proc.mode), " or ")
        throw(OarOCR.OarOCRError("$(err.message)\n(OCR mode :$(proc.mode); another mode may work: $others)", err.exitcode))
    end
end

supports(::OarOCRProcessor, input::DocInput) = input.kind in (:image, :pdf)

"""
    batching_supported(proc::OarOCRProcessor, format::Symbol) -> Bool

Whether [`process_batch`](@ref) can run one `oar` call for several files.
"""
batching_supported(proc::OarOCRProcessor, format::Symbol)::Bool =
    proc.batch_fn !== nothing && format in (:markdown, :text)

function process_batch(
    proc::OarOCRProcessor,
    inputs::AbstractVector{DocInput};
    format::Symbol = :markdown,
)::Vector{ProcessedDoc}
    (length(inputs) < 2 || !batching_supported(proc, format)) &&
        return ProcessedDoc[process(proc, i; format) for i in inputs]
    all(i -> supports(proc, i), inputs) ||
        throw(ArgumentError("OarOCRProcessor cannot handle every input in the batch"))
    fmt = oar_format(proc.mode, format)
    t0 = time()
    outs = _with_mode_hint(proc) do
        proc.batch_fn(proc.mode, String[i.path for i in inputs]; format = fmt, proc.options...)
    end
    length(outs) == length(inputs) ||
        throw(ArgumentError("batch_fn returned $(length(outs)) results for $(length(inputs)) inputs"))
    secs = (time() - t0) / length(inputs)
    return ProcessedDoc[
        ProcessedDoc(
            _finish(format === :markdown ? _clean_ocr(out) : out, format), i.path, processor_name(proc); format,
            metadata = Dict{Symbol,Any}(:size => i.size, :relpath => i.relpath, :seconds => secs, :batched => true),
        ) for (i, out) in zip(inputs, outs)
    ]
end

# `oar parse` prefixes pages with `<!-- /abs/path/file.pdf: page N -->`; keep the page marker, drop the path.
_clean_ocr(s::AbstractString)::String = replace(String(s), r"<!-- [^\n]*?: page (\d+) -->" => s"<!-- page \1 -->")

function process(proc::OarOCRProcessor, input::DocInput; format::Symbol = :markdown)::ProcessedDoc
    supports(proc, input) || throw(ArgumentError("OarOCRProcessor cannot handle $(input.path)"))
    fmt = oar_format(proc.mode, format)
    t0 = time()
    out = _with_mode_hint(proc) do
        proc.run_fn(proc.mode, input.path; format = fmt, proc.options...)
    end
    meta = Dict{Symbol,Any}(:size => input.size, :relpath => input.relpath, :seconds => time() - t0)
    return ProcessedDoc(_finish(format === :markdown ? _clean_ocr(out) : out, format), input.path, processor_name(proc); format, metadata = meta)
end

# ---------------------------------------------------------------------------------------------
# PDF auto strategy

_no_text_layer(err::Docling.DoclingError) = occursin("no embedded text layer", err.message)

"""
    process_auto(docling::DoclingProcessor, ocr::OarOCRProcessor, input::DocInput; format = :markdown)

PDF strategy `:auto`: try Docling's text layer first and fall back to OCR when the PDF has no
text layer or the result is blank. The returned metadata has `:fallback => true` after a fallback.
Other Docling errors propagate.
"""
function process_auto(
    docling::DoclingProcessor,
    ocr::OarOCRProcessor,
    input::DocInput;
    format::Symbol = :markdown,
)::ProcessedDoc
    input.kind === :pdf || throw(ArgumentError("process_auto only handles PDFs, got $(input.path)"))
    tl = DoclingProcessor(docling.convert_fn, docling.options, true)
    reason = try
        doc = process(tl, input; format)
        isempty(strip(doc.content)) || return doc
        :empty_text_layer
    catch err
        err isa Docling.DoclingError && _no_text_layer(err) || rethrow()
        :no_text_layer
    end
    doc = process(ocr, input; format)
    doc.metadata[:fallback] = true
    doc.metadata[:fallback_reason] = reason
    return doc
end

# ---------------------------------------------------------------------------------------------
# Prewarming

"""
    prewarm!(; docling = true, ocr = false, backend = OarOCR.detect_backend()) -> NamedTuple

Ensure backend binaries/artifacts are installed and ready (`Docling.ensure_installed()` and/or
`OarOCR.prewarm!(; backend)`). Returns `(; docling = path_or_nothing, ocr = path_or_nothing)`.
Note that `OarOCR.prewarm!` compiles the `oar` binary only; model weights still download on
first OCR call.
"""
function prewarm!(;
    docling::Bool = true,
    ocr::Bool = false,
    backend::AbstractString = OarOCR.detect_backend(),
)::NamedTuple{(:docling, :ocr),Tuple{Union{Nothing,String},Union{Nothing,String}}}
    docling_path = docling ? Docling.ensure_installed() : nothing
    ocr_path = ocr ? OarOCR.prewarm!(; backend) : nothing
    return (; docling = docling_path, ocr = ocr_path)
end
