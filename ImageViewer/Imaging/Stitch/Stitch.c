#include "Stitch.h"
#include "StitchCut.h"

#include <dispatch/dispatch.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// Stitching pictures taken from one spot, the camera turned between them.
//
// Two such pictures of the same things differ by a homography (a 3 × 3 matrix taking one's pixels to the
// other's), whatever is in them and however far away. It's found from corners: each picture's are described by
// what's around them, a corner in one is paired with the corner most like it in the other, and the homography
// that most pairs agree on is taken (RANSAC: wrong pairs are common, and agree on nothing).
//
// The pictures are then looked at from one view, each through its own homography. Where they overlap, each
// place is given to one of them, along seams that run where the pictures look alike (the cheapest cut through
// what they share, StitchCut.c): pictures taken by hand never quite agree about what's near the camera, and
// whatever they disagree about shows twice if they're mixed. They're blended in three bands: how light and what
// color they are cross-fades over the whole overlap, which hides differences in exposure; broad shapes give way
// from one picture to the next over a short stretch at the seam, and detail over a shorter one.

// MARK: - Small things

static inline float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline int clampi(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

static uint64_t next_random(uint64_t *state) {
    uint64_t x = *state;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *state = x;
}

static double unit_random(uint64_t *state) { return (double)(next_random(state) >> 11) / 9007199254740992.0; }

/// A Gaussian blur, edges extended. `tmp` is scratch of the same size; `src` and `dst` may be the same.
static void blur(const float *src, float *dst, float *tmp, int w, int h, float sigma) {
    int r = (int)ceilf(3 * sigma);
    float kernel[64], sum = 0;
    if (r > 31) r = 31;
    for (int i = -r; i <= r; i++) { kernel[i + r] = expf(-(float)(i * i) / (2 * sigma * sigma)); sum += kernel[i + r]; }
    for (int i = 0; i <= 2 * r; i++) kernel[i] /= sum;
    for (int y = 0; y < h; y++) {
        const float *row = src + (size_t)y * w;
        float *out = tmp + (size_t)y * w;
        for (int x = 0; x < w; x++) {
            float s = 0;
            if (x >= r && x + r < w) {
                for (int i = -r; i <= r; i++) s += kernel[i + r] * row[x + i];
            } else {
                for (int i = -r; i <= r; i++) s += kernel[i + r] * row[clampi(x + i, 0, w - 1)];
            }
            out[x] = s;
        }
    }
    for (int y = 0; y < h; y++) {
        float *out = dst + (size_t)y * w;
        memset(out, 0, sizeof(float) * (size_t)w);
        for (int i = -r; i <= r; i++) {
            const float *row = tmp + (size_t)clampi(y + i, 0, h - 1) * w;
            float k = kernel[i + r];
            for (int x = 0; x < w; x++) out[x] += k * row[x];
        }
    }
}

// MARK: - Corners

enum { MARGIN = 20, PER_CELL = 3, PAIRS = 256 };

/// The pairs of points a descriptor compares around its corner (x1, y1, x2, y2), the same every time.
static float pattern[PAIRS][4];

static void make_pattern(void *unused) {
    (void)unused;
    uint64_t state = 0x2545F4914F6CDD1DULL;
    for (int i = 0; i < PAIRS; i++) {
        for (int k = 0; k < 4; k++) {
            double g = sqrt(-2 * log(fmax(unit_random(&state), 1e-12))) * cos(2 * M_PI * unit_random(&state));
            pattern[i][k] = clampf((float)(g * 5.5), -13, 13);
        }
    }
}

typedef struct { float value; int x, y; } peak;

int iv_stitch_features(const uint8_t *gray, int w, int h, iv_feature *out, int capacity) {
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, make_pattern);
    if (!gray || !out || capacity <= 0 || w < 3 * MARGIN || h < 3 * MARGIN) return 0;
    size_t n = (size_t)w * h;
    float *g = malloc(sizeof(float) * n), *tmp = malloc(sizeof(float) * n), *soft = malloc(sizeof(float) * n);
    float *ixx = malloc(sizeof(float) * n), *iyy = malloc(sizeof(float) * n), *ixy = malloc(sizeof(float) * n);
    int cell = w > h ? w / 44 : h / 44;
    if (cell < 16) cell = 16;
    int cols = (w + cell - 1) / cell, rows = (h + cell - 1) / cell;
    peak *best = calloc((size_t)cols * rows * PER_CELL, sizeof(peak));
    int count = 0;
    if (!g || !tmp || !soft || !ixx || !iyy || !ixy || !best) goto done;

    for (size_t i = 0; i < n; i++) g[i] = gray[i] / 255.0f;
    blur(g, g, tmp, w, h, 1);
    blur(g, soft, tmp, w, h, 2);
    memset(ixx, 0, sizeof(float) * n); memset(iyy, 0, sizeof(float) * n); memset(ixy, 0, sizeof(float) * n);
    for (int y = 1; y < h - 1; y++) {
        for (int x = 1; x < w - 1; x++) {
            size_t i = (size_t)y * w + x;
            float gx = (g[i + 1] - g[i - 1]) * 0.5f, gy = (g[i + w] - g[i - w]) * 0.5f;
            ixx[i] = gx * gx; iyy[i] = gy * gy; ixy[i] = gx * gy;
        }
    }
    blur(ixx, ixx, tmp, w, h, 2); blur(iyy, iyy, tmp, w, h, 2); blur(ixy, ixy, tmp, w, h, 2);
    // Harris: how much the picture changes in every direction around a point (into `g`, no longer needed).
    float top = 0;
    for (size_t i = 0; i < n; i++) {
        float t = ixx[i] + iyy[i];
        g[i] = ixx[i] * iyy[i] - ixy[i] * ixy[i] - 0.05f * t * t;
        if (g[i] > top) top = g[i];
    }
    if (top <= 0) goto done;

    // The strongest few peaks in each cell.
    for (int y = MARGIN; y < h - MARGIN; y++) {
        for (int x = MARGIN; x < w - MARGIN; x++) {
            float v = g[(size_t)y * w + x];
            if (v <= top * 2e-5f) continue;
            int isPeak = 1;
            for (int dy = -2; dy <= 2 && isPeak; dy++) {
                const float *row = g + (size_t)(y + dy) * w + x;
                for (int dx = -2; dx <= 2; dx++) if (row[dx] > v) { isPeak = 0; break; }
            }
            if (!isPeak) continue;
            peak *list = best + ((size_t)(y / cell) * cols + x / cell) * PER_CELL;
            for (int k = 0; k < PER_CELL; k++) {
                if (v > list[k].value) {
                    for (int m = PER_CELL - 1; m > k; m--) list[m] = list[m - 1];
                    list[k] = (peak){ v, x, y };
                    break;
                }
            }
        }
    }

    for (int c = 0; c < cols * rows * PER_CELL && count < capacity; c++) {
        if (best[c].value <= 0) continue;
        int x = best[c].x, y = best[c].y;
        size_t i = (size_t)y * w + x;
        // Its direction: from its middle to where the light around it is weighted.
        float m10 = 0, m01 = 0;
        for (int dy = -12; dy <= 12; dy++) {
            for (int dx = -12; dx <= 12; dx++) {
                if (dx * dx + dy * dy > 144) continue;
                float v = soft[i + (ptrdiff_t)dy * w + dx];
                m10 += dx * v; m01 += dy * v;
            }
        }
        float angle = atan2f(m01, m10), ca = cosf(angle), sa = sinf(angle);
        iv_feature *f = out + count++;
        memset(f->bits, 0, sizeof(f->bits));
        for (int k = 0; k < PAIRS; k++) {
            const float *p = pattern[k];
            int x1 = x + (int)lroundf(p[0] * ca - p[1] * sa), y1 = y + (int)lroundf(p[0] * sa + p[1] * ca);
            int x2 = x + (int)lroundf(p[2] * ca - p[3] * sa), y2 = y + (int)lroundf(p[2] * sa + p[3] * ca);
            if (soft[(size_t)y1 * w + x1] < soft[(size_t)y2 * w + x2]) f->bits[k / 64] |= 1ULL << (k % 64);
        }
        // Where the peak is between pixels (a parabola through it and its neighbors each way).
        float cx = g[i], dx = 0, dy = 0;
        float ddx = g[i - 1] - 2 * cx + g[i + 1], ddy = g[i - w] - 2 * cx + g[i + w];
        if (ddx < 0) dx = clampf(0.5f * (g[i - 1] - g[i + 1]) / ddx, -0.5f, 0.5f);
        if (ddy < 0) dy = clampf(0.5f * (g[i - w] - g[i + w]) / ddy, -0.5f, 0.5f);
        f->x = x + 0.5f + dx; f->y = y + 0.5f + dy;
        f->level = soft[i];
    }

done:
    free(g); free(tmp); free(soft); free(ixx); free(iyy); free(ixy); free(best);
    return count;
}

