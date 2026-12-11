_output_ext(format::Symbol)::String =
    format === :markdown ? ".md" : format === :text ? ".txt" : ".json"

function _dispatch(
    input::DocInput,
    router::Router,
    plaintext::PlainTextProcessor,
    docling::DoclingProcessor,
    ocr::OarOCRProcessor,
    format::Symbol;
    ocr_embedded_images::Bool = false,
    min_image_bytes::Integer = 1024,
    min_image_dim::Integer = 32,
)::ProcessedDoc
    target = route(router, input)
    if target === :skip
        throw(ArgumentError("no processor for $(input.path) (kind :$(input.kind))"))
    elseif target === :plaintext
        # an override may send e.g. `.log` here; treat it as text
        inp = input.kind in (:text, :code) ? input :
            DocInput(input.path, input.relpath, input.ext, :text, input.size)
        return process(plaintext, inp; format)
    elseif target === :docling
        inp = input.kind in (:document, :pdf) ? input :
            DocInput(input.path, input.relpath, input.ext, :document, input.size)
        if inp.kind === :pdf
            router.pdf_strategy === :auto && return process_auto(docling, ocr, inp; format)
            router.pdf_strategy === :text_layer &&
                return process(DoclingProcessor(docling.convert_fn, docling.options, true), inp; format)
        end
        if ocr_embedded_images && format === :markdown
            dl = DoclingProcessor(
                docling.convert_fn,
                merge(docling.options, (; images = "embedded")),
                docling.text_layer_only,
            )
            doc = process(dl, inp; format)
            return enrich_embedded_images(doc, ocr; min_bytes = min_image_bytes, min_dim = min_image_dim)
        end
        return process(docling, inp; format)
    end
    inp = input.kind in (:image, :pdf) ? input :
        DocInput(input.path, input.relpath, input.ext, :image, input.size)
    return process(ocr, inp; format)
end

function _finalize(
    doc::ProcessedDoc,
    output_path::Union{Nothing,String},
    frontmatter::Bool,
    retain_content::Bool,
)::ProcessedDoc
    frontmatter && (doc = with_frontmatter(doc))
    output_path === nothing && return doc
    mkpath(dirname(output_path))
    write(output_path, doc.content)
    return ProcessedDoc(
        retain_content ? doc.content : "", doc.format, doc.source_path, output_path, doc.processor, doc.metadata,
    )
end

"""
    process_file(path; router = Router(), format = :markdown, output_path = nothing,
                 frontmatter = false, ocr_embedded_images = false,
                 min_image_bytes = 1024, min_image_dim = 32,
                 root = dirname(path), plaintext, docling, ocr) -> ProcessedDoc

Route one file to a backend and process it. When `output_path` is given the result is also
written there. With `ocr_embedded_images = true` (and `format = :markdown`), Docling documents
are converted with `images = "embedded"` and non-trivial inline images are OCR'd in place.
Throws `ArgumentError` for files the router skips.
"""
function process_file(
    path::AbstractString;
    router::Router = Router(),
    format::Symbol = :markdown,
    output_path::Union{Nothing,AbstractString} = nothing,
    frontmatter::Bool = false,
    ocr_embedded_images::Bool = false,
    min_image_bytes::Integer = 1024,
    min_image_dim::Integer = 32,
    root::AbstractString = dirname(abspath(path)),
    plaintext::PlainTextProcessor = PlainTextProcessor(),
    docling::DoclingProcessor = DoclingProcessor(),
    ocr::OarOCRProcessor = OarOCRProcessor(),
)::ProcessedDoc
    isfile(path) || throw(ArgumentError("not a file: $path"))
    input = DocInput(path; root)
    doc = _dispatch(input, router, plaintext, docling, ocr, format; ocr_embedded_images, min_image_bytes, min_image_dim)
    return _finalize(doc, output_path === nothing ? nothing : String(output_path), frontmatter, true)
end

struct _Job
    input::DocInput
    output_path::Union{Nothing,String}
    ocr_pool::Bool
    batchable::Bool
end

_is_hidden(name::AbstractString) = startswith(name, ".")

