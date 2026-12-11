const _FENCE_RE = r"^ {0,3}(`{3,}|~{3,})"

"""
    normalize_markdown(s) -> String

Fence-aware cleanup: `\\r\\n`/`\\r` → `\\n`, trailing whitespace trimmed (a two-space hard break is
kept as exactly two spaces), runs of blank lines collapsed to one, leading/trailing blank lines
removed, and a single final newline. Fenced code blocks are left untouched.
"""
function normalize_markdown(s::AbstractString)::String
    text = replace(String(s), "\r\n" => "\n", '\r' => '\n')
    out = String[]
    fence_char = '\0'
    fence_len = 0
    blank = false
    for line in split(text, '\n')
        m = match(_FENCE_RE, line)
        if fence_char != '\0'  # inside a fence: copy verbatim, look for the closer
            push!(out, line)
            if m !== nothing
                marker = m.captures[1]::SubString{String}
                if marker[1] == fence_char && length(marker) >= fence_len &&
                   all(isspace, line[(m.match.ncodeunits + 1):end])
                    fence_char = '\0'
                end
            end
            continue
        end
        if m !== nothing
            marker = m.captures[1]::SubString{String}
            info = SubString(line, m.match.ncodeunits + 1)
            # CommonMark: backtick fence info strings cannot contain backticks (prevents ```foo``` from opening a fence)
            if marker[1] == '~' || !occursin('`', info)
                fence_char = marker[1]
                fence_len = length(marker)
                blank = false
                push!(out, line)
                continue
            end
        end
        stripped = rstrip(line)
        if isempty(stripped)
            blank && continue
            blank = true
            !isempty(out) && (out[end] = rstrip(out[end]))  # hard break before a blank line is meaningless
            push!(out, "")
        else
            blank = false
            push!(out, endswith(line, "  ") ? stripped * "  " : stripped)
        end
    end
    while !isempty(out) && isempty(first(out))
        popfirst!(out)
    end
    while !isempty(out) && isempty(last(out))
        pop!(out)
    end
    isempty(out) && return ""
    # a trailing hard break has nothing to break
    out[end] = rstrip(out[end]) == out[end] ? out[end] : rstrip(out[end])
    return join(out, '\n') * "\n"
end

function _yaml_string(s::AbstractString)::String
    io = IOBuffer()
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif iscntrl(c)
            print(io, "\\u", string(UInt32(c); base = 16, pad = 4))
        else
            print(io, c)
        end
    end
    print(io, '"')
    return String(take!(io))
end

_yaml_value(v::Bool) = v ? "true" : "false"
_yaml_value(v::Integer) = string(v)
_yaml_value(v::AbstractFloat) = isfinite(v) ? string(v) : _yaml_string(string(v))
_yaml_value(v) = _yaml_string(string(v))

"""
    yaml_frontmatter(pairs) -> String

Render `key => value` pairs as a YAML frontmatter block (including the trailing blank line).
Strings are always double-quoted and escaped, so `:`, `#`, quotes and newlines are safe.
Keys must match `[A-Za-z_][A-Za-z0-9_-]*`.
"""
function yaml_frontmatter(pairs)::String
    io = IOBuffer()
    println(io, "---")
    for (k, v) in pairs
        key = String(k)
        occursin(r"^[A-Za-z_][A-Za-z0-9_-]*$", key) ||
            throw(ArgumentError("invalid frontmatter key: $(repr(key))"))
        println(io, key, ": ", _yaml_value(v))
    end
    println(io, "---")
    println(io)
    return String(take!(io))
end

"""
    with_frontmatter(doc::ProcessedDoc; extra = ()) -> ProcessedDoc

Prepend YAML frontmatter (`source`, `processor`, plus `extra` pairs) to a Markdown document.
"""
function with_frontmatter(doc::ProcessedDoc; extra = ())::ProcessedDoc
    doc.format === :markdown || throw(ArgumentError("frontmatter requires :markdown output, got :$(doc.format)"))
    fm = yaml_frontmatter(Any["source" => doc.source_path, "processor" => String(doc.processor), extra...])
    return ProcessedDoc(
        fm * doc.content, doc.format, doc.source_path, doc.output_path, doc.processor, doc.metadata,
    )
end
