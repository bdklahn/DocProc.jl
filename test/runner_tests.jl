@testitem "process_file" begin
    using DocProc, Test
    mktempdir() do dir
        md = joinpath(dir, "a.md"); write(md, "# T  \n\n\n\nx\n")
        log = joinpath(dir, "run.log"); write(log, "line\n")
        mbox = joinpath(dir, "a.mbox"); write(mbox, "x")

        doc = process_file(md)
        @test doc.content == "# T\n\nx\n" && doc.output_path === nothing

        out = joinpath(dir, "out", "nested", "a.md")
        d2 = process_file(md; output_path = out, frontmatter = true)
        @test isfile(out) && read(out, String) == d2.content
        @test startswith(d2.content, "---\nsource: ") && d2.output_path == out

        @test process_file(md; format = :text).format === :text
        @test_throws ArgumentError process_file(md; format = :json)
        @test_throws ArgumentError process_file(mbox)
        @test_throws ArgumentError process_file(joinpath(dir, "missing.md"))

        # override routes an unknown extension to plaintext, docling or ocr
        @test process_file(log; router = Router(overrides = Dict(".log" => :plaintext))).content == "line\n"
        dl = DoclingProcessor(convert_fn = (p; to, options) -> "{\"ok\":true}")
        @test process_file(md; format = :json, router = Router(overrides = Dict(".md" => :docling)), docling = dl).content == "{\"ok\":true}"
        ocr = OarOCRProcessor(run_fn = (m, p; format, options...) -> "ocr:" * basename(p))
        @test process_file(log; router = Router(overrides = Dict(".log" => :ocr)), ocr = ocr).content == "ocr:run.log\n"

        # batched directory override to :ocr
        log2 = joinpath(dir, "run2.log"); write(log2, "line2\n")
        ocr_b = OarOCRProcessor(
            run_fn = (m, p; format, options...) -> "single",
            batch_fn = (m, ps; format, options...) -> ["batch:" * basename(p) for p in ps],
        )
        res = process_directory(dir; filter = p -> endswith(p, ".log"), router = Router(overrides = Dict(".log" => :ocr)), ocr = ocr_b)
        @test [d.content for d in res.docs] == ["batch:run.log\n", "batch:run2.log\n"]
    end
end

@testitem "process_directory (stubbed backends)" begin
    using DocProc, Test
    docling_stub = (p; to, options) -> "docling:" * basename(p)
    ocr_stub = (mode, p; format, options...) -> "ocr:" * basename(p)
    kw = (; docling = DoclingProcessor(convert_fn = docling_stub), ocr = OarOCRProcessor(run_fn = ocr_stub))

    mktempdir() do root
        in_dir = joinpath(root, "in")
        mkpath(joinpath(in_dir, "sub")); mkpath(joinpath(in_dir, ".git")); mkpath(joinpath(in_dir, "out"))
        write(joinpath(in_dir, "a.md"), "# A\n")
        write(joinpath(in_dir, "b.docx"), "x")
        write(joinpath(in_dir, "sub", "c.png"), "x")
        write(joinpath(in_dir, "sub", "d.pdf"), "x")
        write(joinpath(in_dir, "e.mbox"), "x")
        write(joinpath(in_dir, "f.jl"), "x = 1\n")
        write(joinpath(in_dir, ".hidden.md"), "no")
        write(joinpath(in_dir, ".git", "g.md"), "no")
        write(joinpath(in_dir, "out", "stale.md"), "no")
        try
            symlink(joinpath(in_dir, "does_not_exist.md"), joinpath(in_dir, "broken.md"))
        catch
        end

        # in-memory
        res = process_directory(in_dir; ntasks = 2, kw...)
        names = [relpath(d.source_path, in_dir) for d in res.docs]
        @test names == ["a.md", "b.docx", joinpath("out", "stale.md"), joinpath("sub", "c.png"), joinpath("sub", "d.pdf")]
        @test [d.content for d in res.docs] == ["# A\n", "docling:b.docx\n", "no\n", "ocr:c.png\n", "ocr:d.pdf\n"]
        @test sort(basename.(first.(res.skipped))) == ["e.mbox", "f.jl"]
        @test all(==(:unsupported), last.(res.skipped)) && isempty(res.failed)

        # mirrored output, nested output_dir excluded from traversal on rerun
        outd = joinpath(in_dir, "out")
        r1 = process_directory(in_dir; output_dir = outd, kw...)
        @test isfile(joinpath(outd, "a.md")) && isfile(joinpath(outd, "sub", "c.md"))
        @test all(d -> d.content == "" && d.output_path !== nothing, r1.docs)
        @test read(joinpath(outd, "sub", "d.md"), String) == "ocr:d.pdf\n"
        @test !isfile(joinpath(outd, "out", "stale.md"))
        r2 = process_directory(in_dir; output_dir = outd, kw...)
        @test isempty(r2.docs)
        @test count(==(:up_to_date), last.(r2.skipped)) == length(r1.docs)
        r3 = process_directory(in_dir; output_dir = outd, overwrite = true, retain_content = true, kw...)
        @test length(r3.docs) == length(r1.docs) && all(d -> !isempty(d.content), r3.docs)

        # options: non-recursive, filter, include_code, size cap, frontmatter
        flat = process_directory(in_dir; recursive = false, kw...)
        @test all(d -> dirname(d.source_path) == in_dir, flat.docs)
        only_md = process_directory(in_dir; filter = p -> endswith(p, ".md") && !occursin("/out/", p), kw...)
        @test [basename(d.source_path) for d in only_md.docs] == ["a.md"]
        code = process_directory(in_dir; router = Router(include_code = true), recursive = false, kw...)
        @test any(d -> endswith(d.source_path, "f.jl") && startswith(d.content, "```julia"), code.docs)
        small = process_directory(in_dir; max_file_bytes = 0, kw...)
        @test isempty(small.docs) && any(==(:too_large), last.(small.skipped))
        fm = process_directory(in_dir; frontmatter = true, recursive = false, kw...)
        @test all(d -> startswith(d.content, "---\n"), fm.docs)
    end
