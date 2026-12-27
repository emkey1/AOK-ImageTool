#!/bin/bash
# Runs Auto Straighten's C (Straighten.c) under AddressSanitizer and UBSan: sizes from too small to large and thin,
# flat, noisy, checkered, split and sloping pictures, with and without the color plane and the lens. Fails on any
# error, or an answer out of range. Builds into build/asan-straighten.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/asan-straighten
mkdir -p "$out"
cat > "$out/harness.c" <<'EOF2'
#include <stdio.h>
#include <stdlib.h>
#include "Straighten.h"
int main(void) {
    const int sizes[][2] = {{1, 1}, {47, 60}, {48, 48}, {49, 1024}, {1024, 49}, {64, 64}, {1023, 767}, {200, 51}};
    const double lenses[] = {900, -5, 1e-3};
    int ran = 0;
    for (int s = 0; s < 8; s++) for (int kind = 0; kind < 5; kind++) for (int f = 0; f < 3; f++) {
        const int w = sizes[s][0], h = sizes[s][1];
        uint8_t *gray = malloc(w * h), *warm = malloc(w * h);
        for (int i = 0; i < w * h; i++) {
            const int x = i % w, y = i / w;
            gray[i] = kind == 0 ? 0 : kind == 1 ? rand() : kind == 2 ? ((x / 2 + y / 2) & 1) * 255 : kind == 3 ? (y < h / 2 ? 230 : 60) : x * 3 + y * 5;
            warm[i] = kind == 1 ? rand() : 255 - gray[i];
        }
        IVLevel level = {0};
        if (iv_level(gray, f == 1 ? NULL : warm, w, h, lenses[f], &level) && !(level.degrees > -25 && level.degrees < 25 && level.margin == level.margin)) {
            printf("%d x %d, kind %d, lens %d: %g, margin %g\n", w, h, kind, f, level.degrees, level.margin);
            return 1;
        }
        ran++;
        free(gray); free(warm);
    }
    printf("ALL %d PASSED\n", ran);
    return 0;
}
EOF2
clang -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all -Wall -I ImageViewer/Imaging/Straighten -o "$out/asan" "$out/harness.c" ImageViewer/Imaging/Straighten/Straighten.c
"$out/asan"
