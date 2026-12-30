#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*bpf_progress_fn)(int percent, void *ctx);

// Losslessly rewrites the PDF at `src` into `dst`: keeps only the latest
// revision (drops incremental updates), merges byte-identical font streams
// and recompresses Flate streams. Writes a classic xref table.
// Annotations, images and text are carried over unchanged.
// Returns 1 on success and stores the page count in *pages; on failure returns
// 0 and leaves a message in `err`. `dst` is only meaningful on success.
int bpf_compact_pdf(const char *src, const char *dst, bpf_progress_fn progress, void *ctx,
                    int *pages, char *err, size_t errlen);

#ifdef __cplusplus
}
#endif
