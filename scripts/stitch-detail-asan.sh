#!/bin/bash
# Runs Stitch Pictures' texture search (StitchDetail.c) under AddressSanitizer and UBSan on views of several
# sizes whose bare places touch the edges, and fails on any error. Made for the 1.15.1 crash: at 1024 x 1088 the
# search read one row past the bottom of the picture. Sizes where the grid's step doesn't divide its spacing are
# the ones that matter. Each size runs again with Extend's sample area (a `sources` mask, some of it reaching past
# the picture's edge). Builds into build/asan-stitch.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/asan-stitch
mkdir -p "$out"
cat > "$out/harness.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include "StitchDetail.h"
int main(int argc, char **argv) {
    int w = atoi(argv[1]), h = atoi(argv[2]);
    size_t n = (size_t)w * h;
    uint8_t *fill = malloc(n * 4), *pics = malloc(n * 4);
    srand(7);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        size_t i = (size_t)y * w + x;
        int bare = (x < 70 && y > h - 24) || (x > w - 40 && y > h - 30) || (y > h - 18 && x > 400 && x < 450)
            || (y < 20 && x > w / 2 && x < w / 2 + 60) || (x < 16 && y > h / 3 && y < h / 3 + 50);
        int v = 120 + (y * 60) / h + rand() % 9 - 4;
        for (int c = 0; c < 3; c++) { fill[i * 4 + c] = v + c * 10; pics[i * 4 + c] = bare ? 0 : v + c * 10 + rand() % 5; }
        fill[i * 4 + 3] = 255; pics[i * 4 + 3] = bare ? 0 : 255;
    }
    uint8_t *sources = NULL;
    if (argc > 3) {
        sources = calloc(n, 1);
        for (int y = h / 4; y < h / 2; y++) for (int x = 0; x < w / 3; x++) sources[(size_t)y * w + x] = 1;
    }
    iv_detail *d = sources ? iv_detail_make_from(fill, pics, sources, w, h, 20) : iv_detail_make(fill, pics, w, h, 20);
    if (!d) { printf("no detail\n"); return 1; }
    int moved = 0, none = 0;
    iv_detail_counts(d, &moved, &none);
    printf("%d x %d%s: moved %d, none %d\n", w, h, sources ? " (sample)" : "", moved, none);
    iv_detail_free(d);
    free(sources);
    return 0;
}
EOF
src=ImageViewer/Imaging
clang -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all -I$src/Stitch -I$src/Fill \
    "$out/harness.c" $src/Stitch/StitchDetail.c -o "$out/harness" 2> >(grep -v warning >&2 || true)
failed=0
for size in "1024 1088" "1088 1024" "1000 1300" "1300 1000" "777 913" "1050 1050" "2880 1100" "420 300" \
            "1024 1088 sample" "777 913 sample" "2880 1100 sample" "420 300 sample"; do
    if ! ASAN_OPTIONS=halt_on_error=1 "$out/harness" $size > "$out/run.log" 2>&1; then
        echo "FAILED at $size:"; grep -E -m3 "ERROR|runtime error|#0|#1" "$out/run.log" || tail -5 "$out/run.log"; failed=1
    else
        cat "$out/run.log"
    fi
done
[ $failed = 0 ] && echo "stitch detail: no memory errors" || exit 1
