#!/bin/bash
# Runs the pencil filters' drawing (PencilDrawing.c) under AddressSanitizer and UBSan, and again under
# ThreadSanitizer: several sizes (tiny, thin, a panorama), graphite and colored, faces reaching past the edges, put
# on paper smaller, larger and in pieces, and the pieces compared with the whole. Fails on any error. Builds into
# build/asan-pencil.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/asan-pencil
mkdir -p "$out"
cat > "$out/harness.c" <<'EOF2'
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "PencilDrawing.h"
int main(int argc, char **argv) {
    int w = atoi(argv[1]), h = atoi(argv[2]), kind = atoi(argv[3]); float unit = atof(argv[4]);
    uint8_t *p = malloc((size_t)w * h * 4);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        uint8_t *q = p + ((size_t)y * w + x) * 4; float v = 0.5f + 0.5f * sinf(x * 0.05f + y * 0.02f) * cosf(y * 0.03f);
        q[0] = v * 255; q[1] = (x * 255) / w; q[2] = (y / 20 + x / 20) % 2 ? 220 : 20; q[3] = 255;
        if (kind == 2) q[0] = q[1] = q[2] = 128;   // nothing to go by
    }
    float faces[] = {0, 0, w * 0.5f, h * 0.5f, w * 0.9f, h * 0.9f, w * 0.6f, h * 0.6f, -50, -50, 20, 20};
    IVDrawing *d = iv_drawing_make(p, w, h, w * 4, unit, faces, 3, kind == 1);
    if (!d) { printf("no drawing\n"); return w >= 8 && h >= 8; }
    float scales[] = {0.3f, 1, 2.6f};
    for (int s = 0; s < 3; s++) {
        int W = fmaxf(1, w * scales[s]), H = fmaxf(1, h * scales[s]); size_t n = (size_t)W * H * 4;
        uint8_t *a = malloc(n), *b = malloc(n);
        if (!iv_drawing_render(d, W, H, 0, 0, W, H, a, W * 4)) return 2;
        for (int y = 0; y < H; y += 177) for (int x = 0; x < W; x += 211)
            if (!iv_drawing_render(d, W, H, x, y, x + 211 > W ? W - x : 211, y + 177 > H ? H - y : 177, b + ((size_t)y * W + x) * 4, W * 4)) return 2;
        int off = 0; for (size_t i = 0; i < n; i++) { int e = abs(a[i] - b[i]); if (e > off) off = e; }
        if (off > 2) { printf("pieces differ from the whole by %d\n", off); return 3; }
        free(a); free(b);
    }
    printf("%d strokes\n", iv_drawing_stroke_count(d)); iv_drawing_free(d); free(p); return 0;
}
EOF2
src="$out/harness.c ImageViewer/Imaging/Drawing/PencilDrawing.c"
clang -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all -Wall -I ImageViewer/Imaging/Drawing -o "$out/asan" $src &
clang -g -O1 -fsanitize=thread -Wall -I ImageViewer/Imaging/Drawing -o "$out/tsan" $src &
wait
run() { echo "$*: $("$@" 2>&1)" || { "$@" || true; echo "FAILED: $*"; exit 1; }; }
for size in "7 7" "8 8" "9 300" "300 9" "97 64" "600 450" "1024 1088" "1700 400"; do
    for kind in 0 1 2; do for unit in 0.5 1; do run "$out/asan" $size $kind $unit; done; done
done
for kind in 0 1; do run "$out/tsan" 600 450 $kind 0.5; done
echo "ALL SIZES PASSED"
