@testitem "classify_extension & Router" begin
    using DocProc, Test
    @test classify_extension(".MD") === :text
    @test classify_extension(".jl") === :code
    @test classify_extension(".pdf") === :pdf
    @test classify_extension(".PNG") === :image
    @test classify_extension(".docx") === :document
    @test classify_extension(".json") === :document
    @test classify_extension(".mbox") === :unknown

    mk(name) = DocInput(joinpath(mktempdir(), name) |> p -> (write(p, "x"); p))
    r = Router()
    @test route(r, mk("a.md")) === :plaintext
    @test route(r, mk("a.jl")) === :skip
    @test route(Router(include_code = true), mk("a.jl")) === :plaintext
    @test route(r, mk("a.docx")) === :docling
    @test route(r, mk("a.png")) === :ocr
    @test route(r, mk("a.pdf")) === :ocr
    @test route(Router(pdf_strategy = :text_layer), mk("a.pdf")) === :docling
    @test route(Router(pdf_strategy = :auto), mk("a.pdf")) === :docling
    @test route(r, mk("a.mbox")) === :skip
    @test route(Router(overrides = Dict(".LOG" => :plaintext)), mk("a.log")) === :plaintext
    @test_throws ArgumentError Router(pdf_strategy = :nope)
    @test_throws ArgumentError Router(overrides = Dict(".x" => :nope))
end

@testitem "normalize_markdown" begin
    using DocProc, Test
    @test normalize_markdown("") == ""
    @test normalize_markdown("\n\n# T  \r\n\r\n\r\n\r\nbody\t\n\n") == "# T\n\nbody\n"
    # hard break preserved (as exactly two spaces)
    @test normalize_markdown("a    \nb\n") == "a  \nb\n"
    # fenced code untouched (trailing spaces, blank runs, CR-free)
    src = "text  \n\n\n```julia\nx = 1   \n\n\n\ny = 2\n```\n\n\nafter\n"
    @test normalize_markdown(src) == "text\n\n```julia\nx = 1   \n\n\n\ny = 2\n```\n\nafter\n"
    # longer fence is not closed by a shorter one
    nested = "````\n```\ninner  \n```\n````\n"
    @test normalize_markdown(nested) == nested
    # tilde fences
    @test normalize_markdown("~~~\na  \n\n\n\nb\n~~~\n") == "~~~\na  \n\n\n\nb\n~~~\n"
    # inline triple backticks do not open a fence (CommonMark info string cannot contain `)
    @test normalize_markdown("```foo```  \n\n\n\nbar  \n") == "```foo```\n\nbar\n"
end

@testitem "yaml_frontmatter" begin
    using DocProc, Test
    fm = yaml_frontmatter(["title" => "A: b # \"q\"\nline2", "n" => 3, "ok" => true, "t" => "tab\there"])
    @test fm == "---\ntitle: \"A: b # \\\"q\\\"\\nline2\"\nn: 3\nok: true\nt: \"tab\\there\"\n---\n\n"
    @test_throws ArgumentError yaml_frontmatter(["bad key" => 1])

    doc = ProcessedDoc("# Hi\n", "/tmp/a.md", :plaintext)
    out = with_frontmatter(doc; extra = ["title" => "Hi"])
    @test startswith(out.content, "---\nsource: \"/tmp/a.md\"\nprocessor: \"plaintext\"\ntitle: \"Hi\"\n---\n\n# Hi")
    @test_throws ArgumentError with_frontmatter(ProcessedDoc("x", "/a", :p; format = :json))
end

@testitem "PlainTextProcessor" begin
    using DocProc, Test
    mktempdir() do dir
        md = joinpath(dir, "a.md")
        write(md, "# T  \r\n\r\n\r\n\r\ntext\r\n")
        input = DocInput(md; root = dir)
        @test input.relpath == "a.md" && input.kind === :text
        proc = PlainTextProcessor()
        @test supports(proc, input) && processor_name(proc) === :plaintext
        doc = process(proc, input)
        @test doc.content == "# T\n\ntext\n"
        @test doc.format === :markdown && doc.processor === :plaintext && doc.output_path === nothing

        # invalid UTF-8 is repaired and flagged
        bad = joinpath(dir, "bad.txt")
        write(bad, UInt8[0x68, 0x69, 0xff, 0x21])
        d2 = process(proc, DocInput(bad; root = dir))
        @test isvalid(d2.content) && occursin("hi\uFFFD!", d2.content)
        @test haskey(d2.metadata, :warning)

        # code is fenced, and the fence outgrows backtick runs in the source
        code = joinpath(dir, "x.jl")
        write(code, "s = \"\"\"```\"\"\"\nf(x) = x\n")
        d3 = process(proc, DocInput(code; root = dir))
        @test startswith(d3.content, "````julia\n") && endswith(d3.content, "\n````\n")

        # unsupported kind / size guard
        docx = joinpath(dir, "z.docx")
        write(docx, "x")
        @test_throws ArgumentError process(proc, DocInput(docx; root = dir))
        @test_throws ArgumentError process(PlainTextProcessor(max_bytes = 3), DocInput(md; root = dir))
    end
end
