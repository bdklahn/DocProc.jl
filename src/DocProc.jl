module DocProc

import Docling
import OarOCR

export DocInput, ProcessedDoc, BatchResult, AbstractProcessor
export PlainTextProcessor, DoclingProcessor, OarOCRProcessor, Router
export classify_extension, route, process, process_batch, process_auto, processor_name, supports
export docling_format, oar_format
export process_file, process_directory, enrich_embedded_images, prewarm!
export normalize_markdown, yaml_frontmatter, with_frontmatter

include("types.jl")
include("format.jl")
include("router.jl")
include("plaintext.jl")
include("backends.jl")
include("enrich.jl")
include("runner.jl")

end