end

@testitem "process_directory guards & errors" begin
    using DocProc, Test, Logging
    mktempdir() do root
        in_dir = joinpath(root, "in"); mkpath(in_dir)
        write(joinpath(in_dir, "a.md"), "a")
        write(joinpath(in_dir, "a.txt"), "b")
        write(joinpath(in_dir, "bad.docx"), "x")
        boom = DoclingProcessor(convert_fn = (p; to, options) -> error("boom"))

        # a.md and a.txt collide on a.md
        @test_throws ArgumentError process_directory(in_dir; output_dir = joinpath(root, "o1"))
        # in-memory mode has no collisions
        @test length(process_directory(in_dir; docling = boom, on_error = :skip).docs) == 2
        # in-place overwrite
        @test_throws ArgumentError process_directory(in_dir; output_dir = in_dir, filter = p -> endswith(p, ".md"))

        res = with_logger(NullLogger()) do
            process_directory(in_dir; docling = boom, on_error = :warn)
        end
        @test length(res.docs) == 2 && length(res.failed) == 1
        @test basename(res.failed[1].first) == "bad.docx" && res.failed[1].second isa ErrorException
        @test_logs (:warn, r"Failed to process file") process_directory(in_dir; docling = boom, on_error = :warn)
        @test_logs process_directory(in_dir; docling = boom, on_error = :skip)
        @test_throws ErrorException process_directory(in_dir; docling = boom, on_error = :throw)

        @test_throws ArgumentError process_directory(joinpath(root, "nope"))
        @test_throws ArgumentError process_directory(in_dir; ntasks = 0)
        @test_throws ArgumentError process_directory(in_dir; ocr_ntasks = 0)
        @test_throws ArgumentError process_directory(in_dir; on_error = :ignore)
        @test_throws ArgumentError process_directory(in_dir; format = :html)
        @test_throws ArgumentError process_directory(in_dir; format = :text, frontmatter = true)
    end
end

@testitem "process_directory OCR batching" begin
    using DocProc, Test, Logging
    mktempdir() do dir
        for n in ("a.png", "b.png", "c.pdf", "d.png", "e.png")
            write(joinpath(dir, n), "x")
        end
        batches = Vector{String}[]
        lk = ReentrantLock()
        run_fn = (mode, p; format, options...) -> "single " * basename(p)
        mk(batch_fn) = OarOCRProcessor(run_fn = run_fn, batch_fn = batch_fn)
        good = mk((m, ps; format, options...) -> (lock(() -> push!(batches, basename.(ps)), lk); ["b " * basename(p) for p in ps]))

        res = process_directory(dir; ocr = good, ocr_batch_size = 2)
        @test sort(length.(batches)) == [2, 2]   # sorted a,b | c,d; the lone e runs per file
        @test [d.content for d in res.docs] == ["b a.png\n", "b b.png\n", "b c.pdf\n", "b d.png\n", "single e.png\n"]

        empty!(batches)
        process_directory(dir; ocr = good, ocr_batch_size = 1)
        @test isempty(batches)   # size 1 disables batching

        # a failing batch falls back to per-file processing
        broken = mk((m, ps; format, options...) -> error("oar died"))
        res = process_directory(dir; ocr = broken, ocr_batch_size = 8)
        @test [d.content for d in res.docs] == ["single a.png\n", "single b.png\n", "single c.pdf\n", "single d.png\n", "single e.png\n"]
        @test isempty(res.failed)

        @test_throws ArgumentError process_directory(dir; ocr_batch_size = 0)
    end
end

@testitem "process_directory PDF strategies & OCR pool" begin
    using DocProc, Docling, Test
    mktempdir() do dir
        write(joinpath(dir, "s.pdf"), "x")
        active = Threads.Atomic{Int}(0)
        peak = Threads.Atomic{Int}(0)
        slow_ocr = (mode, p; format, options...) -> begin
            n = Threads.atomic_add!(active, 1) + 1
            Threads.atomic_max!(peak, n)
            sleep(0.05)
            Threads.atomic_sub!(active, 1)
            "ocr"
        end
        ocr = OarOCRProcessor(run_fn = slow_ocr)
        scanned = DoclingProcessor(convert_fn = (p; to, options) ->
            throw(DoclingError("PDF has no embedded text layer")))
        layer = DoclingProcessor(convert_fn = (p; to, options) -> "layer")

        r = process_directory(dir; router = Router(pdf_strategy = :auto), docling = scanned, ocr = ocr)
        @test r.docs[1].content == "ocr\n" && r.docs[1].metadata[:fallback]
        r = process_directory(dir; router = Router(pdf_strategy = :auto), docling = layer, ocr = ocr)
        @test r.docs[1].content == "layer\n"
        r = process_directory(dir; router = Router(pdf_strategy = :text_layer), docling = layer, ocr = ocr)
        @test r.docs[1].content == "layer\n"
        r = process_directory(dir; docling = layer, ocr = ocr)   # default :ocr
        @test r.docs[1].content == "ocr\n"

        # OCR files never run concurrently with ocr_ntasks = 1
        for i in 1:6
            write(joinpath(dir, "p$i.png"), "x")
        end
        process_directory(dir; ntasks = 4, ocr = ocr)
        @test peak[] == 1
    end
end
