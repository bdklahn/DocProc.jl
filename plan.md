# DocProc.jl Implementation Plan

## 1. Goal & Scope
`DocProc.jl` is a Julia package (targeting Julia 1.13+) that converts heterogeneous document collections into LLM-friendly outputs (primarily clean Markdown). Given a file or directory, it detects document types, routes each item to the most appropriate processor backend, normalizes output, and emits structured Markdown (with optional YAML frontmatter/metadata).

## 2. Verified Backend Capabilities (Phase 0 Findings)
- **Package skeleton**: `src/DocProc.jl`, `test/runtests.jl` (`Test`, `Aqua.jl`, `JET.jl` — migrate to `TestItems.jl` + `TestItemRunner.jl` in Phase 1, matching `Docling.jl` and `OarOCR.jl`).
- **Local dev dependencies** (`Project.toml` `[sources]`, mirrored via `reference/`):
  - **`Docling`** (`/Users/bdk/code/Docling/`) — Python-free FFI wrapper around `docling.rs` (`docling-ffi` v2.100.1).
    - *Verified supported formats*:
      - Office & iWork: `.docx`, `.doc`, `.xlsx`, `.xls`, `.pptx`, `.ppt`, `.odt`, `.ods`, `.odp`, `.pages`, `.numbers`, `.key`
      - Web / markup / docs: `.html`, `.htm`, `.xhtml`, `.xml`, `.svg`, `.md`, `.markdown`, `.txt`, `.text`, `.adoc`, `.asciidoc`, `.tex`, `.latex`, `.rtf`, `.epub`, `.ipynb`, `.vtt`, `.dclx`
      - Data / email / calendar: `.csv`, `.tsv`, `.eml`, `.msg`, `.ics`, `.json`, `.yaml`, `.yml`, `.toml`, `.ini`
      - Source code (e.g. `.jl`, `.py`): automatically wrapped in language-tagged fenced code blocks.
      - Digital PDFs: `.pdf` works **without ML models** when `text_layer_only = true` (throws `DoclingError: parse error: PDF has no embedded text layer ...` on scanned/image-only PDFs).
      - *Confirmed unsupported*: `.mbox`, `.odg`, `.rst`, `.org`, `.typ`, `.vcf`, `.fb2`, `.bib`, `.srt` (and raster images without ONNX models).
    - *Verified `options` schema*:
      - `to`: `"md"`, `"json"`, `"text"`, `"dclx"`, `"latex"`, `"html"`, `"pandoc"`, `"typst"`, `"vtt"`
      - `images`: `"placeholder"` (default, emits `<!-- image -->`), `"embedded"` (emits inline `![Image](data:image/<fmt>;base64,...)` at exact document position for Office docs like `.docx`)
      - `metadata`: `"none"`, `"json"`, `"frontmatter"`
      - `text_layer_only::Bool`, `no_ocr::Bool`, `pages::String`, `password::String`, `strict::Bool`
    - *Key API*: `convert_document(path_or_bytes; to=:md, options=nothing) -> String`, `convert_bytes(...) -> Vector{UInt8}`, `convert_directory(...)`, `ensure_installed()`, `DoclingError`.
  - **`OarOCR`** (`/Users/bdk/code/OarOCR/`) — Julia wrapper around `oar-ocr-cli` (`oar` v0.11.2, already compiled for `metal` in Scratch space).
    - *Supported formats* (`OarOCR.INPUT_EXTENSIONS`): `.pdf`, `.png`, `.jpg`, `.jpeg`, `.webp`, `.bmp`, `.tif`, `.tiff`, `.gif`, `.pnm`, `.ico`.
    - *Verified CLI subcommands & formats*:
      - `parse_doc` (`oar parse`): `--format` accepts `markdown | json` (no `text`). Vision-language page parsing (PaddleOCR-VL-1.8; auto-uses Metal on Apple Silicon).
      - `indra` (`oar indra`): `--format` accepts `markdown | json | text`; also supports `--math`, `--keep-furniture`, `--table-heads`, `--batch-size`. On Apple Silicon, `device="auto"` uses CPU unless `"coreml"`/`"metal"` is passed.
      - `structure` (`oar structure`): `--format` accepts `markdown | json`. PP-StructureV3 + PP-DocLayoutV4 + tables.
    - *Output & batching*: `-o, --output <DIR>` writes one `.md` or `.json` per image or PDF page (requires a fresh directory). Passing `Vector{String}` loads model weights **once** per invocation; subprocesses should not be oversubscribed on GPU/Metal.