function _collect_jobs(
    input_dir::String,
    output_dir::Union{Nothing,String},
    router::Router,
    format::Symbol,
    recursive::Bool,
    skip_hidden::Bool,
    overwrite::Bool,
    max_file_bytes::Union{Nothing,Int},
    ocr_embedded_images::Bool,
    filter::Function,
)::Tuple{Vector{_Job},Vector{Pair{String,Symbol}}}
    jobs = _Job[]
    skipped = Pair{String,Symbol}[]
    seen = Dict{String,String}()
    out_abs = output_dir === nothing ? nothing : normpath(abspath(output_dir))
    ext = _output_ext(format)
    paths = String[]
    for (root, dirs, files) in walkdir(input_dir; follow_symlinks = false)
        skip_hidden && filter!(d -> !_is_hidden(d), dirs)
        out_abs === nothing || filter!(d -> normpath(abspath(joinpath(root, d))) != out_abs, dirs)
        recursive || empty!(dirs)
        for f in files
            skip_hidden && _is_hidden(f) && continue
            p = joinpath(root, f)
            isfile(p) || continue   # skip broken symlinks
            filter(p) && push!(paths, p)
        end
    end
    sort!(paths)
    for p in paths
        input = DocInput(p; root = input_dir)
        target = route(router, input)
        if target === :skip
            push!(skipped, p => :unsupported)
            continue
        end
        if max_file_bytes !== nothing && input.size > max_file_bytes
            push!(skipped, p => :too_large)
            continue
        end
        outpath = nothing
        if output_dir !== nothing
            stem = splitext(basename(p))[1]
            outpath = joinpath(output_dir, dirname(input.relpath), stem * ext) |> normpath
            normpath(abspath(outpath)) == normpath(abspath(p)) &&
                throw(ArgumentError("refusing to overwrite input file in place: $p"))
            key = normpath(abspath(outpath))
            haskey(seen, key) &&
                throw(ArgumentError("multiple inputs map to the same output $outpath: $(seen[key]) and $p"))
            seen[key] = p
            if !overwrite && isfile(outpath) && mtime(outpath) >= mtime(p)
                push!(skipped, p => :up_to_date)
                continue
            end
        end
        ocr_pool = target === :ocr ||
                   (input.kind === :pdf && router.pdf_strategy === :auto && target === :docling) ||
                   (ocr_embedded_images && format === :markdown && target === :docling && input.kind !== :pdf)
        push!(jobs, _Job(input, outpath, ocr_pool, target === :ocr))
    end
    return jobs, skipped
end

