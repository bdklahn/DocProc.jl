using Base64: base64decode

const _DATA_IMG_RE = r"!\[([^\]]*)\]\(data:image/([a-zA-Z0-9.+-]+);base64,([A-Za-z0-9+/=\s]+)\)"

const _MIME_EXT = Dict{String,String}(
    "png" => ".png",
    "jpeg" => ".jpg",
    "jpg" => ".jpg",
    "webp" => ".webp",
    "bmp" => ".bmp",
    "tiff" => ".tiff",
    "tif" => ".tif",
    "gif" => ".gif",
)

_u32le(b::Vector{UInt8}, i::Int) =
    UInt32(b[i]) | (UInt32(b[i+1]) << 8) | (UInt32(b[i+2]) << 16) | (UInt32(b[i+3]) << 24)

_u32be(b::Vector{UInt8}, i::Int) =
    (Int(b[i]) << 24) | (Int(b[i+1]) << 16) | (Int(b[i+2]) << 8) | Int(b[i+3])

function _image_dimensions(b::Vector{UInt8})::Union{Nothing,Tuple{Int,Int}}
    n = length(b)
    # PNG: 8-byte signature + IHDR width/height at 17..24
    if n >= 24 && b[1] == 0x89 && b[2] == 0x50 && b[3] == 0x4e && b[4] == 0x47 &&
       b[5] == 0x0d && b[6] == 0x0a && b[7] == 0x1a && b[8] == 0x0a
        return (_u32be(b, 17), _u32be(b, 21))
    end
    # GIF87a / GIF89a
    if n >= 10 && b[1] == UInt8('G') && b[2] == UInt8('I') && b[3] == UInt8('F') &&
       b[4] == UInt8('8') && (b[5] == UInt8('7') || b[5] == UInt8('9')) && b[6] == UInt8('a')
        return (Int(b[7]) | (Int(b[8]) << 8), Int(b[9]) | (Int(b[10]) << 8))
    end
    # BMP
    if n >= 26 && b[1] == UInt8('B') && b[2] == UInt8('M')
        w = Int(reinterpret(Int32, _u32le(b, 19)))
        h = abs(Int(reinterpret(Int32, _u32le(b, 23))))
        return (w, h)
    end
    # JPEG: scan markers for SOF0..SOF15 (excluding DHT 0xC4, JPG 0xC8, DAC 0xCC)
    if n >= 4 && b[1] == 0xff && b[2] == 0xd8
        pos = 3
        while pos <= n
            b[pos] == 0xff || break
            while pos <= n && b[pos] == 0xff
                pos += 1
            end
            pos > n && break
            marker = b[pos]
            (marker == 0xd9 || marker == 0xda) && break
            if marker == 0x00 || marker == 0x01 || (0xd0 <= marker <= 0xd7)
                pos += 1
                continue
            end
            pos + 2 > n && break
            seglen = (Int(b[pos+1]) << 8) | Int(b[pos+2])
            seglen < 2 && break
            if 0xc0 <= marker <= 0xcf && marker ∉ (0xc4, 0xc8, 0xcc)
                pos + 8 > n && break
                h = (Int(b[pos+4]) << 8) | Int(b[pos+5])
                w = (Int(b[pos+6]) << 8) | Int(b[pos+7])
                return (w, h)
            end
            pos += 1 + seglen
        end
    end
    return nothing
end

function _run_image_ocr(ocr::OarOCRProcessor, inputs::Vector{DocInput})::Tuple{Vector{String},Int}
    if length(inputs) > 1
        try
            docs = process_batch(ocr, inputs; format = :markdown)
            return String[String(strip(d.content)) for d in docs], 0
        catch
            # fall back per-file if a batch fails
        end
    end
    texts = Vector{String}(undef, length(inputs))
    failed = 0
    for (k, inp) in enumerate(inputs)
        try
            texts[k] = String(strip(process(ocr, inp; format = :markdown).content))
        catch
            texts[k] = ""
            failed += 1
        end
    end
    return texts, failed
end

"""
    enrich_embedded_images(doc::ProcessedDoc, ocr::OarOCRProcessor; min_bytes = 1024, min_dim = 32) -> ProcessedDoc

Replace inline `![...](data:image/<fmt>;base64,...)` blobs in a Markdown `ProcessedDoc` with
OCR text from `ocr`. Identical payloads are deduplicated by content, tiny icons/images below
`min_bytes` or `min_dim` pixels (when dimensions can be parsed) and unsupported formats (such as
SVG) are skipped, and any filtered/empty image becomes `<!-- image -->` so base64 blobs are
never left in LLM output.
"""
function enrich_embedded_images(
    doc::ProcessedDoc,
    ocr::OarOCRProcessor;
    min_bytes::Integer = 1024,
    min_dim::Integer = 32,
)::ProcessedDoc
    doc.format === :markdown ||
        throw(ArgumentError("enrich_embedded_images requires :markdown output, got :$(doc.format)"))
    min_b = Int(min_bytes)
    min_d = Int(min_dim)
    matches = collect(eachmatch(_DATA_IMG_RE, doc.content))
    isempty(matches) && return doc

    seen = Dict{Vector{UInt8},Int}()
    unique_imgs = Tuple{Vector{UInt8},String}[]
    slot_for_match = zeros(Int, length(matches))
    filtered = 0

    for (i, m) in enumerate(matches)
        ext = get(_MIME_EXT, lowercase(m.captures[2]::SubString{String}), "")
        if isempty(ext)
            filtered += 1
            continue
        end
        raw_b64 = replace(m.captures[3]::SubString{String}, r"\s+" => "")
        bytes = try
            base64decode(raw_b64)
        catch
            UInt8[]
        end
        if length(bytes) < min_b
            filtered += 1
            continue
        end
        dims = _image_dimensions(bytes)
        if dims !== nothing && (dims[1] < min_d || dims[2] < min_d)
            filtered += 1
            continue
        end
        idx = get!(seen, bytes) do
            push!(unique_imgs, (bytes, ext))
            length(unique_imgs)
        end
        slot_for_match[i] = idx
    end

    ocr_texts = String[]
    failed = 0
    if !isempty(unique_imgs)
        ocr_texts, failed = mktempdir() do tmp
            inputs = DocInput[]
            for (k, (bytes, ext)) in enumerate(unique_imgs)
                p = joinpath(tmp, string(k, ext))
                write(p, bytes)
                push!(inputs, DocInput(p; root = tmp))
            end
            _run_image_ocr(ocr, inputs)
        end
    end

    ocred = count(!isempty, ocr_texts)
    io = IOBuffer()
    cursor = 1
    for (i, m) in enumerate(matches)
        if m.offset > cursor
            write(io, SubString(doc.content, cursor, prevind(doc.content, m.offset)))
        end
        slot = slot_for_match[i]
        rep = slot == 0 ? "<!-- image -->" : (isempty(ocr_texts[slot]) ? "<!-- image -->" : ocr_texts[slot])
        write(io, rep)
        cursor = m.offset + ncodeunits(m.match)
    end
    if cursor <= ncodeunits(doc.content)
        write(io, SubString(doc.content, cursor))
    end

    meta = copy(doc.metadata)
    meta[:embedded_images] = (;
        total = length(matches),
        unique = length(unique_imgs),
        filtered,
        ocred,
        failed,
    )
    return ProcessedDoc(
        normalize_markdown(String(take!(io))),
        doc.format, doc.source_path, doc.output_path, doc.processor, meta,
    )
end
