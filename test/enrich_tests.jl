@testitem "image header dimension parser" begin
    using DocProc, Test
    # Minimal PNG IHDR (640x480)
    png = vcat(UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13],
               codeunits("IHDR"),
               UInt8[0x00, 0x00, 0x02, 0x80, 0x00, 0x00, 0x01, 0xe0])
    @test DocProc._image_dimensions(png) == (640, 480)

    # GIF89a (120x80)
    gif = vcat(Vector{UInt8}(codeunits("GIF89a")), UInt8[0x78, 0x00, 0x50, 0x00])
    @test DocProc._image_dimensions(gif) == (120, 80)

    # BMP (300x-200 top-down)
    bmp = zeros(UInt8, 26)
    bmp[1] = UInt8('B'); bmp[2] = UInt8('M')
    bmp[19:22] = reinterpret(UInt8, [Int32(300)])
    bmp[23:26] = reinterpret(UInt8, [Int32(-200)])
    @test DocProc._image_dimensions(bmp) == (300, 200)

    # JPEG with APP0 then SOF0 (800x600)
    jpg = UInt8[
        0xff, 0xd8,
        0xff, 0xe0, 0x00, 0x04, 0x00, 0x00,
        0xff, 0xc0, 0x00, 0x0b, 0x08, 0x02, 0x58, 0x03, 0x20, 0x03, 0x01,
        0xff, 0xd9,
    ]
    @test DocProc._image_dimensions(jpg) == (800, 600)
    @test DocProc._image_dimensions(UInt8[0xff, 0xd8, 0x00, 0x01, 0x02, 0x03]) === nothing
    @test DocProc._image_dimensions(UInt8[1, 2, 3]) === nothing
end

@testitem "enrich_embedded_images (stubbed OCR)" begin
    using DocProc, Base64, Test

    function make_png_b64(w::Int, h::Int, pad::Int)
        buf = vcat(
            UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13],
            Vector{UInt8}(codeunits("IHDR")),
            UInt8[(w >> 24) & 0xff, (w >> 16) & 0xff, (w >> 8) & 0xff, w & 0xff],
            UInt8[(h >> 24) & 0xff, (h >> 16) & 0xff, (h >> 8) & 0xff, h & 0xff],
            zeros(UInt8, pad),
        )
        return base64encode(buf)
    end

    big1 = make_png_b64(400, 200, 1500)
    big2 = make_png_b64(500, 300, 1600)
    tiny_dim = make_png_b64(16, 16, 1500)     # passes min_bytes, fails min_dim
    tiny_bytes = make_png_b64(200, 200, 10)   # passes min_dim, fails min_bytes
    svg_b64 = base64encode(Vector{UInt8}(codeunits("<svg/>" * " "^2000)))

    md = """
    # Report

    ![Image](data:image/png;base64,$big1)

    Middle text

    ![Logo](data:image/png;base64,$big1)

    ![Icon](data:image/png;base64,$tiny_dim)

    ![Tiny](data:image/png;base64,$tiny_bytes)

    ![Vec](data:image/svg+xml;base64,$svg_b64)

    ![Chart](data:image/png;base64,$big2)
    """

    batched = Vector{String}[]
    ocr = OarOCRProcessor(
        run_fn = (m, p; format, options...) -> "single",
        batch_fn = (m, ps; format, options...) -> begin
            push!(batched, basename.(ps))
            ["Chart text 1", "Chart text 2"]
        end,
    )

    doc = ProcessedDoc(md, "/tmp/report.docx", :docling)
    out = enrich_embedded_images(doc, ocr; min_bytes = 1024, min_dim = 32)

    # big1 deduplicated across 2 occurrences; big2 is 2nd unique -> 2 images batched once
    @test length(batched) == 1 && length(batched[1]) == 2
    @test !occursin("data:image/", out.content)
    @test count("Chart text 1", out.content) == 2
    @test count("Chart text 2", out.content) == 1
    @test count("<!-- image -->", out.content) == 3   # tiny_dim, tiny_bytes, svg
    @test out.metadata[:embedded_images] == (total = 6, unique = 2, filtered = 3, ocred = 2, failed = 0)

    # No embedded images -> untouched
    plain = ProcessedDoc("# Plain\n", "/tmp/a.docx", :docling)
    @test enrich_embedded_images(plain, ocr) === plain

    # Batch failure falls back per-file and survives individual OCR errors
    flaky = OarOCRProcessor(
        run_fn = (m, p; format, options...) -> endswith(basename(p), "1.png") ? error("bad img") : "Recovered",
        batch_fn = (m, ps; format, options...) -> error("batch fail"),
    )
    out2 = enrich_embedded_images(doc, flaky; min_bytes = 1024, min_dim = 32)
    @test out2.metadata[:embedded_images] == (total = 6, unique = 2, filtered = 3, ocred = 1, failed = 1)
    @test occursin("Recovered", out2.content) && !occursin("data:image/", out2.content)

    @test_throws ArgumentError enrich_embedded_images(ProcessedDoc("{}", "/tmp/a.docx", :docling; format = :json), ocr)
end

@testitem "ocr_embedded_images in process_file and process_directory" begin
    using DocProc, Base64, Test

    png_bytes = vcat(
        UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13],
        Vector{UInt8}(codeunits("IHDR")),
        UInt8[0, 0, 0, 100, 0, 0, 0, 100],
        zeros(UInt8, 1200),
    )
    b64 = base64encode(png_bytes)

    dl_calls = Any[]
    dl = DoclingProcessor(convert_fn = (p; to, options) -> begin
        push!(dl_calls, options)
        "# Doc\n\n![Image](data:image/png;base64,$b64)\n"
    end)
    ocr = OarOCRProcessor(run_fn = (m, p; format, options...) -> "OCR: Figure 1")

    mktempdir() do dir
        docx = joinpath(dir, "a.docx"); write(docx, "x")
        d1 = process_file(docx; docling = dl, ocr = ocr, ocr_embedded_images = true)
        @test dl_calls[1] == (images = "embedded",)
        @test d1.content == "# Doc\n\nOCR: Figure 1\n"
        @test d1.metadata[:embedded_images].ocred == 1

        res = process_directory(dir; docling = dl, ocr = ocr, ocr_embedded_images = true)
        @test res.docs[1].content == "# Doc\n\nOCR: Figure 1\n"
    end
end
