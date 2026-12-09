#include "RemovalBand.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

// See RemovalBand.h.

static inline int color_distance(const uint8_t *a, const uint8_t *b) {
    int dr = abs(a[0] - b[0]), dg = abs(a[1] - b[1]), db = abs(a[2] - b[2]);
    int m = dr > dg ? dr : dg;
    return m > db ? m : db;
}

int64_t iv_removal_band(const uint8_t *rgba, const uint8_t *core, uint8_t *hole, int width, int height,
                        int always, int reach, int match, int apart) {
    if (width <= 0 || height <= 0 || reach <= 0 || always < 0) return -1;
    const int64_t n = (int64_t)width * height;
    // Distance (in pixels, chessboard) from the object, up to reach + 1, by two passes.
    int32_t *dist = malloc(sizeof(int32_t) * n);
    if (!dist) return -1;
    const int32_t far = reach + 1;
    for (int64_t i = 0; i < n; i++) dist[i] = core[i] ? 0 : far;
    for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
            int64_t i = (int64_t)y * width + x;
            int32_t d = dist[i];
            if (x > 0 && dist[i - 1] + 1 < d) d = dist[i - 1] + 1;
            if (y > 0) {
                if (dist[i - width] + 1 < d) d = dist[i - width] + 1;
                if (x > 0 && dist[i - width - 1] + 1 < d) d = dist[i - width - 1] + 1;
                if (x < width - 1 && dist[i - width + 1] + 1 < d) d = dist[i - width + 1] + 1;
            }
            dist[i] = d;
        }
    }
    for (int y = height - 1; y >= 0; y--) {
        for (int x = width - 1; x >= 0; x--) {
            int64_t i = (int64_t)y * width + x;
            int32_t d = dist[i];
            if (x < width - 1 && dist[i + 1] + 1 < d) d = dist[i + 1] + 1;
            if (y < height - 1) {
                if (dist[i + width] + 1 < d) d = dist[i + width] + 1;
                if (x < width - 1 && dist[i + width + 1] + 1 < d) d = dist[i + width + 1] + 1;
                if (x > 0 && dist[i + width - 1] + 1 < d) d = dist[i + width - 1] + 1;
            }
            dist[i] = d;
        }
    }
    // Candidates: a grid of about 24 × 24 over the square `reach` + 2 each side.
    const int r = reach + 2;
    int step = (2 * r + 1) / 24;
    if (step < 1) step = 1;
    uint8_t *keep = calloc(n, 1);
    if (!keep) { free(dist); return -1; }
    int64_t kept = 0;
    for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
            int64_t i = (int64_t)y * width + x;
            int32_t d = dist[i];
            if (!hole[i]) continue;
            if (d <= always) { hole[i] = 2; continue; }
            if (d <= reach / 2) hole[i] = 2;
            // A pixel in the band: kept when a pixel beyond the band, near it, has its color, and the object
            // near it is clearly another color.
            const uint8_t *p = rgba + i * 4;
            int best_out = 256, best_obj = 256;
            for (int dy = -r; dy <= r; dy += step) {
                int yy = y + dy;
                if (yy < 0 || yy >= height) continue;
                for (int dx = -r; dx <= r; dx += step) {
                    int xx = x + dx;
                    if (xx < 0 || xx >= width) continue;
                    int64_t j = (int64_t)yy * width + xx;
                    if (dist[j] == 0) {
                        int c = color_distance(p, rgba + j * 4);
                        if (c < best_obj) best_obj = c;
                    } else if (!hole[j]) {
                        int c = color_distance(p, rgba + j * 4);
                        if (c < best_out) best_out = c;
                    }
                }
            }
            if (best_out <= match && best_obj - best_out >= apart) keep[i] = 2;
        }
    }
    // Less a pixel or two where it meets what's filled: there an object's blurred edge looks almost like
    // what's beyond it, and kept, it showed as a line.
    const int trim = 2;
    for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
            int64_t i = (int64_t)y * width + x;
            if (keep[i] != 2) continue;
            for (int dy = -trim; dy <= trim && keep[i] == 2; dy++) {
                int yy = y + dy;
                if (yy < 0 || yy >= height) continue;
                for (int dx = -trim; dx <= trim; dx++) {
                    int xx = x + dx;
                    if (xx < 0 || xx >= width) continue;
                    int64_t j = (int64_t)yy * width + xx;
                    if (hole[j] && !keep[j]) { keep[i] = 3; break; }
                }
            }
        }
    }
    for (int64_t i = 0; i < n; i++) if (keep[i] == 2) { hole[i] = 0; kept++; }
    // What's left to fill in the band but cut off from the object by what's kept (lettering on a sign, the
    // object's own color) is put back too.
    // (Each pixel to fill is queued at most once.)
    int64_t filling = 0;
    for (int64_t i = 0; i < n; i++) if (hole[i]) filling++;
    uint8_t *reached = calloc(n, 1);
    int64_t *queue = malloc(sizeof(int64_t) * (filling > 0 ? filling : 1));
    if (!reached || !queue) { free(reached); free(queue); free(keep); free(dist); return -1; }
    int64_t count = 0;
    for (int64_t i = 0; i < n; i++) if (dist[i] == 0 && hole[i]) { reached[i] = 1; queue[count++] = i; }
    while (count > 0) {
        int64_t i = queue[--count];
        int x = (int)(i % width), y = (int)(i / width);
        int64_t next[4] = { x > 0 ? i - 1 : -1, x < width - 1 ? i + 1 : -1, y > 0 ? i - width : -1, y < height - 1 ? i + width : -1 };
        for (int k = 0; k < 4; k++) {
            int64_t j = next[k];
            if (j >= 0 && hole[j] && !reached[j]) { reached[j] = 1; queue[count++] = j; }
        }
    }
    for (int64_t i = 0; i < n; i++) if (hole[i] && !reached[i]) { hole[i] = 0; kept++; }
    free(reached);
    free(queue);
    free(keep);
    free(dist);
    return kept;
}
