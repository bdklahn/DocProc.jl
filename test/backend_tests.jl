@testitem "format translation" begin
    using DocProc, Test
    @test docling_format(:markdown) === :md
    @test docling_format(:json) === :json
    @test docling_format(:text) === :text
    @test oar_format(:parse_doc, :markdown) == "markdown"
    @test oar_format(:structure, :json) == "json"
    @test oar_format(:indra, :text) == "text"
    @test_throws ArgumentError oar_format(:parse_doc, :text)
    @test_throws ArgumentError docling_format(:html)
end

@testitem "DoclingProcessor (stubbed)" begin
    using DocProc, Test
    mktempdir() do dir
        docx = joinpath(dir, "a.docx"); write(docx, "x")
        pdf = joinpath(dir, "a.pdf"); write(pdf, "x")
        md = joinpath(dir, "a.md"); write(md, "x")
        calls = Any[]
        stub = (path; to, options) -> (push!(calls, (path, to, options)); "# T  \r\n\r\n\r\n\r\nbody\n")
        proc = DoclingProcessor(convert_fn = stub, options = (images = "embedded",))

        @test processor_name(proc) === :docling
        @test supports(proc, DocInput(docx)) && supports(proc, DocInput(pdf))
        @test !supports(proc, DocInput(md))

        doc = process(proc, DocInput(docx))
        @test doc.content == "# T\n\nbody\n"
        @test doc.format === :markdown && doc.processor === :docling
        @test calls[1] == (docx, :md, (images = "embedded",))

        # text_layer_only applies to PDFs only
        tl = DoclingProcessor(convert_fn = stub, text_layer_only = true)
        process(tl, DocInput(pdf))
        process(tl, DocInput(docx))
        @test calls[2][3] == (text_layer_only = true,)
        @test calls[3][3] === nothing

        # json output is not Markdown-normalized
        json = process(DoclingProcessor(convert_fn = (p; to, options) -> "{ \r\n}"), DocInput(docx); format = :json)
        @test json.content == "{ \r\n}" && json.format === :json

        @test_throws ArgumentError process(proc, DocInput(md))
        @test_throws ArgumentError process(proc, DocInput(docx); format = :html)

        # batch default loops
        docs = process_batch(proc, [DocInput(docx), DocInput(pdf)])
        @test length(docs) == 2 && all(d -> d.processor === :docling, docs)
    end
end

@testitem "OarOCRProcessor (stubbed)" begin
    using DocProc, OarOCR, Test
    mktempdir() do dir
        png = joinpath(dir, "a.png"); write(png, "x")
        docx = joinpath(dir, "a.docx"); write(docx, "x")
        calls = Any[]
        stub = (mode, path; format, options...) -> (push!(calls, (mode, path, format, NamedTuple(options))); "text  \r\n")

        proc = OarOCRProcessor(run_fn = stub, mode = :parse_doc, options = (pages = "1-2", dpi = 200))
        @test processor_name(proc) === :oar_parse
        @test supports(proc, DocInput(png)) && !supports(proc, DocInput(docx))
        doc = process(proc, DocInput(png))
        @test doc.content == "text\n" && doc.processor === :oar_parse
        @test calls[1] == (:parse_doc, png, "markdown", (pages = "1-2", dpi = 200))

        indra = OarOCRProcessor(run_fn = stub, mode = :indra)
        @test processor_name(indra) === :oar_indra
        @test process(indra, DocInput(png); format = :text).format === :text
        @test calls[2][3] == "text"
        @test_throws ArgumentError process(proc, DocInput(png); format = :text)
        @test_throws ArgumentError process(proc, DocInput(docx))
        @test_throws ArgumentError OarOCRProcessor(mode = :nope)
        @test processor_name(OarOCRProcessor(mode = :structure)) === :oar_structure
        @test OarOCRProcessor().mode === :structure

        # failures get a hint about trying another mode
        failing = OarOCRProcessor(run_fn = (m, p; format, options...) -> throw(OarOCR.OarOCRError("model 404", 1)))
        err = try process(failing, DocInput(png)) catch e; e end
        @test err isa OarOCR.OarOCRError && err.exitcode == 1
        @test occursin("model 404", err.message) && occursin(":parse_doc or :indra", err.message)
    end
end