### Planned Upstream Improvements (Concurrent Dev Deps)
Fix backend gaps at the source rather than working around them in `DocProc`:
- **`Docling.jl`**:
  - Expose `SUPPORTED_EXTENSIONS` (verified against `docling-ffi` v2.100.1) and document supported `options` keys.
- **`OarOCR.jl`**:
  - Expose `INPUT_EXTENSIONS` as public API.
  - Add typed `OarOCRError` capturing stderr on non-zero exit (matching `DoclingError`).
  - Add a batch helper (or return-path mapping when `output=dir`) that deterministically maps each input file to its generated output(s).

## 3. Proposed Architecture

### 3.1 Core Types & Type-Stable Public API
- **`DocInput`**: `path::String`, `relpath::String`, `ext::String`, `format::Symbol`, `size::Int`.
- **`AbstractProcessor`**:
  - `processor_name(proc) -> Symbol`
  - `supports(proc, input::DocInput) -> Bool`
  - `process(proc, input::DocInput; options...) -> ProcessedDoc`
  - `process_batch(proc, inputs::Vector{DocInput}; options...) -> Vector{ProcessedDoc}` (default loops over `process`; overridden by `OarOCRProcessor` for single-load batching).
  - **Testability**: Processors accept injectable callables (e.g. `DoclingProcessor(; convert_fn = Docling.convert_document)`) so CI tests never trigger artifact downloads, Rust compilation, or HF model fetches.
- **`ProcessedDoc`**:
  - `content::String` (empty when `retain_content = false` after writing to disk)
  - `format::Symbol` (canonical: `:markdown`, `:text`, `:json`)
  - `source_path::String`
  - `output_path::Union{Nothing, String}`
  - `processor::Symbol` (`:docling`, `:oar_parse`, `:oar_indra`, `:oar_structure`, `:plaintext`, etc.)
  - `metadata::Dict{Symbol, Any}` (timings, warnings, source size, etc.)
- **`BatchResult`**:
  - `docs::Vector{ProcessedDoc}`
  - `skipped::Vector{Pair{String, Symbol}}` (`:unsupported`, `:up_to_date`, `:too_large`)
  - `failed::Vector{Pair{String, Exception}}`
- **Entry points (concrete return types for `JET.jl`)**:
  - `process_file(path; output_path=nothing, format=:markdown, ...) -> ProcessedDoc`
  - `process_directory(input_dir; output_dir=nothing, recursive=true, overwrite=false, retain_content=(output_dir === nothing), ...) -> BatchResult`
  - `prewarm!(; docling=true, ocr=false, backend=...)` — explicit opt-in setup for artifacts / `oar` binary compilation.

### 3.2 Format Translation & Routing Strategy
- **Canonical format mapping**:
  - `:markdown` → `Docling` `:md`, `OarOCR` `"markdown"`
  - `:json` → `Docling` `:json`, `OarOCR` `"json"`
  - `:text` → `Docling` `:text`, `OarOCR` `"text"` (`:indra` only; throw `ArgumentError` if `:text` is requested with `:parse_doc`/`:structure`).
- **Routing rules**:
  1. **Raster images** (`.png`, `.jpg`, `.jpeg`, `.webp`, `.bmp`, `.tif`, `.tiff`, `.gif`, `.pnm`, `.ico`) → `OarOCRProcessor`.
  2. **PDFs** (`.pdf`) → controlled by `pdf_strategy`:
     - `:ocr` (default for layout/tables/math fidelity) → `OarOCRProcessor` (`ocr_mode = :parse_doc` default; `:indra` fast preset; `:structure` for table-heavy layouts).
     - `:auto` → try `Docling` with `text_layer_only = true` first; fall back to `OarOCRProcessor` when `Docling` reports no embedded text layer or empty output.
     - `:text_layer` → `Docling` with `text_layer_only = true` only (zero-GPU fast path).
  3. **Office / iWork / Web / Declarative docs** (`Docling.SUPPORTED_EXTENSIONS`) → `DoclingProcessor` (forwards `docling_options`).
  4. **Plain-text / Markdown / Code**:
     - `.md`, `.markdown`, `.txt`, `.text` → `PlainTextProcessor` (fast passthrough with UTF-8 validation/sanitization).
     - Source code files (`.jl`, `.py`, `.rs`, etc.) → opt-in (`include_code = false` by default), wrapped in fenced code blocks when enabled.
  5. **Unknown / Binary** → recorded in `BatchResult.skipped` (`:unsupported`), or warn/throw per `on_error`.
