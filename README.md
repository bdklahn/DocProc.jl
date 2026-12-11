# Document Processor

[![Build Status](https://github.com/bdklahn/DocProc.jl/actions/workflows/CI.yml/badge.svg?branch=main)](https://github.com/bdklahn/DocProc.jl/actions/workflows/CI.yml?query=branch%3Amain)
[![Aqua](https://raw.githubusercontent.com/JuliaTesting/Aqua.jl/master/badge.svg)](https://github.com/JuliaTesting/Aqua.jl)

Turn directories of mixed documents into LLM-friendly Markdown. Each file is routed to the most
suitable backend:

| Input | Backend |
| --- | --- |
| Office / iWork / ODF / HTML / e-mail / CSV / ... | [`Docling`](https://github.com/bdklahn/Docling.jl) |
| Images, scanned PDFs | [`OarOCR`](https://github.com/bdklahn/OarOCR.jl) |
| `.md`, `.txt`, (opt-in) source code | built-in passthrough |

## Usage

```julia
using DocProc

# One file
doc = process_file("report.docx")
doc.content

# A directory tree, mirrored to out/ as <stem>.md
res = process_directory("docs/"; output_dir = "out/", frontmatter = true)
res.docs      # processed files
res.skipped   # path => :unsupported | :up_to_date | :too_large
res.failed    # path => exception (see `on_error`)
```

Useful options of `process_directory`:

- `overwrite = false`: skip files whose output is already newer than the input.
- `router = Router(pdf_strategy = :auto, include_code = true)`: `:ocr` (default), `:text_layer`
  (Docling text layer only, no ML) or `:auto` (text layer, falling back to OCR).
- `docling = DoclingProcessor(options = (images = "embedded",))`,
  `ocr = OarOCRProcessor(mode = :parse_doc, options = (pages = "1-3",))`. The OCR `mode` defaults
  to `:structure` (layout + tables), the mode verified to work; `:parse_doc` and `:indra` are opt-in.
- `ntasks` runs Docling and plain-text files in parallel; OCR files run one batch at a time
  (`ocr_ntasks = 1`), up to `ocr_batch_size = 8` files per `oar` call so models load once.
- `on_error = :warn | :skip | :throw`, `max_file_bytes`, `filter`, `recursive`, `skip_hidden`.
- `ocr_embedded_images = false`: when `true`, requests `images = "embedded"` from Docling and
  OCRs non-trivial embedded images (deduplicated, filtered by `min_image_bytes` / `min_image_dim`)
  in place.
- `prewarm!(; docling = true, ocr = false)`: pre-installs the Docling library and/or compiles `oar`.

See [`plan.md`](plan.md) for the design and roadmap.

## Tests

`julia --project -e 'using Pkg; Pkg.test()'` runs offline unit tests (backends are stubbed).
Real-backend smoke tests are opt-in: `DOCPROC_SMOKE=1` (Docling) and `DOCPROC_SMOKE_OCR=1`
with `DOCPROC_SMOKE_IMAGE=<path>` (OarOCR; downloads models).