@testitem "process_auto PDF fallback (stubbed)" begin
    using DocProc, Docling, Test
    mktempdir() do dir
        pdf = joinpath(dir, "a.pdf"); write(pdf, "x")
        input = DocInput(pdf)
        ocr = OarOCRProcessor(run_fn = (mode, path; format, options...) -> "ocr text", mode = :parse_doc)

        good = DoclingProcessor(convert_fn = (p; to, options) -> (@test options == (text_layer_only = true,); "layer text"))
        doc = process_auto(good, ocr, input)
        @test doc.content == "layer text\n" && doc.processor === :docling
        @test !haskey(doc.metadata, :fallback)

        scanned = DoclingProcessor(convert_fn = (p; to, options) ->
            throw(DoclingError("parse error: PDF has no embedded text layer (scanned/image-only?)")))
        d2 = process_auto(scanned, ocr, input)
        @test d2.content == "ocr text\n" && d2.processor === :oar_parse
        @test d2.metadata[:fallback] && d2.metadata[:fallback_reason] === :no_text_layer

        blank = DoclingProcessor(convert_fn = (p; to, options) -> "  \n")
        @test process_auto(blank, ocr, input).metadata[:fallback_reason] === :empty_text_layer

        other = DoclingProcessor(convert_fn = (p; to, options) -> throw(DoclingError("boom")))
        @test_throws DoclingError process_auto(other, ocr, input)

        png = joinpath(dir, "a.png"); write(png, "x")
        @test_throws ArgumentError process_auto(good, ocr, DocInput(png))
    end
end

@testitem "prewarm!" begin
    using DocProc, Test
    @test prewarm!(; docling = false, ocr = false) == (docling = nothing, ocr = nothing)
    res = prewarm!(; docling = true, ocr = false)
    @test res.docling isa String && isfile(res.docling)
    @test res.ocr === nothing
end

@testitem "OCR output cleanup" begin
    using DocProc, Test
    raw = "<!-- /Users/x/my: dir/a.pdf: page 2 -->\n\ntext\n"
    @test DocProc._clean_ocr(raw) == "<!-- page 2 -->\n\ntext\n"
    @test DocProc._clean_ocr("plain <!-- note --> text") == "plain <!-- note --> text"

    mktempdir() do dir
        png = joinpath(dir, "a.png"); write(png, "x")
        json_raw = "{\"text\":\"<!-- /a/b.pdf: page 1 -->\"}"
        p = OarOCRProcessor(run_fn = (m, p; format, options...) -> json_raw)
        @test process(p, DocInput(png); format = :json).content == json_raw
    end
end

@testitem "OarOCRProcessor batching (stubbed)" begin
    using DocProc, Test
    mktempdir() do dir
        paths = [joinpath(dir, n) for n in ("a.png", "b.pdf", "c.png")]
        foreach(p -> write(p, "x"), paths)
        inputs = DocInput.(paths)
        batches = Any[]
        singles = Any[]
        run_fn = (mode, p; format, options...) -> (push!(singles, p); "single " * basename(p))
        batch_fn = (mode, ps; format, options...) -> (push!(batches, (mode, ps, format, NamedTuple(options))); ["batch " * basename(p) for p in ps])
        proc = OarOCRProcessor(run_fn = run_fn, batch_fn = batch_fn, mode = :indra, options = (dpi = 100,))

        docs = process_batch(proc, inputs)
        @test [d.content for d in docs] == ["batch a.png\n", "batch b.pdf\n", "batch c.png\n"]
        @test length(batches) == 1 && isempty(singles)
        @test batches[1][2] == paths && batches[1][3] == "markdown" && batches[1][4] == (dpi = 100,)
        @test all(d -> d.metadata[:batched] && d.processor === :oar_indra, docs)

        # json and single inputs go per file; a run_fn without batch_fn disables batching
        process_batch(proc, inputs; format = :json)
        process_batch(proc, inputs[1:1])
        @test length(batches) == 1 && length(singles) == 4
        nob = OarOCRProcessor(run_fn = run_fn)
        @test nob.batch_fn === nothing
        @test all(d -> !haskey(d.metadata, :batched), process_batch(nob, inputs))

        @test_throws ArgumentError process_batch(proc, [inputs; DocInput(joinpath(dir, "z.docx") |> p -> (write(p, "x"); p))])
        bad = OarOCRProcessor(run_fn = run_fn, batch_fn = (m, ps; format, options...) -> ["only one"])
        @test_throws ArgumentError process_batch(bad, inputs)
        # default processor wires the real OarOCR batch function
        @test OarOCRProcessor().batch_fn === DocProc._oar_batch
    end
end

# Real backends. Docling needs only its artifact; OCR downloads models, so it has its own switch.
@testitem "Docling smoke (DOCPROC_SMOKE=1)" skip = get(ENV, "DOCPROC_SMOKE", "") != "1" begin
    using DocProc, Test
    mktempdir() do dir
        html = joinpath(dir, "a.html")
        write(html, "<html><body><h1>Title</h1><p>Hello <b>world</b></p></body></html>")
        doc = process(DoclingProcessor(), DocInput(html))
        @test occursin("Title", doc.content) && occursin("world", doc.content)
    end
end

@testitem "OarOCR smoke (DOCPROC_SMOKE_OCR=1)" skip = get(ENV, "DOCPROC_SMOKE_OCR", "") != "1" begin
    using DocProc, Test
    png = get(ENV, "DOCPROC_SMOKE_IMAGE", "")
    @test isfile(png)
    doc = process(OarOCRProcessor(mode = :indra), DocInput(png))
    @test !isempty(doc.content)
end
