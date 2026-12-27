#!/bin/bash
# Runs the blend that joins a generated window to what's known (iv_drift_blend, ContentAwareFill.c) under
# AddressSanitizer and UBSan: sizes from tiny to thin, and all, none, half, a sliver, a hole and specks of it known.
# Fails on any error, or if a known pixel is changed. Builds into build/asan-blend.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/asan-blend
mkdir -p "$out"
cat > "$out/harness.c" <<'EOF2'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ContentAwareFill.h"
int main(void) {
    const int sizes[][2] = {{2, 2}, {3, 40}, {40, 3}, {17, 16}, {512, 512}, {511, 33}, {15, 200}};
    int ran = 0;
    for (int s = 0; s < 7; s++) for (int kind = 0; kind < 6; kind++) for (int margin = 0; margin <= 12; margin += 12) {
        const int w = sizes[s][0], h = sizes[s][1], n = w * h;
        uint8_t *fill = malloc(n * 4), *ref = malloc(n * 4), *known = malloc(n);
        for (int i = 0; i < n * 4; i++) { fill[i] = rand(); ref[i] = rand(); }
        for (int i = 0; i < n; i++) {
            const int x = i % w, y = i / w;
            known[i] = kind == 0 ? 1 : kind == 1 ? 0 : kind == 2 ? x >= w / 2 : kind == 3 ? x == w - 1
                     : kind == 4 ? !(x > w / 3 && x < 2 * w / 3 && y > h / 3 && y < 2 * h / 3) : rand() % 7 == 0;
        }
        if (iv_drift_blend(fill, ref, known, w, h, margin, 6) != IV_FILL_OK) { printf("%d x %d, kind %d: failed\n", w, h, kind); return 1; }
        for (int i = 0; i < n; i++) if (known[i] && memcmp(fill + i * 4, ref + i * 4, 3)) { printf("%d x %d, kind %d: a known pixel changed\n", w, h, kind); return 1; }
        ran++;
        free(fill); free(ref); free(known);
    }
    printf("ALL %d PASSED\n", ran);
    return 0;
}
EOF2
clang -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all -Wall -I ImageViewer/Imaging/Fill -o "$out/asan" "$out/harness.c" ImageViewer/Imaging/Fill/ContentAwareFill.c
"$out/asan"
