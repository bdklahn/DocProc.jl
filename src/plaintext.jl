"""
    PlainTextProcessor(; max_bytes = 10_000_000)

Passthrough for Markdown/text files (UTF-8 sanitized, Markdown normalized) and, for source files,
a language-tagged fenced code block.
"""
struct PlainTextProcessor <: AbstractProcessor
    max_bytes::Int
end

PlainTextProcessor(; max_bytes::Integer = 10_000_000) = PlainTextProcessor(Int(max_bytes))

processor_name(::PlainTextProcessor) = :plaintext

supports(::PlainTextProcessor, input::DocInput) = input.kind in (:text, :code)

function _sanitize_utf8(bytes::Vector{UInt8})::Tuple{String,Bool}
    s = String(bytes)
    isvalid(s) && return s, false
    return String(map(c -> isvalid(c) ? c : '\uFFFD', collect(s))), true
end

# Fence long enough to contain any backtick run in `code`.
function _fence_code(code::AbstractString, lang::AbstractString)::String
    longest = 0
    for m in eachmatch(r"`+", code)
        longest = max(longest, length(m.match))
    end
    fence = "`"^max(3, longest + 1)
    body = endswith(code, "\n") ? code : code * "\n"
    return string(fence, lang, "\n", body, fence, "\n")
end

function process(proc::PlainTextProcessor, input::DocInput; format::Symbol = :markdown)::ProcessedDoc
    supports(proc, input) || throw(ArgumentError("PlainTextProcessor cannot handle $(input.path)"))
    format in (:markdown, :text) ||
        throw(ArgumentError("PlainTextProcessor supports :markdown and :text output, got :$format"))
    input.size <= proc.max_bytes ||
        throw(ArgumentError("$(input.path) is $(input.size) bytes, over max_bytes=$(proc.max_bytes)"))
    text, repaired = _sanitize_utf8(read(input.path))
    text = replace(text, "\r\n" => "\n", '\r' => '\n')
    content = if format === :text
        text
    elseif input.kind === :code
        _fence_code(text, get(CODE_LANGUAGES, input.ext, ""))
    else
        normalize_markdown(text)
    end
    meta = Dict{Symbol,Any}(:size => input.size, :relpath => input.relpath)
    repaired && (meta[:warning] = "invalid UTF-8 replaced with U+FFFD")
    return ProcessedDoc(content, input.path, :plaintext; format, metadata = meta)
end