- **Overrides**: Custom `Router` or keyword overrides to remap extensions, enforce `max_file_bytes` (e.g., guarding against multi-MB CSVs), or force a processor.

### 3.3 Directory Traversal, Naming & Concurrency
- **Traversal safeguards**:
  - `walkdir(input_dir; follow_symlinks = false)` to prevent symlink cycles.
  - Skip hidden files/directories (e.g., `.git`) by default (`skip_hidden = true`).
  - Automatically exclude `output_dir` if nested inside `input_dir`.
  - Support `include` / `exclude` / `filter` predicates.
- **Output naming & incremental runs**:
  - Mirror directory tree to `output_dir` using `<stem>.md` (e.g., `report.pdf` → `report.md`).
  - Enforce collision checks and refuse in-place overwrite **only when `output_dir !== nothing`**; in-memory mode allows shared stems.
  - Incremental default (`overwrite = false`): skip files whose `output_path` exists with `mtime(output_path) >= mtime(input_path)`, recording `:up_to_date` in `skipped`.
- **Asymmetric concurrency**:
  - Group routed files by backend.
  - Run `DoclingProcessor` and `PlainTextProcessor` concurrently with bounded tasks (`ntasks = Threads.nthreads()`), calling `Docling.ensure_installed()` once upfront.
  - Run `OarOCRProcessor` serialized (`ocr_ntasks = 1` default) and batched where possible to avoid Metal/CUDA VRAM contention and repeated model reloads.
  - Write outputs incrementally (`retain_content = false` default when `output_dir !== nothing`) to keep RAM bounded.