"""
    process_directory(input_dir; output_dir = nothing, format = :markdown, recursive = true,
                      overwrite = false, retain_content = (output_dir === nothing),
                      on_error = :warn, ntasks = Threads.nthreads(), ocr_ntasks = 1,
                      ocr_batch_size = 8, skip_hidden = true, filter = Returns(true),
                      max_file_bytes = nothing, frontmatter = false,
                      ocr_embedded_images = false, min_image_bytes = 1024, min_image_dim = 32,
                      router = Router(), plaintext, docling, ocr) -> BatchResult

Process every routable file under `input_dir`.

- With `output_dir`, results are mirrored there as `<stem>.md` (`.txt`/`.json` for other formats).
  Hidden entries, symlinked directories and an `output_dir` nested inside `input_dir` are not
  traversed. Colliding output names and in-place overwrites throw `ArgumentError` up front.
- Unless `overwrite`, files whose output is at least as new as the input are skipped (`:up_to_date`).
- `on_error`: `:throw` (cancel and rethrow the first error), `:warn` (log and continue) or `:skip`
  (continue silently). Failures are listed in `BatchResult.failed` for the latter two.
- Docling and plain-text files run on `ntasks` tasks; OCR files (and `:auto` PDFs, which may fall
  back to OCR, plus Docling files when `ocr_embedded_images = true`) run on a separate pool of
  `ocr_ntasks` (default 1) to avoid GPU/model contention.
  OCR files are sent to `oar` in batches of up to `ocr_batch_size` (default 8; `1` disables) so
  model weights load once per batch; if a batch fails its files are retried one by one.
- With `ocr_embedded_images = true` (and `format = :markdown`), Docling requests `images = "embedded"`
  and non-trivial inline images (`>= min_image_bytes`, `>= min_image_dim`) are OCR'd in place.
"""
function process_directory(
    input_dir::AbstractString;
    output_dir::Union{Nothing,AbstractString} = nothing,
    format::Symbol = :markdown,
    recursive::Bool = true,
    overwrite::Bool = false,
    retain_content::Bool = output_dir === nothing,
    on_error::Symbol = :warn,
    ntasks::Integer = Threads.nthreads(),
    ocr_ntasks::Integer = 1,
    ocr_batch_size::Integer = 8,
    skip_hidden::Bool = true,
    filter::Function = Returns(true),
    max_file_bytes::Union{Nothing,Integer} = nothing,
    frontmatter::Bool = false,
    ocr_embedded_images::Bool = false,
    min_image_bytes::Integer = 1024,
    min_image_dim::Integer = 32,
    router::Router = Router(),
    plaintext::PlainTextProcessor = PlainTextProcessor(),
    docling::DoclingProcessor = DoclingProcessor(),
    ocr::OarOCRProcessor = OarOCRProcessor(),
)::BatchResult
    isdir(input_dir) || throw(ArgumentError("input directory does not exist: $input_dir"))
    ntasks >= 1 || throw(ArgumentError("ntasks must be >= 1, got $ntasks"))
    ocr_ntasks >= 1 || throw(ArgumentError("ocr_ntasks must be >= 1, got $ocr_ntasks"))
    ocr_batch_size >= 1 || throw(ArgumentError("ocr_batch_size must be >= 1, got $ocr_batch_size"))
    on_error in (:throw, :warn, :skip) ||
        throw(ArgumentError("on_error must be :throw, :warn or :skip, got :$on_error"))
    _check_format(format)
    frontmatter && format !== :markdown && throw(ArgumentError("frontmatter requires format = :markdown"))

    jobs, skipped = _collect_jobs(
        String(input_dir), output_dir === nothing ? nothing : String(output_dir), router, format,
        recursive, skip_hidden, overwrite,
        max_file_bytes === nothing ? nothing : Int(max_file_bytes), ocr_embedded_images, filter,
    )
    docs = ProcessedDoc[]
    failed = Pair{String,Exception}[]
    if !isempty(jobs)
        if docling.convert_fn === Docling.convert_document &&
           any(j -> route(router, j.input) === :docling, jobs)
            Docling.ensure_installed()
        end
        lk = ReentrantLock()
        cancelled = Threads.Atomic{Bool}(false)
        first_err = Ref{Union{Nothing,Exception}}(nothing)

        function fail(job::_Job, ex::Exception)::Bool  # returns true if the pool must stop
            if on_error === :throw
                Threads.atomic_xchg!(cancelled, true)
                lock(lk) do
                    first_err[] === nothing && (first_err[] = ex)
                end
                return true
            end
            on_error === :warn &&
                @warn "Failed to process file" path = job.input.path exception = (ex, catch_backtrace())
            lock(() -> push!(failed, job.input.path => ex), lk)
            return false
        end

        # Finalize (write) a processed doc, recording failures; true = stop.
        function record(job::_Job, doc::ProcessedDoc)::Bool
            try
                doc = _finalize(doc, job.output_path, frontmatter, retain_content)
                lock(() -> push!(docs, doc), lk)
                return false
            catch err
                return fail(job, err isa Exception ? err : ErrorException(sprint(showerror, err)))
            end
        end

        function single(job::_Job)::Bool
            try
                return record(job, _dispatch(
                    job.input, router, plaintext, docling, ocr, format;
                    ocr_embedded_images, min_image_bytes, min_image_dim,
                ))
            catch err
                return fail(job, err isa Exception ? err : ErrorException(sprint(showerror, err)))
            end
        end

        function run_item(item::Vector{_Job})::Bool
            if length(item) > 1
                ocr_inputs = DocInput[
                    j.input.kind in (:image, :pdf) ? j.input :
                        DocInput(j.input.path, j.input.relpath, j.input.ext, :image, j.input.size)
                    for j in item
                ]
                batch = try
                    process_batch(ocr, ocr_inputs; format)
                catch
                    nothing  # one bad file must not sink the batch: retry file by file
                end
                if batch !== nothing
                    for (job, doc) in zip(item, batch)
                        cancelled[] && return true
                        record(job, doc) && return true
                    end
                    return false
                end
            end
            for job in item
                cancelled[] && return true
                single(job) && return true
            end
            return false
        end

        function run_pool(items::Vector{Vector{_Job}}, n::Integer)
            isempty(items) && return Task[]
            ch = Channel{Vector{_Job}}(length(items))
            foreach(it -> put!(ch, it), items)
            close(ch)
            return map(1:min(Int(n), length(items))) do _
                Threads.@spawn for item in ch
                    cancelled[] && break
                    run_item(item) && break
                end
            end
        end

        plain_items = Vector{_Job}[[j] for j in jobs if !j.ocr_pool]
        ocr_items = Vector{_Job}[[j] for j in jobs if j.ocr_pool && !j.batchable]
        batchable = _Job[j for j in jobs if j.batchable]
        for chunk in Iterators.partition(batchable, max(1, Int(ocr_batch_size)))
            push!(ocr_items, collect(chunk))
        end

        tasks = vcat(run_pool(plain_items, ntasks), run_pool(ocr_items, ocr_ntasks))
        foreach(wait, tasks)
        first_err[] !== nothing && throw(first_err[])
    end
    sort!(docs; by = d -> d.source_path)
    sort!(failed; by = first)
    return BatchResult(docs, skipped, failed)
end