// MARK: - The homography

static inline int distance(const iv_feature *a, const iv_feature *b) {
    return __builtin_popcountll(a->bits[0] ^ b->bits[0]) + __builtin_popcountll(a->bits[1] ^ b->bits[1])
         + __builtin_popcountll(a->bits[2] ^ b->bits[2]) + __builtin_popcountll(a->bits[3] ^ b->bits[3]);
}

/// For each of `from`, the nearest of `to` and how near it and the runner-up are.
static void nearest(const iv_feature *from, int nf, const iv_feature *to, int nt, int *index, int *first, int *second) {
    for (int i = 0; i < nf; i++) {
        int d1 = 1 << 20, d2 = 1 << 20, j1 = -1;
        for (int j = 0; j < nt; j++) {
            int d = distance(from + i, to + j);
            if (d < d1) { d2 = d1; d1 = d; j1 = j; } else if (d < d2) { d2 = d; }
        }
        index[i] = j1; first[i] = d1; second[i] = d2;
    }
}

static inline int project(const double *h, double x, double y, double *u, double *v) {
    double z = h[6] * x + h[7] * y + h[8];
    if (z <= 1e-12) return 0;
    *u = (h[0] * x + h[1] * y + h[2]) / z;
    *v = (h[3] * x + h[4] * y + h[5]) / z;
    return 1;
}

static void multiply(const double *a, const double *b, double *out) {
    double m[9];
    for (int r = 0; r < 3; r++) for (int c = 0; c < 3; c++) m[r * 3 + c] = a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c];
    memcpy(out, m, sizeof(m));
}

static double determinant(const double *m) {
    return m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6]);
}

static int invert(const double *m, double *out) {
    double d = determinant(m);
    if (fabs(d) < 1e-300) return 0;
    double r[9] = {
        (m[4] * m[8] - m[5] * m[7]) / d, (m[2] * m[7] - m[1] * m[8]) / d, (m[1] * m[5] - m[2] * m[4]) / d,
        (m[5] * m[6] - m[3] * m[8]) / d, (m[0] * m[8] - m[2] * m[6]) / d, (m[2] * m[3] - m[0] * m[5]) / d,
        (m[3] * m[7] - m[4] * m[6]) / d, (m[1] * m[6] - m[0] * m[7]) / d, (m[0] * m[4] - m[1] * m[3]) / d,
    };
    memcpy(out, r, sizeof(r));
    return 1;
}

/// Solves the 8 × 8 system a·x = b in place (Gaussian elimination, the largest pivot first).
static int solve8(double a[8][8], double b[8], double x[8]) {
    for (int c = 0; c < 8; c++) {
        int p = c;
        for (int r = c + 1; r < 8; r++) if (fabs(a[r][c]) > fabs(a[p][c])) p = r;
        if (fabs(a[p][c]) < 1e-12) return 0;
        if (p != c) {
            for (int k = 0; k < 8; k++) { double t = a[c][k]; a[c][k] = a[p][k]; a[p][k] = t; }
            double t = b[c]; b[c] = b[p]; b[p] = t;
        }
        for (int r = c + 1; r < 8; r++) {
            double f = a[r][c] / a[c][c];
            if (f == 0) continue;
            for (int k = c; k < 8; k++) a[r][k] -= f * a[c][k];
            b[r] -= f * b[c];
        }
    }
    for (int r = 7; r >= 0; r--) {
        double s = b[r];
        for (int k = r + 1; k < 8; k++) s -= a[r][k] * x[k];
        x[r] = s / a[r][r];
    }
    return 1;
}

/// The homography taking the `from` points onto the `to` points (least squares; four pairs or more, chosen by
/// `pick`), scaled so its determinant is 1. The points are centered and scaled first, which keeps the sums even.
static int fit(const double *from, const double *to, const int *pick, int n, double *h) {
    double fc[2] = { 0, 0 }, tc[2] = { 0, 0 }, fd = 0, td = 0;
    for (int i = 0; i < n; i++) {
        int k = pick[i];
        fc[0] += from[k * 2]; fc[1] += from[k * 2 + 1]; tc[0] += to[k * 2]; tc[1] += to[k * 2 + 1];
    }
    fc[0] /= n; fc[1] /= n; tc[0] /= n; tc[1] /= n;
    for (int i = 0; i < n; i++) {
        int k = pick[i];
        fd += hypot(from[k * 2] - fc[0], from[k * 2 + 1] - fc[1]);
        td += hypot(to[k * 2] - tc[0], to[k * 2 + 1] - tc[1]);
    }
    if (fd < 1e-9 || td < 1e-9) return 0;
    double fs = M_SQRT2 * n / fd, ts = M_SQRT2 * n / td;
    double a[8][8] = { { 0 } }, b[8] = { 0 }, s[8];
    for (int i = 0; i < n; i++) {
        int k = pick[i];
        double x = (from[k * 2] - fc[0]) * fs, y = (from[k * 2 + 1] - fc[1]) * fs;
        double u = (to[k * 2] - tc[0]) * ts, v = (to[k * 2 + 1] - tc[1]) * ts;
        double rows[2][8] = { { x, y, 1, 0, 0, 0, -u * x, -u * y }, { 0, 0, 0, x, y, 1, -v * x, -v * y } };
        double rhs[2] = { u, v };
        for (int e = 0; e < 2; e++) {
            for (int p = 0; p < 8; p++) {
                b[p] += rows[e][p] * rhs[e];
                for (int q = 0; q < 8; q++) a[p][q] += rows[e][p] * rows[e][q];
            }
        }
    }
    if (!solve8(a, b, s)) return 0;
    // Back from the centered, scaled points to pixels.
    double hn[9] = { s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7], 1 };
    double tf[9] = { fs, 0, -fs * fc[0], 0, fs, -fs * fc[1], 0, 0, 1 };
    double ti[9] = { 1 / ts, 0, tc[0], 0, 1 / ts, tc[1], 0, 0, 1 };
    multiply(hn, tf, h);
    multiply(ti, h, h);
    double d = determinant(h);
    if (!isfinite(d) || fabs(d) < 1e-30) return 0;
    double scale = cbrt(d);
    for (int i = 0; i < 9; i++) h[i] /= scale;
    return 1;
}