### 3.4 LLM-Friendly Formatting
- **Fence-aware Markdown normalization**:
  - Normalize `\r\n` → `\n`.
  - Collapse 3+ consecutive blank lines outside fenced code blocks (` ``` ` / `~~~`), leaving code fences and two-space Markdown hard breaks intact.
- **YAML frontmatter** (`frontmatter = false` by default):
  - Emit strictly escaped/quoted YAML strings (`source`, `processor`, `processed_at`, etc.).
- **UTF-8 hygiene**: Validate `isvalid(String, content)` on plain-text inputs and sanitize invalid byte sequences safely.

## 4. Phased Roadmap

### Phase 0: Backend Verification & Dev-Dep Prep
- [x] Probe `docling-ffi` v2.100.1 formats, `options` schema (`images`, `metadata`, `text_layer_only`, `pages`, `password`, `strict`), and `.docx` embedded-image output.
- [x] Inspect `oar` v0.11.2 CLI flags and format support (`parse`, `indra`, `structure`).
- [x] Expose `SUPPORTED_EXTENSIONS` in `Docling.jl` (+ `@testitem`).
- [x] Make `OarOCR.INPUT_EXTENSIONS` public and add typed `OarOCRError` (stderr + exit code) in `OarOCR.jl` (+ `@testitem`).
- [x] `output=dir` filename mapping in `OarOCR.jl` — implemented as `OarOCR.ocr_batch` after observing `oar` per-page outputs.

### Phase 1: Core Types, Router & Plain-Text Baseline
- [x] Switch test harness to `TestItems.jl` + `TestItemRunner.jl` (`@run_package_tests` in `test/runtests.jl`, `@testitem` files for QA and unit tests).
- [x] Define `DocInput` (field `kind` = coarse type, to avoid clashing with output `format`), `AbstractProcessor`, `ProcessedDoc`, `BatchResult`, and `Router` (`route` returns `:plaintext | :docling | :ocr | :skip`). Canonical format translation moves to Phase 2 with the backends.
- [x] Implement `PlainTextProcessor` (`.md`, `.txt`, opt-in fenced code files, UTF-8 repair, size guard).
- [x] Implement fence-aware Markdown normalization (blank runs collapse to one blank line) and escaped YAML frontmatter formatter.
- [x] `@testitem` unit tests + `Aqua.test_all` and `JET.test_package` pass.

### Phase 2: Backend Integrations (`Docling` & `OarOCR`)
- [x] Implement `DoclingProcessor` wrapping `Docling.convert_document` (injectable callable, format translation, `text_layer_only` support, `DoclingError` propagation).
- [x] Implement `OarOCRProcessor` wrapping `OarOCR.parse_doc` / `OarOCR.indra` / `OarOCR.structure` (injectable callable, `ocr_mode`, format validation, option forwarding, `process_batch` via `OarOCR.ocr_batch`, and `<!-- page N -->` cleanup).
- [x] Implement `pdf_strategy` fallback as `process_auto` (Docling text layer, then OCR when there is no/blank text layer). `Router` already maps `:ocr` / `:text_layer` / `:auto`.
- [x] Offline unit tests with stubbed callables + opt-in smoke tests (`DOCPROC_SMOKE=1` Docling; `DOCPROC_SMOKE_OCR=1` + `DOCPROC_SMOKE_IMAGE=<path>` OarOCR, downloads models).

### Phase 3: Directory Runner, Output Writers & Polish
- [x] Implement `process_file` and `process_directory` with `<stem>.md` mirroring (`.txt`/`.json` for other formats), nested-`output_dir` exclusion, collision checks, `overwrite = false` incremental skipping, `retain_content`, and asymmetric concurrency (`ntasks` vs `ocr_ntasks = 1`; `:auto` PDFs use the OCR pool).
- [x] Add error handling modes (`:throw`, `:warn`, `:skip`).
- [x] `prewarm!` (`prewarm!(; docling = true, ocr = false, backend = ...)` wrapping `Docling.ensure_installed()` and `OarOCR.prewarm!()`).
- [x] Documentation (`README.md` usage examples, docstrings).
- [x] Run the OarOCR smoke test once to observe `output=dir` filenames, then add batching. **Findings** (oar 0.11.2, Apple Silicon): with `output`, stdout is empty and files are `<stem>.md` (image) / `<stem>_p<N>.md` (PDF page); `structure` took ~40 s cold / ~10 s warm; `parse_doc` (`PaddlePaddle/PaddleOCR-VL-1.8`) works (~75 s cold) and prefixes pages with `<!-- /abs/path: page N -->` (stripped to `<!-- page N -->` by `DocProc`); `indra` currently fails with HTTP 404 resolving `datalab-to/indra-ocr` on Hugging Face (surfaced as `OarOCRError`).
- [x] Batched OCR: `OarOCR.ocr_batch` stages inputs under unique numeric names (no stem collisions), runs one `oar` call and maps output files back; `process_batch(::OarOCRProcessor)` uses it (markdown/text only) and `process_directory(; ocr_batch_size = 8)` chunks OCR files, retrying per file if a batch fails. Verified end to end on 3 files / 5 pages.

### Phase 4: Hybrid Enrichment (Embedded Images in Docling Formats)
- [x] Implement `enrich_embedded_images` (`src/enrich.jl`) and `ocr_embedded_images::Bool = false` on `process_file` / `process_directory`:
  - Requests `options = (images = "embedded",)` from `Docling` for `:markdown` output and routes those jobs through the serialized OCR pool.
  - Decodes inline `data:image/<fmt>;base64,...` payloads, parses PNG/GIF/BMP/JPEG header dimensions in pure Julia, filters tiny icons (`min_image_bytes = 1024`, `min_image_dim = 32`) and unsupported formats (e.g. SVG), and deduplicates identical payloads by content.
  - Batches unique images through `OarOCR` (with per-file fallback on batch failure) and replaces each inline data URI with OCR Markdown or `<!-- image -->`.
  - Unit tests in `test/enrich_tests.jl` (header parser, dedup/filtering, stubbed OCR, runner integration).

### Phase 5: Code Review Fixes & Hardening
- [x] **`OarOCR.jl` (`_run_capture`)**: Check `success(proc)` instead of `proc.exitcode == 0` so signal-killed `oar` processes (e.g. `SIGKILL` / Metal OOM / `SIGSEGV`, where `exitcode == 0` and `termsignal != 0`) throw `OarOCRError` with signal details instead of silently returning `""`.
- [x] **`OarOCR.jl` (`ocr_batch`)**: Validate `isfile(p)` before staging symlinks so missing inputs throw `ArgumentError` upfront instead of creating dangling symlinks.
- [x] **`DocProc` (`format.jl`)**: In `normalize_markdown`, enforce the CommonMark rule that backtick fence info strings cannot contain `` ` ``, preventing inline triple-backtick spans (e.g. ```` ```foo``` ````) from opening a fence for the rest of the document.
- [x] **`DocProc` (`runner.jl`)**: Coerce `input.kind` in `_dispatch` (and `process_batch` where applicable) when `Router` overrides route an extension to `:docling` or `:ocr` (matching existing `:plaintext` override handling, e.g. `".md" => :docling` for `:json` output).
- [x] **`DocProc` (`runner.jl`)**: Check `cancelled[]` inside the `run_item` batch recording loop so a cancelled `on_error = :throw` run does not write completed OCR batch outputs to disk.
- [x] **`DocProc` (`backends.jl`)**: Run `_clean_ocr` only when `format === :markdown` (avoid touching `:json` output).
- [x] **`DocProc` (`enrich.jl`)**: Guard JPEG marker scanner with `b[pos] == 0xff || break` before skipping `0xff` fill bytes on malformed inputs.
- [x] **Docs & comments**: Update stale `:parse_doc` docstring in `backends.jl`, document `ocr_embedded_images` / `min_image_bytes` / `min_image_dim` / `ocr_batch_size` in `process_file` and `process_directory` docstrings (`runner.jl`), and add an ordering comment in `classify_extension` (`router.jl`) noting why `OarOCR.INPUT_EXTENSIONS` must precede `Docling.SUPPORTED_EXTENSIONS`.
- [x] **Optional (`runner.jl`)**: Skip broken symlinks in `_collect_jobs` (`isfile(p) || continue`) instead of letting them fail at `read(p)`.
- [x] **Optional (`OarOCR.jl`)**: Omit `(exit 0)` in `Base.showerror(::IO, ::OarOCRError)` when `exitcode == 0` (signal-killed or output-mapping errors).
- [x] **Test environment migration (`test/Project.toml` + `[workspace]`)**: Move `[extras]`/`[targets]` (`Aqua`, `JET`, `Test`, `TestItemRunner`, `TestItems`) out of `Project.toml` into `test/Project.toml` alongside `DocProc` (`[sources] DocProc = { path = ".." }`) and `Logging` (`56ddb016-857b-54e1-b83d-db4d58db5568`), add `[workspace] projects = ["test"]` to root `Project.toml`, drop `check_extras = false` in `test/qa_tests.jl`, and verify with `Pkg.test()` / `julia --project=test`.
- [ ] **Pre-release reminder**: Replace local `[sources]` in `Project.toml` with registry/GitHub deps + `[compat]` entries, and remove `ignore = [:Docling, :OarOCR]` in `test/qa_tests.jl`.

## 5. Design Decisions
- **Testing**: Use `TestItems.jl` (`@testitem`) + `TestItemRunner.jl` (`@run_package_tests`), consistent with `Docling.jl` and `OarOCR.jl`.
- **Output naming**: `<stem>.md` in `output_dir`; error on collisions when writing to disk (consistent with `Docling.convert_directory`).
- **PDF routing**: Configurable `pdf_strategy` (`:ocr` default for layout/tables/math, `:auto` for `Docling` `text_layer_only` with `OarOCR` fallback on scanned PDFs, `:text_layer` for zero-GPU text-only).
- **Default `OarOCR` mode**: `:structure` (verified end to end in batched runs with smaller models; `parse_doc` also works and is available opt-in; `indra` 404s on its models with `oar` 0.11.2). Configurable via `OarOCRProcessor(mode = ...)`. `OarOCRError`s from the processor carry a hint to try another mode.
- **`OarOCR.parse_doc` model**: `oar parse` requires `--model` (no CLI default despite the docs), so `OarOCR.jl` now defaults to `PaddlePaddle/PaddleOCR-VL-1.8`.
- **`OarOCR` concurrency & batching**: Default `ocr_ntasks = 1` and `ocr_batch_size = 8` via `OarOCR.ocr_batch` (with per-file fallback on batch failure).
- **Plain-text & code files**: `.md` and `.txt` pass through directly; source code files are opt-in (`include_code = false`), wrapped in fenced code blocks when enabled.
- **Incremental runs**: Default `overwrite = false` (skip up-to-date outputs by `mtime`).

## 6. Verification & Quality Gates
- `julia --project -e 'using Pkg; Pkg.test()'`
- `Aqua.test_all(DocProc)` (ambiguities, piracies, deps, etc.)
- `JET.test_package(DocProc; target_defined_modules = true)` (type stability / static checks)