static int agreeing(const double *h, const double *from, const double *to, int n, double tolerance, int *list) {
    int count = 0;
    double t2 = tolerance * tolerance;
    for (int i = 0; i < n; i++) {
        double u, v;
        if (!project(h, from[i * 2], from[i * 2 + 1], &u, &v)) continue;
        double dx = u - to[i * 2], dy = v - to[i * 2 + 1];
        if (dx * dx + dy * dy < t2) list[count++] = i;
    }
    return count;
}

/// More pairs, once it's roughly known how b lies on a (`h`): each corner of b with the corner of a most like it
/// among those within `reach` pixels of where it should be, if they're alike at all (no more than `most` bits
/// apart) and clearly more alike than it is to any other corner of a within `wide` pixels of there, each corner
/// of a taken once. Looking only where a match can be finds the many that are each other's likeness but weren't
/// clearly each other's nearest in the whole picture. Fills `pa` and `pb` (two doubles a
/// pair) and `pairA`, `pairB`, all with room for the smaller of the two counts; returns how many.
static int pairs_near(const iv_feature *a, int na, const iv_feature *b, int nb, const double *h, double reach, double wide, int most,
                      double *pa, double *pb, int *pairA, int *pairB) {
    enum { CELL = 48 };
    float right = 0, bottom = 0;
    for (int i = 0; i < na; i++) {
        if (a[i].x > right) right = a[i].x;
        if (a[i].y > bottom) bottom = a[i].y;
    }
    int cols = (int)(right / CELL) + 1, rows = (int)(bottom / CELL) + 1, count = 0;
    int *start = calloc((size_t)cols * rows + 1, sizeof(int)), *sorted = malloc(sizeof(int) * (size_t)na);
    int *taker = malloc(sizeof(int) * (size_t)na), *apart = malloc(sizeof(int) * (size_t)na);
    if (!start || !sorted || !taker || !apart) goto done;
    for (int i = 0; i < na; i++) start[(int)(a[i].y / CELL) * cols + (int)(a[i].x / CELL) + 1]++;
    for (int c = 0; c < cols * rows; c++) start[c + 1] += start[c];
    for (int i = 0; i < na; i++) { taker[i] = -1; apart[i] = 1 << 20; }
    {
        int *filled = calloc((size_t)cols * rows, sizeof(int));
        if (!filled) goto done;
        for (int i = 0; i < na; i++) {
            int c = (int)(a[i].y / CELL) * cols + (int)(a[i].x / CELL);
            sorted[start[c] + filled[c]++] = i;
        }
        free(filled);
    }
    for (int j = 0; j < nb; j++) {
        double u, v;
        if (!project(h, b[j].x, b[j].y, &u, &v)) continue;
        if (u < -reach || v < -reach || u > right + reach || v > bottom + reach) continue;
        int c0 = clampi((int)((u - wide) / CELL), 0, cols - 1), c1 = clampi((int)((u + wide) / CELL), 0, cols - 1);
        int r0 = clampi((int)((v - wide) / CELL), 0, rows - 1), r1 = clampi((int)((v + wide) / CELL), 0, rows - 1);
        int best = -1, bestApart = most + 1;
        for (int r = r0; r <= r1; r++) {
            for (int c = c0; c <= c1; c++) {
                for (int k = start[r * cols + c]; k < start[r * cols + c + 1]; k++) {
                    int i = sorted[k];
                    double dx = a[i].x - u, dy = a[i].y - v;
                    if (dx * dx + dy * dy > reach * reach) continue;
                    int d = distance(a + i, b + j);
                    if (d < bestApart) { bestApart = d; best = i; }
                }
            }
        }
        if (best >= 0) {
            // Is it clearly more like this one than like any other corner around there? (Where everything looks
            // alike, as on water or leaves, some corner always lies where it should and is alike enough.)
            int second = 1 << 20;
            for (int r = r0; r <= r1; r++) {
                for (int c = c0; c <= c1; c++) {
                    for (int k = start[r * cols + c]; k < start[r * cols + c + 1]; k++) {
                        int i = sorted[k];
                        double dx = a[i].x - u, dy = a[i].y - v, ex = a[i].x - a[best].x, ey = a[i].y - a[best].y;
                        if (dx * dx + dy * dy > wide * wide || ex * ex + ey * ey < 9) continue;
                        int d = distance(a + i, b + j);
                        if (d < second) second = d;
                    }
                }
            }
            if (bestApart >= 0.86 * second) best = -1;
        }
        if (best >= 0 && bestApart < apart[best]) { taker[best] = j; apart[best] = bestApart; }
    }
    for (int i = 0; i < na; i++) {
        if (taker[i] < 0) continue;
        pa[count * 2] = a[i].x; pa[count * 2 + 1] = a[i].y;
        pb[count * 2] = b[taker[i]].x; pb[count * 2 + 1] = b[taker[i]].y;
        pairA[count] = i; pairB[count] = taker[i];
        count++;
    }

done:
    free(start); free(sorted); free(taker); free(apart);
    return count;
}

static int compare_doubles(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

/// Now that it's roughly known how b lies on a, more pairs (`pairs_near`), and the homography fitted to all that
/// agree; again for as long as that finds more (what agreed at first may all lie in one corner of what the two
/// share, and each fit reaches a little farther from it). Returns how many agree, listed in `best`.
static int look_again(const iv_feature *a, int na, const iv_feature *b, int nb, double candidate[9], double tolerance,
                      double *pa, double *pb, int *pairA, int *pairB, int *best, int *pairs) {
    int count = 0;
    for (int pass = 0, before = 0; pass < 6; pass++) {
        double refit[9];
        *pairs = pairs_near(a, na, b, nb, candidate, pass == 0 ? 3 * tolerance : 2 * tolerance, 12 * tolerance, 76, pa, pb, pairA, pairB);
        count = agreeing(candidate, pb, pa, *pairs, tolerance, best);
        if (count < 8) return count;
        if (pass >= 2 && count <= before) break;
        before = count;
        if (!fit(pb, pa, best, count, refit)) break;
        memcpy(candidate, refit, 9 * sizeof(double));
        count = agreeing(candidate, pb, pa, *pairs, tolerance, best);
    }
    return count;
}

int iv_stitch_align(const iv_feature *a, int na, const iv_feature *b, int nb, double tolerance, uint64_t seed,
                    double h[9], int *matched, int *first, int *chance, double *gain) {
    if (matched) *matched = 0;
    if (first) *first = 0;
    if (chance) *chance = 0;
    if (gain) *gain = 1;
    if (!a || !b || na < 12 || nb < 12) return 0;
    int *ab = malloc(sizeof(int) * (size_t)na * 3), *ba = malloc(sizeof(int) * (size_t)nb * 3);
    int limit = na < nb ? na : nb, result = 0;
    double *pa = malloc(sizeof(double) * (size_t)limit * 2), *pb = malloc(sizeof(double) * (size_t)limit * 2);
    double *ratios = malloc(sizeof(double) * (size_t)limit);
    int *pairA = malloc(sizeof(int) * (size_t)limit), *pairB = malloc(sizeof(int) * (size_t)limit);
    int *found = malloc(sizeof(int) * (size_t)limit), *best = malloc(sizeof(int) * (size_t)limit);
    if (!ab || !ba || !pa || !pb || !ratios || !pairA || !pairB || !found || !best) goto done;

    // Pairs that are each other's nearest, and clearly nearer than the runner-up.
    nearest(a, na, b, nb, ab, ab + na, ab + 2 * na);
    nearest(b, nb, a, na, ba, ba + nb, ba + 2 * nb);
    int m = 0;
    for (int i = 0; i < na && m < limit; i++) {
        int j = ab[i], d1 = ab[na + i], d2 = ab[2 * na + i];
        if (j < 0 || d1 > 70 || d1 >= 0.86 * d2 || ba[j] != i) continue;
        // (Kept in order of how clearly they're each other's nearest, the clearest first.)
        double clear = (double)d1 / (d2 > 0 ? d2 : 1);
        int at = m;
        while (at > 0 && ratios[at - 1] > clear) {
            ratios[at] = ratios[at - 1];
            pa[at * 2] = pa[at * 2 - 2]; pa[at * 2 + 1] = pa[at * 2 - 1]; pb[at * 2] = pb[at * 2 - 2]; pb[at * 2 + 1] = pb[at * 2 - 1];
            pairA[at] = pairA[at - 1]; pairB[at] = pairB[at - 1];
            at--;
        }
        ratios[at] = clear;
        pa[at * 2] = a[i].x; pa[at * 2 + 1] = a[i].y; pb[at * 2] = b[j].x; pb[at * 2 + 1] = b[j].y;
        pairA[at] = i; pairB[at] = j;
        m++;
    }
    if (matched) *matched = m;
    if (m < 12) goto done;

    uint64_t state = seed ? seed : 0x9E3779B97F4A7C15ULL;
    int bestCount = 0, rounds = 4000;
    double candidate[9];
    for (int round = 0; round < rounds; round++) {
        // Four pairs at a time, from the clearest pairs at first and from more of them as the rounds go by:
        // right pairs are mostly among the clearest, and where only a few of all the pairs are right (two
        // pictures that share a strip), four right ones are seldom drawn from all of them.
        int among = m <= 16 ? m : 16 + (int)((double)(m - 16) * round / 2000);
        if (among > m) among = m;
        int pick[4];
        for (int k = 0; k < 4; ) {
            int i = (int)(next_random(&state) % (uint64_t)among), again = 0;
            for (int e = 0; e < k; e++) if (pick[e] == i) again = 1;
            if (!again) pick[k++] = i;
        }
        if (!fit(pb, pa, pick, 4, candidate)) continue;
        int count = agreeing(candidate, pb, pa, m, tolerance, found);
        if (count > bestCount) {
            bestCount = count;
            memcpy(best, found, sizeof(int) * (size_t)count);
            // Enough rounds that one of them has very likely picked four right pairs.
            double share = (double)count / m, miss = 1 - share * share * share * share;
            if (miss < 1e-9) break;
            double needed = ceil(log(1e-4) / log(miss)) + 50;
            if (needed < rounds) rounds = needed > round + 1 ? (int)needed : round + 1;
        }
    }
    if (bestCount < 8 || !fit(pb, pa, best, bestCount, candidate)) goto done;
    for (int pass = 0; pass < 4; pass++) {
        int count = agreeing(candidate, pb, pa, m, tolerance, found);
        double refit[9];
        if (count < 8 || !fit(pb, pa, found, count, refit)) break;
        memcpy(candidate, refit, sizeof(refit));
        memcpy(best, found, sizeof(int) * (size_t)count);
        bestCount = count;
    }
    bestCount = agreeing(candidate, pb, pa, m, tolerance, best);
    if (bestCount < 8) goto done;
    if (first) *first = bestCount;
    // How many agree by chance alone: among thousands of corners some lie where any homography puts them, and are
    // alike enough. Counted by looking the same way with the homography pushed aside, twice, where no true pair
    // can agree (a wrong homography gets about as many as these; the right one, those and the true pairs).
    if (chance) {
        static const double aside[2][2] = { { 12, 7 }, { -9, 13 } };
        int sum = 0, pairs = 0;
        for (int t = 0; t < 2; t++) {
            double shifted[9];
            memcpy(shifted, candidate, sizeof(shifted));
            for (int k = 0; k < 3; k++) {
                shifted[k] += aside[t][0] * tolerance * shifted[6 + k];
                shifted[3 + k] += aside[t][1] * tolerance * shifted[6 + k];
            }
            sum += look_again(a, na, b, nb, shifted, tolerance, pa, pb, pairA, pairB, best, &pairs);
        }
        *chance = (sum + 1) / 2;
    }
    bestCount = look_again(a, na, b, nb, candidate, tolerance, pa, pb, pairA, pairB, best, &m);
    if (bestCount < 8) goto done;
    memcpy(h, candidate, sizeof(candidate));
    for (int i = 0; i < bestCount; i++) {
        float la = a[pairA[best[i]]].level, lb = b[pairB[best[i]]].level;
        ratios[i] = lb / (la > 0.02f ? la : 0.02f);
    }
    qsort(ratios, (size_t)bestCount, sizeof(double), compare_doubles);
    if (gain) *gain = ratios[bestCount / 2];
    result = bestCount;

done:
    free(ab); free(ba); free(pa); free(pb); free(ratios); free(pairA); free(pairB); free(found); free(best);
    return result;
}

// MARK: - Laying the pictures in a view

void iv_stitch_low(const uint8_t *rgba, int w, int h, float *low, int lw, int lh) {
    if (!rgba || !low || w <= 0 || h <= 0 || lw <= 0 || lh <= 0) return;
    for (int ly = 0; ly < lh; ly++) {
        int y0 = (int)((int64_t)ly * h / lh), y1 = (int)((int64_t)(ly + 1) * h / lh);
        if (y1 <= y0) y1 = y0 + 1;
        for (int lx = 0; lx < lw; lx++) {
            int x0 = (int)((int64_t)lx * w / lw), x1 = (int)((int64_t)(lx + 1) * w / lw);
            if (x1 <= x0) x1 = x0 + 1;
            uint64_t sum[3] = { 0, 0, 0 };
            for (int y = y0; y < y1; y++) {
                const uint8_t *p = rgba + ((size_t)y * w + x0) * 4;
                for (int x = x0; x < x1; x++, p += 4) { sum[0] += p[0]; sum[1] += p[1]; sum[2] += p[2]; }
            }
            double count = (double)(x1 - x0) * (y1 - y0);
            float *o = low + ((size_t)ly * lw + lx) * 3;
            o[0] = (float)(sum[0] / count); o[1] = (float)(sum[1] / count); o[2] = (float)(sum[2] / count);
        }
    }
    // Twice [1 2 1] each way.
    float *tmp = malloc(sizeof(float) * (size_t)lw * lh * 3);
    if (!tmp) return;
    for (int pass = 0; pass < 2; pass++) {
        for (int y = 0; y < lh; y++) {
            for (int x = 0; x < lw; x++) {
                const float *l = low + ((size_t)y * lw + clampi(x - 1, 0, lw - 1)) * 3, *c = low + ((size_t)y * lw + x) * 3,
                            *r = low + ((size_t)y * lw + clampi(x + 1, 0, lw - 1)) * 3;
                float *o = tmp + ((size_t)y * lw + x) * 3;
                for (int k = 0; k < 3; k++) o[k] = 0.25f * l[k] + 0.5f * c[k] + 0.25f * r[k];
            }
        }
        for (int y = 0; y < lh; y++) {
            for (int x = 0; x < lw; x++) {
                const float *u = tmp + ((size_t)clampi(y - 1, 0, lh - 1) * lw + x) * 3, *c = tmp + ((size_t)y * lw + x) * 3,
                            *d = tmp + ((size_t)clampi(y + 1, 0, lh - 1) * lw + x) * 3;
                float *o = low + ((size_t)y * lw + x) * 3;
                for (int k = 0; k < 3; k++) o[k] = 0.25f * u[k] + 0.5f * c[k] + 0.25f * d[k];
            }
        }
    }
    free(tmp);
}

/// The direction seen at a point of the view (its pixels, the middle 0, 0).
static inline void view_ray(int projection, double scale, double px, double py, double ray[3]) {
    double u = px / scale, v = py / scale;
    switch (projection) {
    case IV_STITCH_CYLINDER:
        ray[0] = sin(u); ray[1] = v; ray[2] = cos(u);
        break;
    case IV_STITCH_SPHERE:
        ray[0] = sin(u) * cos(v); ray[1] = sin(v); ray[2] = cos(u) * cos(v);
        break;
    default:
        ray[0] = u; ray[1] = v; ray[2] = 1;
    }
}

/// Where a direction shows in the view (its pixels), or 0 if it's too far round to.
static inline int view_point(int projection, double scale, const double ray[3], double *px, double *py) {
    double x = ray[0], y = ray[1], z = ray[2], flat = hypot(x, z);
    switch (projection) {
    case IV_STITCH_CYLINDER: {
        double u = atan2(x, z);
        if (flat < 1e-12 || fabs(u) > 175 * M_PI / 180 || fabs(y) > 3.73 * flat) return 0;
        *px = u * scale; *py = y / flat * scale;
        return 1;
    }
    case IV_STITCH_SPHERE: {
        double u = atan2(x, z), v = atan2(y, flat);
        if (fabs(u) > 175 * M_PI / 180 || fabs(v) > 88 * M_PI / 180) return 0;
        *px = u * scale; *py = v * scale;
        return 1;
    }
    default:
        // (No further than about 72° off the middle: beyond, a flat view stretches without end.)
        if (z <= 1e-12 || hypot(x, y) > 3.08 * z) return 0;
        *px = x / z * scale; *py = y / z * scale;
        return 1;
    }
}

int iv_stitch_bounds(const iv_stitch_source *sources, int count, int projection, double scale, double bounds[4], int *trimmed) {
    double lo[2] = { INFINITY, INFINITY }, hi[2] = { -INFINITY, -INFINITY };
    int cut = 0, any = 0;
    enum { STEPS = 96 };
    for (int s = 0; s < count; s++) {
        double back[9];
        if (!invert(sources[s].toSource, back)) continue;
        for (int iy = 0; iy <= STEPS; iy++) {
            for (int ix = 0; ix <= STEPS; ix++) {
                double x = (double)ix / STEPS * sources[s].width, y = (double)iy / STEPS * sources[s].height;
                double ray[3] = { back[0] * x + back[1] * y + back[2], back[3] * x + back[4] * y + back[5], back[6] * x + back[7] * y + back[8] };
                double px, py;
                if (!view_point(projection, scale, ray, &px, &py)) { cut = 1; continue; }
                if (px < lo[0]) lo[0] = px;
                if (py < lo[1]) lo[1] = py;
                if (px > hi[0]) hi[0] = px;
                if (py > hi[1]) hi[1] = py;
                any = 1;
            }
        }
    }
    if (trimmed) *trimmed = cut;
    if (!any) return 0;
    bounds[0] = lo[0]; bounds[1] = lo[1]; bounds[2] = hi[0]; bounds[3] = hi[1];
    return 1;
}

static inline void sample_near(const iv_stitch_source *s, double sx, double sy, float out[3]) {
    double fx = sx - 0.5, fy = sy - 0.5;
    int x0 = (int)floor(fx), y0 = (int)floor(fy);
    float ax = (float)(fx - x0), ay = (float)(fy - y0);
    int xa = clampi(x0, 0, s->width - 1), xb = clampi(x0 + 1, 0, s->width - 1);
    int ya = clampi(y0, 0, s->height - 1), yb = clampi(y0 + 1, 0, s->height - 1);
    const uint8_t *p00 = s->rgba + ((size_t)ya * s->width + xa) * 4, *p10 = s->rgba + ((size_t)ya * s->width + xb) * 4;
    const uint8_t *p01 = s->rgba + ((size_t)yb * s->width + xa) * 4, *p11 = s->rgba + ((size_t)yb * s->width + xb) * 4;
    for (int k = 0; k < 3; k++) {
        float top = p00[k] + (p10[k] - p00[k]) * ax, bottom = p01[k] + (p11[k] - p01[k]) * ax;
        out[k] = top + (bottom - top) * ay;
    }
}

/// Catmull-Rom weights for a point `t` of the way from the second of four samples to the third.
static inline void cubic_weights(float t, float w[4]) {
    float t2 = t * t, t3 = t2 * t;
    w[0] = -0.5f * t3 + t2 - 0.5f * t;
    w[1] = 1.5f * t3 - 2.5f * t2 + 1;
    w[2] = -1.5f * t3 + 2 * t2 + 0.5f * t;
    w[3] = 0.5f * t3 - 0.5f * t2;
}

static inline void sample_sharp(const iv_stitch_source *s, double sx, double sy, float out[3]) {
    double fx = sx - 0.5, fy = sy - 0.5;
    int x0 = (int)floor(fx), y0 = (int)floor(fy);
    float wx[4], wy[4];
    cubic_weights((float)(fx - x0), wx);
    cubic_weights((float)(fy - y0), wy);
    float sum[3] = { 0, 0, 0 };
    for (int j = 0; j < 4; j++) {
        const uint8_t *row = s->rgba + (size_t)clampi(y0 - 1 + j, 0, s->height - 1) * s->width * 4;
        float line[3] = { 0, 0, 0 };
        for (int i = 0; i < 4; i++) {
            const uint8_t *p = row + (size_t)clampi(x0 - 1 + i, 0, s->width - 1) * 4;
            line[0] += wx[i] * p[0]; line[1] += wx[i] * p[1]; line[2] += wx[i] * p[2];
        }
        sum[0] += wy[j] * line[0]; sum[1] += wy[j] * line[1]; sum[2] += wy[j] * line[2];
    }
    out[0] = sum[0]; out[1] = sum[1]; out[2] = sum[2];
}

/// A small copy of a picture (`map`, mw × mh, three floats a pixel) at a point of the picture itself.
static inline void sample_map(const iv_stitch_source *s, const float *map, int mw, int mh, double sx, double sy, float out[3]) {
    double fx = sx * mw / s->width - 0.5, fy = sy * mh / s->height - 0.5;
    int x0 = (int)floor(fx), y0 = (int)floor(fy);
    float ax = (float)(fx - x0), ay = (float)(fy - y0);
    int xa = clampi(x0, 0, mw - 1), xb = clampi(x0 + 1, 0, mw - 1);
    int ya = clampi(y0, 0, mh - 1), yb = clampi(y0 + 1, 0, mh - 1);
    const float *p00 = map + ((size_t)ya * mw + xa) * 3, *p10 = map + ((size_t)ya * mw + xb) * 3;
    const float *p01 = map + ((size_t)yb * mw + xa) * 3, *p11 = map + ((size_t)yb * mw + xb) * 3;
    for (int k = 0; k < 3; k++) {
        float top = p00[k] + (p10[k] - p00[k]) * ax, bottom = p01[k] + (p11[k] - p01[k]) * ax;
        out[k] = top + (bottom - top) * ay;
    }
}

/// How much of a picture counts at a point of it: more toward its middle than at its edges (0...1).
static inline double edge_weight(const iv_stitch_source *s, double sx, double sy) {
    double edge = fmin(fmin(sx, s->width - sx), fmin(sy, s->height - sy)) / (0.5 * (s->width < s->height ? s->width : s->height));
    return edge < 1e-4 ? 1e-4 : edge > 1 ? 1 : edge;
}

/// Where a direction of the view falls in a picture, or 0 if it doesn't.
static inline int source_point(const iv_stitch_source *s, const double ray[3], double *sx, double *sy) {
    const double *m = s->toSource;
    double z = m[6] * ray[0] + m[7] * ray[1] + m[8] * ray[2];
    if (z <= 1e-12) return 0;
    *sx = (m[0] * ray[0] + m[1] * ray[1] + m[2] * ray[2]) / z;
    *sy = (m[3] * ray[0] + m[4] * ray[1] + m[5] * ray[2]) / z;
    return *sx >= 0 && *sy >= 0 && *sx <= s->width && *sy <= s->height;
}

typedef struct {
    const iv_stitch_source *sources;
    int count;
    iv_stitch_view view;
    uint8_t *out;
    int width, quality, firstRow;
} render_job;

static void render_row(void *context, size_t index) {
    const render_job *job = context;
    const iv_stitch_seams *seams = job->view.seams;
    int y = job->firstRow + (int)index;
    uint8_t *o = job->out + (size_t)y * job->width * 4;
    for (int x = 0; x < job->width; x++, o += 4) {
        double ray[3];
        view_ray(job->view.projection, job->view.scale, x + 0.5 + job->view.left, y + 0.5 + job->view.top, ray);
        // Where this is on the seams' grid: the four cells around it, and how much of each.
        size_t cell[4] = { 0, 0, 0, 0 };
        double share[4] = { 0, 0, 0, 0 };
        int placed = 0;
        if (seams) {
            const double *t = job->view.toSeams;
            double turned[3] = { t[0] * ray[0] + t[1] * ray[1] + t[2] * ray[2], t[3] * ray[0] + t[4] * ray[1] + t[5] * ray[2],
                                 t[6] * ray[0] + t[7] * ray[1] + t[8] * ray[2] }, gx, gy;
            if (view_point(IV_STITCH_SPHERE, seams->scale, turned, &gx, &gy)) {
                gx -= seams->left + 0.5; gy -= seams->top + 0.5;
                if (gx > -1 && gy > -1 && gx < seams->width && gy < seams->height) {
                    int x0 = (int)floor(gx), y0 = (int)floor(gy);
                    double ax = gx - x0, ay = gy - y0;
                    int xa = clampi(x0, 0, seams->width - 1), xb = clampi(x0 + 1, 0, seams->width - 1);
                    int ya = clampi(y0, 0, seams->height - 1), yb = clampi(y0 + 1, 0, seams->height - 1);
                    cell[0] = (size_t)ya * seams->width + xa; cell[1] = (size_t)ya * seams->width + xb;
                    cell[2] = (size_t)yb * seams->width + xa; cell[3] = (size_t)yb * seams->width + xb;
                    share[0] = (1 - ax) * (1 - ay) / 255; share[1] = ax * (1 - ay) / 255;
                    share[2] = (1 - ax) * ay / 255; share[3] = ax * ay / 255;
                    placed = 1;
                }
            }
        }
        // (Doubles: a weight goes down to 1e-4, whose 16th power is nothing at all as a float, and a picture's
        // outermost pixels, where no other picture covers, came out black.)
        enum { MOST = 24 };
        double light[3] = { 0, 0, 0 }, shape[3] = { 0, 0, 0 }, detail[3] = { 0, 0, 0 }, lights = 0, shapes = 0, details = 0;
        double bases[MOST][3], weights[MOST], lit[3] = { 0, 0, 0 };
        int covering = 0;
        for (int i = 0; i < job->count; i++) {
            const iv_stitch_source *s = job->sources + i;
            double sx, sy;
            if (!source_point(s, ray, &sx, &sy)) continue;
            double w = edge_weight(s, sx, sy);
            double w2 = w * w, w4 = w2 * w2, w8 = w4 * w4, w16 = w8 * w8;
            // Broad shapes and detail by the seams: all from the picture a place is given to, a little from
            // its neighbor just across a seam. (And never quite nothing, so that a place the grid gives to a
            // picture that doesn't reach it is still shown, by whichever does.)
            double broad = w, sharp = w16;
            if (placed) {
                const uint8_t *own = seams->own + (size_t)i * seams->width * seams->height;
                const uint8_t *soft = seams->soft + (size_t)i * seams->width * seams->height;
                double mine = own[cell[0]] * share[0] + own[cell[1]] * share[1] + own[cell[2]] * share[2] + own[cell[3]] * share[3];
                double near = soft[cell[0]] * share[0] + soft[cell[1]] * share[1] + soft[cell[2]] * share[2] + soft[cell[3]] * share[3];
                // (Fading out toward the picture's own edge, where a seam along it would otherwise end at once.)
                broad = near * fmin(1, w / 0.06) + 1e-6 * w;
                sharp = mine * fmin(1, w / 0.012) + 1e-9 * w16;
            }
            float color[3], soft[3], base[3];
            if (job->quality > 0) sample_sharp(s, sx, sy, color); else sample_near(s, sx, sy, color);
            sample_map(s, s->low, s->lowWidth, s->lowHeight, sx, sy, soft);
            sample_map(s, s->base, s->baseWidth, s->baseHeight, sx, sy, base);
            for (int k = 0; k < 3; k++) {
                lit[k] += broad * base[k] * s->gain;
                shape[k] += broad * (soft[k] - base[k]) * s->gain;
                detail[k] += sharp * (color[k] - soft[k]) * s->gain;
            }
            shapes += broad; details += sharp;
            if (covering < MOST) {
                for (int k = 0; k < 3; k++) bases[covering][k] = base[k] * s->gain;
                weights[covering++] = w;
            }
        }
        if (covering == 0 || shapes <= 0) { o[0] = o[1] = o[2] = o[3] = 0; continue; }
        // How light and what color: the pictures cross-fade over all they share, but only those that are about
        // as light there as the one the place is given to. (One with something else in front of it there, a
        // roof against the others' sky, would leave a smudge of it.)
        for (int c = 0; c < covering; c++) {
            double apart = (fabs(bases[c][0] - lit[0] / shapes) + fabs(bases[c][1] - lit[1] / shapes) + fabs(bases[c][2] - lit[2] / shapes)) / (3 * 24.0);
            double alike = weights[c] / (1 + apart * apart * apart * apart);
            for (int k = 0; k < 3; k++) light[k] += alike * bases[c][k];
            lights += alike;
        }
        for (int k = 0; k < 3; k++) {
            double v = light[k] / lights + (shapes > 0 ? shape[k] / shapes : 0) + (details > 0 ? detail[k] / details : 0);
            o[k] = (uint8_t)lround(v < 0 ? 0 : v > 255 ? 255 : v);
        }
        o[3] = 255;
    }
}

int iv_stitch_render(const iv_stitch_source *sources, int count, const iv_stitch_view *view, uint8_t *out, int width, int height,
                     int quality, iv_fill_progress progress, void *context) {
    if (!sources || !view || !out || count <= 0 || width <= 0 || height <= 0 || view->scale <= 0) return IV_FILL_BAD_INPUT;
    for (int i = 0; i < count; i++) {
        if (!sources[i].rgba || !sources[i].low || !sources[i].base || sources[i].width <= 0 || sources[i].height <= 0
            || sources[i].lowWidth <= 0 || sources[i].lowHeight <= 0 || sources[i].baseWidth <= 0 || sources[i].baseHeight <= 0) return IV_FILL_BAD_INPUT;
    }
    if (view->seams && view->seams->count != count) return IV_FILL_BAD_INPUT;
    render_job job = { sources, count, *view, out, width, quality, 0 };
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    enum { BAND = 64 };
    for (int y = 0; y < height; y += BAND) {
        int rows = height - y < BAND ? height - y : BAND;
        job.firstRow = y;
        dispatch_apply_f((size_t)rows, queue, &job, render_row);
        if (progress && progress(context, (double)(y + rows) / height)) return IV_FILL_CANCELLED;
    }
    return IV_FILL_OK;
}

// MARK: - Seams

void iv_stitch_seams_free(iv_stitch_seams *seams) {
    if (!seams) return;
    free(seams->own); free(seams->soft); free(seams);
}

typedef struct {
    const iv_stitch_source *sources;
    int count, width;
    double scale, left, top;
    /// For each picture, each cell: how much of the picture counts there (0 where it doesn't reach), and its
    /// broad color there.
    float **weight, **color;
} seam_job;

static void seam_row(void *context, size_t index) {
    const seam_job *job = context;
    int y = (int)index;
    for (int x = 0; x < job->width; x++) {
        double ray[3];
        size_t i = (size_t)y * job->width + x;
        view_ray(IV_STITCH_SPHERE, job->scale, x + 0.5 + job->left, y + 0.5 + job->top, ray);
        for (int k = 0; k < job->count; k++) {
            const iv_stitch_source *s = job->sources + k;
            double sx, sy;
            if (!source_point(s, ray, &sx, &sy)) { job->weight[k][i] = 0; continue; }
            float c[3];
            sample_map(s, s->low, s->lowWidth, s->lowHeight, sx, sy, c);
            job->weight[k][i] = (float)edge_weight(s, sx, sy);
            for (int e = 0; e < 3; e++) job->color[k][i * 3 + e] = c[e] * s->gain;
        }
    }
}

iv_stitch_seams *iv_stitch_seams_make(const iv_stitch_source *sources, int count, const int *order, const float *fine, double scale,
                                      int maxCells, float bias, float prefer, float soften) {
    if (!sources || !order || count <= 0 || count > 250 || scale <= 0 || maxCells < 64) return NULL;
    double b[4];
    int trimmed = 0;
    if (!iv_stitch_bounds(sources, count, IV_STITCH_SPHERE, scale, b, &trimmed)) return NULL;
    double cells = (b[2] - b[0] + 6) * (b[3] - b[1] + 6);
    if (cells > maxCells) {
        scale *= sqrt(maxCells / cells);
        if (!iv_stitch_bounds(sources, count, IV_STITCH_SPHERE, scale, b, &trimmed)) return NULL;
    }
    // (Three cells to spare all round.)
    int w = (int)ceil(b[2] - b[0]) + 6, h = (int)ceil(b[3] - b[1]) + 6;
    size_t n = (size_t)w * h;
    iv_stitch_seams *seams = calloc(1, sizeof(iv_stitch_seams));
    float **weight = calloc((size_t)count, sizeof(float *)), **color = calloc((size_t)count, sizeof(float *));
    uint8_t *labels = malloc(n), *in = malloc(n), *side = malloc(n), *spare = malloc(n);
    float *stay = malloc(sizeof(float) * n), *go = malloc(sizeof(float) * n), *right = malloc(sizeof(float) * n), *down = malloc(sizeof(float) * n);
    float *differ = malloc(sizeof(float) * n), *tmp = malloc(sizeof(float) * n);
    int ok = 0;
    if (!seams || !weight || !color || !labels || !in || !side || !spare || !stay || !go || !right || !down || !differ || !tmp) goto done;
    for (int k = 0; k < count; k++) {
        weight[k] = malloc(sizeof(float) * n);
        color[k] = malloc(sizeof(float) * n * 3);
        if (!weight[k] || !color[k]) goto done;
    }
    seams->width = w; seams->height = h; seams->count = count;
    seams->scale = scale; seams->left = floor(b[0]) - 3; seams->top = floor(b[1]) - 3;
    seams->own = calloc(n * (size_t)count, 1);
    seams->soft = calloc(n * (size_t)count, 1);
    if (!seams->own || !seams->soft) goto done;

    seam_job job = { sources, count, w, scale, seams->left, seams->top, weight, color };
    dispatch_apply_f((size_t)h, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &job, seam_row);
    // A picture's outermost two cells are no one's: what's asked of a picture near a seam is then always well
    // inside it.
    for (int k = 0; k < count; k++) {
        for (int pass = 0; pass < 2; pass++) {
            for (size_t i = 0; i < n; i++) {
                int x = (int)(i % (size_t)w), y = (int)(i / (size_t)w);
                spare[i] = weight[k][i] > 0 && x > 0 && y > 0 && x + 1 < w && y + 1 < h
                    && weight[k][i - 1] > 0 && weight[k][i + 1] > 0 && weight[k][i - w] > 0 && weight[k][i + w] > 0;
            }
            for (size_t i = 0; i < n; i++) if (!spare[i]) weight[k][i] = 0;
        }
    }

    memset(labels, 255, n);
    for (int turn = 0; turn < count; turn++) {
        int s = order[turn];
        if (s < 0 || s >= count) goto done;
        const float *mine = weight[s];
        size_t shared = 0;
        for (size_t i = 0; i < n; i++) {
            in[i] = labels[i] != 255 && mine[i] > 0;
            shared += in[i];
        }
        if (shared > 0) {
            // What it costs to draw the line between two cells: how far apart this picture and what's there
            // already are at both.
            for (size_t i = 0; i < n; i++) {
                if (!in[i]) { differ[i] = 0; continue; }
                const float *a = color[labels[i]] + i * 3, *c = color[s] + i * 3;
                differ[i] = fabsf(a[0] - c[0]) + fabsf(a[1] - c[1]) + fabsf(a[2] - c[2]);
            }
            for (size_t i = 0; i < n; i++) {
                stay[i] = go[i] = right[i] = down[i] = 0;
                if (!in[i]) continue;
                int x = (int)(i % (size_t)w), y = (int)(i / (size_t)w);
                if (x + 1 < w && in[i + 1]) right[i] = differ[i] + differ[i + 1] + 0.5f;
                if (y + 1 < h && in[i + w]) down[i] = differ[i] + differ[i + w] + 0.5f;
                // Beside what only the others show, a cell stays theirs; beside what only this picture shows,
                // it's this picture's. Otherwise it leans to the one it's nearer the middle of.
                int theirs = 0, own = 0;
                size_t around[4] = { i - 1, i + 1, i - (size_t)w, i + (size_t)w };
                int there[4] = { x > 0, x + 1 < w, y > 0, y + 1 < h };
                for (int e = 0; e < 4; e++) {
                    if (!there[e]) continue;
                    size_t j = around[e];
                    if (labels[j] != 255 && mine[j] <= 0) theirs = 1;
                    if (labels[j] == 255 && mine[j] > 0) own = 1;
                }
                float lean = bias * (mine[i] - weight[labels[i]][i]);
                // And, more strongly, to the picture that shows the place more finely (by more than a lens's
                // tolerance): without this a wide picture laid over closer ones took all of them, since only
                // then is there no line to pay for, and the stitched picture was the wide one enlarged.
                if (fine) {
                    float finer = fine[s] - fine[labels[i]];
                    if (fabsf(finer) > 0.2f) lean += prefer * clampf(finer, -2, 2);
                }
                if (lean > 0) stay[i] = lean; else go[i] = -lean;
                if (theirs) go[i] += 1e9f; else if (own) stay[i] += 1e9f;
            }
            if (!iv_grid_cut(w, h, in, stay, go, right, down, side)) goto done;
        }
        for (size_t i = 0; i < n; i++) {
            if (in[i] ? side[i] : (labels[i] == 255 && mine[i] > 0)) labels[i] = (uint8_t)s;
        }
    }
    // The cells left to no one around the pictures' outer edges go with their neighbors.
    for (int pass = 0; pass < 3; pass++) {
        memcpy(spare, labels, n);
        for (size_t i = 0; i < n; i++) {
            if (spare[i] != 255) continue;
            int x = (int)(i % (size_t)w), y = (int)(i / (size_t)w);
            if (x > 0 && spare[i - 1] != 255) labels[i] = spare[i - 1];
            else if (x + 1 < w && spare[i + 1] != 255) labels[i] = spare[i + 1];
            else if (y > 0 && spare[i - w] != 255) labels[i] = spare[i - w];
            else if (y + 1 < h && spare[i + w] != 255) labels[i] = spare[i + w];
        }
    }
    for (int k = 0; k < count; k++) {
        uint8_t *own = seams->own + (size_t)k * n, *soft = seams->soft + (size_t)k * n;
        for (size_t i = 0; i < n; i++) {
            own[i] = labels[i] == k ? 255 : 0;
            differ[i] = own[i];
        }
        if (soften > 0.3f) blur(differ, differ, tmp, w, h, soften);
        for (size_t i = 0; i < n; i++) soft[i] = (uint8_t)lroundf(clampf(differ[i], 0, 255));
    }
    ok = 1;

done:
    if (weight) for (int k = 0; k < count; k++) free(weight[k]);
    if (color) for (int k = 0; k < count; k++) free(color[k]);
    free(weight); free(color); free(labels); free(in); free(side); free(spare);
    free(stay); free(go); free(right); free(down); free(differ); free(tmp);
    if (!ok) { iv_stitch_seams_free(seams); return NULL; }
    return seams;
}

// MARK: - The part that's covered

int iv_stitch_covered_rect(const uint8_t *rgba, int w, int h, int rect[4]) {
    if (!rgba || w <= 0 || h <= 0) return 0;
    int *heights = calloc((size_t)w + 1, sizeof(int)), *stack = malloc(sizeof(int) * ((size_t)w + 1));
    int64_t best = 0;
    if (!heights || !stack) { free(heights); free(stack); return 0; }
    for (int y = 0; y < h; y++) {
        const uint8_t *row = rgba + (size_t)y * w * 4;
        for (int x = 0; x < w; x++) heights[x] = row[x * 4 + 3] == 255 ? heights[x] + 1 : 0;
        // The largest rectangle under this row's skyline (each column's run of covered pixels up to here).
        int top = 0;
        for (int x = 0; x <= w; x++) {
            int height = x < w ? heights[x] : 0;
            while (top > 0 && heights[stack[top - 1]] >= height) {
                int tall = heights[stack[--top]];
                int left = top > 0 ? stack[top - 1] + 1 : 0;
                int64_t area = (int64_t)tall * (x - left);
                if (area > best) {
                    best = area;
                    rect[0] = left; rect[1] = y - tall + 1; rect[2] = x - left; rect[3] = tall;
                }
            }
            stack[top++] = x;
        }
    }
    free(heights); free(stack);
    return best > 0;
}

int64_t iv_stitch_spread(uint8_t *rgba, int w, int h) {
    if (!rgba || w <= 0 || h <= 0 || (int64_t)w * h > UINT32_MAX) return -1;
    size_t n = (size_t)w * h;
    // Alpha, while this works: 0 uncovered, 1 uncovered and in line for a color, 255 covered.
    int64_t bare = 0;
    for (size_t i = 0; i < n; i++) if (rgba[i * 4 + 3] != 255) { rgba[i * 4 + 3] = 0; bare++; }
    if (bare == 0) return 0;
    if ((size_t)bare == n) return -1;
    uint32_t *line = malloc(sizeof(uint32_t) * (size_t)bare);
    if (!line) return -1;
    // First in line: what's uncovered right beside something covered.
    size_t count = 0;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            size_t i = (size_t)y * w + x;
            if (rgba[i * 4 + 3] != 0) continue;
            if ((x > 0 && rgba[(i - 1) * 4 + 3] == 255) || (x + 1 < w && rgba[(i + 1) * 4 + 3] == 255)
                || (y > 0 && rgba[(i - w) * 4 + 3] == 255) || (y + 1 < h && rgba[(i + w) * 4 + 3] == 255)) {
                rgba[i * 4 + 3] = 1;
                line[count++] = (uint32_t)i;
            }
        }
    }
    // A ring at a time, outward from what's covered: each pixel the average of the covered ones round it
    // (covered only once its whole ring is colored, so a ring takes nothing from itself).
    size_t from = 0;
    while (from < count) {
        size_t to = count;
        for (size_t k = from; k < to; k++) {
            size_t i = line[k];
            int x = (int)(i % w), y = (int)(i / w), sum[3] = { 0, 0, 0 }, among = 0;
            for (int dy = -1; dy <= 1; dy++) {
                for (int dx = -1; dx <= 1; dx++) {
                    int xx = x + dx, yy = y + dy;
                    if (xx < 0 || yy < 0 || xx >= w || yy >= h) continue;
                    const uint8_t *q = rgba + ((size_t)yy * w + xx) * 4;
                    if (q[3] != 255) continue;
                    sum[0] += q[0]; sum[1] += q[1]; sum[2] += q[2];
                    among++;
                }
            }
            if (among > 0) for (int c = 0; c < 3; c++) rgba[i * 4 + c] = (uint8_t)((sum[c] + among / 2) / among);
        }
        for (size_t k = from; k < to; k++) rgba[(size_t)line[k] * 4 + 3] = 255;
        for (size_t k = from; k < to; k++) {
            size_t i = line[k];
            int x = (int)(i % w), y = (int)(i / w);
            if (x > 0 && rgba[(i - 1) * 4 + 3] == 0) { rgba[(i - 1) * 4 + 3] = 1; line[count++] = (uint32_t)(i - 1); }
            if (x + 1 < w && rgba[(i + 1) * 4 + 3] == 0) { rgba[(i + 1) * 4 + 3] = 1; line[count++] = (uint32_t)(i + 1); }
            if (y > 0 && rgba[(i - w) * 4 + 3] == 0) { rgba[(i - w) * 4 + 3] = 1; line[count++] = (uint32_t)(i - w); }
            if (y + 1 < h && rgba[(i + w) * 4 + 3] == 0) { rgba[(i + w) * 4 + 3] = 1; line[count++] = (uint32_t)(i + w); }
        }
        from = to;
    }
    free(line);
    return bare;
}
