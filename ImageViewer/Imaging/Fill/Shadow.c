#include "Shadow.h"
#include "../Stitch/StitchCut.h"

#include <dispatch/dispatch.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// (For trying the engine outside the app, with scripts/shadow-lab.c, built with -DIV_SHADOW_LAB: IV_SHADOW_TRACE=1
// says what it found on the way; IV_SHADOW_WAY=0 to 4 tries only one of the five ways, 5 or 6 one of a face's two; IV_SHADOW_DUMP=<path>
// writes what each way found, a cell to a pixel, as <path>-<way>.pgm, and what the third way left out as
// <path>-runs-on.pgm, and the fourth way's surface as <path>-surface.pgm; IV_SHADOW_NODRIFT=1 leaves the shade's light as the edge has it all the way across.)
#ifdef IV_SHADOW_LAB
#include <stdio.h>
#define TRACE(...) do { if (getenv("IV_SHADOW_TRACE")) fprintf(stderr, __VA_ARGS__); } while (0)
#else
#define TRACE(...) do {} while (0)
#endif

// Remove Shadows. A small copy of the picture (about 1024 pixels) is worked on: finding the shadow, its edge, and
// what shade becomes in sun. That's the plan, and it's laid over the picture at full size: per channel,
// log(out) = off + slope * log(in), with `off` and `slope` (and how much of each pixel changes) smooth enough to
// be carried up from the small copy, so the full picture's own detail is what's redrawn. Light is linear
// throughout, and may be brighter than white (an HDR photo's highlights).

#define EPS 0.001f
#define LUT_N 256
#define LUT_LO (-7.0f)
#define LUT_HI 0.5f

static const float LUM[3] = {0.2126f, 0.7152f, 0.0722f};

// MARK: Small tools

static float *fnew(long n) { return (float *)calloc((size_t)(n > 0 ? n : 1), sizeof(float)); }
static uint8_t *bnew(long n) { return (uint8_t *)calloc((size_t)(n > 0 ? n : 1), 1); }

static inline int clampi(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

/// One line of a box blur (radius r, the ends repeated).
static void box_line(const float *src, float *dst, int n, long stride, int r) {
    double sum = 0;
    for (int k = -r; k <= r; k++) sum += src[(long)clampi(k, 0, n - 1) * stride];
    float inv = 1.0f / (float)(2 * r + 1);
    for (int i = 0; i < n; i++) {
        dst[(long)i * stride] = (float)sum * inv;
        sum += src[(long)clampi(i + r + 1, 0, n - 1) * stride] - src[(long)clampi(i - r, 0, n - 1) * stride];
    }
}

static void box(float *a, float *tmp, int w, int h, int r) {
    if (r <= 0) return;
    for (int y = 0; y < h; y++) box_line(a + (long)y * w, tmp + (long)y * w, w, 1, r);
    // Down the columns, a row at a time (a running sum for each column).
    double *sum = (double *)calloc((size_t)w, sizeof(double));
    for (int k = -r; k <= r; k++) {
        const float *row = tmp + (long)clampi(k, 0, h - 1) * w;
        for (int x = 0; x < w; x++) sum[x] += row[x];
    }
    float inv = 1.0f / (float)(2 * r + 1);
    for (int y = 0; y < h; y++) {
        float *out = a + (long)y * w;
        const float *add = tmp + (long)clampi(y + r + 1, 0, h - 1) * w, *sub = tmp + (long)clampi(y - r, 0, h - 1) * w;
        for (int x = 0; x < w; x++) {
            out[x] = (float)sum[x] * inv;
            sum[x] += add[x] - sub[x];
        }
    }
    free(sum);
}

/// Three box blurs: near enough a Gaussian.
static void blur(float *a, float *tmp, int w, int h, double radius) {
    int r = (int)lround(radius);
    if (r < 1) r = 1;
    for (int i = 0; i < 3; i++) box(a, tmp, w, h, r);
}

/// The greatest (sign > 0) or least value within r, the edges repeated.
static void extreme(float *a, float *tmp, int w, int h, int r, int sign) {
    if (r <= 0) return;
    for (int y = 0; y < h; y++) {
        const float *row = a + (long)y * w;
        float *out = tmp + (long)y * w;
        for (int x = 0; x < w; x++) {
            float v = row[x];
            int lo = x - r < 0 ? 0 : x - r, hi = x + r >= w ? w - 1 : x + r;
            if (sign > 0) { for (int k = lo; k <= hi; k++) if (row[k] > v) v = row[k]; }
            else { for (int k = lo; k <= hi; k++) if (row[k] < v) v = row[k]; }
            out[x] = v;
        }
    }
    for (int y = 0; y < h; y++) {
        int lo = y - r < 0 ? 0 : y - r, hi = y + r >= h ? h - 1 : y + r;
        float *out = a + (long)y * w;
        for (int x = 0; x < w; x++) {
            float v = tmp[(long)y * w + x];
            if (sign > 0) { for (int k = lo; k <= hi; k++) { float t = tmp[(long)k * w + x]; if (t > v) v = t; } }
            else { for (int k = lo; k <= hi; k++) { float t = tmp[(long)k * w + x]; if (t < v) v = t; } }
            out[x] = v;
        }
    }
}

/// A mask grown (grow != 0) or shrunk by r (as squares grow: the chessboard distance), in place. The picture's
/// edge neither grows nor shrinks it.
static void morph(uint8_t *m, int w, int h, int r, int grow) {
    if (r <= 0) return;
    long n = (long)w * h;
    int far = r + 1;
    // Distance of each pixel to the nearest pixel of the kind that spreads (set ones to grow, unset to shrink).
    uint16_t *d = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n);
    for (long i = 0; i < n; i++) d[i] = ((m[i] != 0) == (grow != 0)) ? 0 : (uint16_t)far;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            long i = (long)y * w + x;
            int v = d[i];
            if (v == 0) continue;
            if (x > 0 && d[i - 1] + 1 < v) v = d[i - 1] + 1;
            if (y > 0) {
                if (d[i - w] + 1 < v) v = d[i - w] + 1;
                if (x > 0 && d[i - w - 1] + 1 < v) v = d[i - w - 1] + 1;
                if (x + 1 < w && d[i - w + 1] + 1 < v) v = d[i - w + 1] + 1;
            }
            d[i] = (uint16_t)v;
        }
    }
    for (int y = h - 1; y >= 0; y--) {
        for (int x = w - 1; x >= 0; x--) {
            long i = (long)y * w + x;
            int v = d[i];
            if (v == 0) continue;
            if (x + 1 < w && d[i + 1] + 1 < v) v = d[i + 1] + 1;
            if (y + 1 < h) {
                if (d[i + w] + 1 < v) v = d[i + w] + 1;
                if (x > 0 && d[i + w - 1] + 1 < v) v = d[i + w - 1] + 1;
                if (x + 1 < w && d[i + w + 1] + 1 < v) v = d[i + w + 1] + 1;
            }
            d[i] = (uint16_t)(v > far ? far : v);
        }
    }
    for (long i = 0; i < n; i++) m[i] = grow ? d[i] <= r : d[i] > r;
    free(d);
}

/// How far the nearest cell of a set is from each cell along each of eight ways (east, west, south, north and the
/// four between, a pair of opposite ways after another), in cells; 60000 where there's none. `run`: eight planes.
static void runs_to(const uint8_t *set, int w, int h, uint16_t *run) {
    static const int dx[8] = {1, -1, 0, 0, 1, -1, 1, -1}, dy[8] = {0, 0, 1, -1, 1, -1, -1, 1};
    long n = (long)w * h;
    for (int k = 0; k < 8; k++) {
        uint16_t *r = run + (long)k * n;
        int x0 = dx[k] > 0 ? w - 1 : 0, y0 = dy[k] > 0 ? h - 1 : 0, stx = dx[k] > 0 ? -1 : 1, sty = dy[k] > 0 ? -1 : 1;
        for (int yy = 0; yy < h; yy++) {
            int y = y0 + sty * yy;
            for (int xx = 0; xx < w; xx++) {
                int x = x0 + stx * xx;
                long i = (long)y * w + x;
                int px = x + dx[k], py = y + dy[k];
                if (set[i]) r[i] = 0;
                else if (px < 0 || py < 0 || px >= w || py >= h) r[i] = 60000;
                else { uint16_t v = r[(long)py * w + px]; r[i] = v >= 60000 ? 60000 : (uint16_t)(v + 1); }
            }
        }
    }
}

/// How far each pixel is from the nearest one set in `set` (as squares grow: the chessboard distance), up to `far`.
static void distance_to(const uint8_t *set, int w, int h, int far, uint16_t *d) {
    long n = (long)w * h;
    for (long i = 0; i < n; i++) d[i] = set[i] ? 0 : (uint16_t)far;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            long i = (long)y * w + x;
            int v = d[i];
            if (v == 0) continue;
            if (x > 0 && d[i - 1] + 1 < v) v = d[i - 1] + 1;
            if (y > 0) {
                if (d[i - w] + 1 < v) v = d[i - w] + 1;
                if (x > 0 && d[i - w - 1] + 1 < v) v = d[i - w - 1] + 1;
                if (x + 1 < w && d[i - w + 1] + 1 < v) v = d[i - w + 1] + 1;
            }
            d[i] = (uint16_t)v;
        }
    }
    for (int y = h - 1; y >= 0; y--) {
        for (int x = w - 1; x >= 0; x--) {
            long i = (long)y * w + x;
            int v = d[i];
            if (v == 0) continue;
            if (x + 1 < w && d[i + 1] + 1 < v) v = d[i + 1] + 1;
            if (y + 1 < h) {
                if (d[i + w] + 1 < v) v = d[i + w] + 1;
                if (x > 0 && d[i + w - 1] + 1 < v) v = d[i + w - 1] + 1;
                if (x + 1 < w && d[i + w + 1] + 1 < v) v = d[i + w + 1] + 1;
            }
            d[i] = (uint16_t)(v > far ? far : v);
        }
    }
}

/// What's joined to the seed (4 ways) in `mask`, into `out`. Returns how many.
static long component(const uint8_t *mask, int w, int h, int sx, int sy, uint8_t *out) {
    long n = (long)w * h;
    memset(out, 0, (size_t)n);
    if (sx < 0 || sy < 0 || sx >= w || sy >= h || !mask[(long)sy * w + sx]) return 0;
    int *queue = (int *)malloc(sizeof(int) * (size_t)n);
    long head = 0, tail = 0;
    queue[tail++] = sy * w + sx;
    out[(long)sy * w + sx] = 1;
    while (head < tail) {
        int i = queue[head++];
        int x = i % w, y = i / w;
        if (x + 1 < w && mask[i + 1] && !out[i + 1]) { out[i + 1] = 1; queue[tail++] = i + 1; }
        if (x > 0 && mask[i - 1] && !out[i - 1]) { out[i - 1] = 1; queue[tail++] = i - 1; }
        if (y + 1 < h && mask[i + w] && !out[i + w]) { out[i + w] = 1; queue[tail++] = i + w; }
        if (y > 0 && mask[i - w] && !out[i - w]) { out[i - w] = 1; queue[tail++] = i - w; }
    }
    free(queue);
    return tail;
}

static int cmp_float(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

/// The value a fraction `q` of the way up the sorted values (sorts them).
static float quantile(float *v, long n, double q) {
    if (n <= 0) return 0;
    qsort(v, (size_t)n, sizeof(float), cmp_float);
    double at = q * (double)(n - 1);
    long i = (long)floor(at);
    if (i >= n - 1) return v[n - 1];
    double f = at - (double)i;
    return (float)(v[i] * (1 - f) + v[i + 1] * f);
}

/// Otsu's split of the values in two.
static float otsu(const float *v, long n) {
    float lo = v[0], hi = v[0];
    for (long i = 1; i < n; i++) { if (v[i] < lo) lo = v[i]; if (v[i] > hi) hi = v[i]; }
    if (hi - lo < 1e-6f) return lo;
    enum { BINS = 128 };
    double hist[BINS] = {0};
    for (long i = 0; i < n; i++) hist[clampi((int)((v[i] - lo) / (hi - lo) * BINS), 0, BINS - 1)] += 1;
    double total = (double)n, sum = 0;
    for (int i = 0; i < BINS; i++) sum += hist[i] * (i + 0.5);
    double w0 = 0, s0 = 0, best = -1;
    int cut = BINS / 2;
    for (int i = 1; i < BINS - 1; i++) {
        w0 += hist[i - 1]; s0 += hist[i - 1] * (i - 0.5);
        double w1 = total - w0;
        if (w0 < total * 1e-3 || w1 < total * 1e-3) continue;
        double m0 = s0 / w0, m1 = (sum - s0) / w1;
        double var = w0 * w1 * (m0 - m1) * (m0 - m1);
        if (var > best) { best = var; cut = i; }
    }
    return lo + (hi - lo) * (float)cut / BINS;
}

/// The mean of `v` over `mask` nearby (three box blurs of radius r), into `mean`; `den`: how much of the mask
/// was near (0...1).
static void masked_mean(const float *v, const uint8_t *mask, int w, int h, double r, float *mean, float *den, float *tmp) {
    long n = (long)w * h;
    for (long i = 0; i < n; i++) { mean[i] = mask[i] ? v[i] : 0; den[i] = mask[i] ? 1.0f : 0.0f; }
    blur(mean, tmp, w, h, r);
    blur(den, tmp, w, h, r);
    for (long i = 0; i < n; i++) mean[i] /= den[i] > 1e-6f ? den[i] : 1e-6f;
}

static inline float smoothstep(float a, float b, float x) {
    float t = clampf((x - a) / (b - a), 0, 1);
    return t * t * (3 - 2 * t);
}

// MARK: Finding the shadow (on a grid of cells)

typedef struct {
    int gw, gh, cell;
    uint8_t *shadow;     // gw * gh
    uint8_t *apart;      // gw * gh, or NULL: cells left out as a surface that runs on, where their edge with the shadow isn't the light's
    float d[3];          // the shadow's step in log RGB, sun less shade
    int painted;         // marked by hand (what was painted over), not found from a point
    int surface;         // found on one surface alone: `apart` is everything that isn't that surface
    int by_edge;         // and as a patch by its own edge, which says what is beside it in the sun
    uint8_t *deeper;     // gw * gh, or NULL: with that, cells `apart` that are shade too and are lifted with it, but say nothing for it
    int rough;           // its edge is only roughly where the cells put it (painted, or told apart by color)
} Found;

/// The shadow's own step in log RGB (sun less shade), from cells either side of a first guess's edge: the
/// commonest step between a cell inside and one straight across, outside. Pairs across the same surface agree on
/// it, and pairs across two things (a trunk and the leaves behind it) each say something else. With
/// `shadow_like` (a shadow looked for from a point), only steps a shadow could make are counted: every channel
/// darker, blue least (shade is lit by the sky); a rock against the sky is no shadow's edge however long it runs.
/// The two are `K` cells apart. With `among`, only cells in it are counted, on either side.
static int shadow_step(float *const c[3], const uint8_t *first, const uint8_t *among, int gw, int gh, int K, int shadow_like, float d[3]) {
    long n = (long)gw * gh;
    uint8_t *inner = bnew(n), *outer = bnew(n);
    memcpy(inner, first, (size_t)n);
    morph(inner, gw, gh, 2, 0);
    memcpy(outer, first, (size_t)n);
    morph(outer, gw, gh, 1, 1);
    for (long i = 0; i < n; i++) outer[i] = !outer[i];
    morph(outer, gw, gh, 2, 0);
    enum { MAX = 40000, B = 36, BINS = B * B * B };
    const float lo = -1.5f, width = 0.2f;
    float *deltas = (float *)malloc(sizeof(float) * 3 * MAX);
    long count = 0;
    const int dirs[4][2] = {{K, 0}, {-K, 0}, {0, K}, {0, -K}};
    for (int dir = 0; dir < 4 && count < MAX; dir++) {
        for (int y = 0; y < gh && count < MAX; y++) {
            int y2 = y + dirs[dir][1];
            if (y2 < 0 || y2 >= gh) continue;
            for (int x = 0; x < gw && count < MAX; x++) {
                int x2 = x + dirs[dir][0];
                if (x2 < 0 || x2 >= gw) continue;
                long a = (long)y * gw + x, b = (long)y2 * gw + x2;
                if (!inner[a] || !outer[b] || (among && (!among[a] || !among[b]))) continue;
                float e[3] = {c[0][b] - c[0][a], c[1][b] - c[1][a], c[2][b] - c[2][a]};
                if (shadow_like && (e[0] < 0.2f || e[1] < 0.2f || e[2] < 0.2f || e[0] < e[2] - 0.25f || e[0] + e[1] + e[2] < 1.5f)) continue;
                for (int ch = 0; ch < 3; ch++) deltas[count * 3 + ch] = e[ch];
                count++;
            }
        }
    }
    free(inner); free(outer);
    if (count < 20) { free(deltas); return 0; }
    // Where the steps crowd closest (counted in bins, each with those beside it).
    float *hist = fnew(BINS), *line = fnew(BINS);
    for (long i = 0; i < count; i++) {
        int b0 = clampi((int)((deltas[i * 3] - lo) / width), 0, B - 1), b1 = clampi((int)((deltas[i * 3 + 1] - lo) / width), 0, B - 1);
        int b2 = clampi((int)((deltas[i * 3 + 2] - lo) / width), 0, B - 1);
        hist[(b0 * B + b1) * B + b2] += 1;
    }
    static const int strides[3] = {B * B, B, 1};
    for (int axis = 0; axis < 3; axis++) {
        int st = strides[axis];
        memcpy(line, hist, sizeof(float) * BINS);
        for (int i = 0; i < BINS; i++) {
            int at = (i / st) % B;
            float v = line[i];
            if (at > 0) v += line[i - st];
            if (at < B - 1) v += line[i + st];
            hist[i] = v;
        }
    }
    int best = 0;
    for (int i = 1; i < BINS; i++) if (hist[i] > hist[best]) best = i;
    free(hist); free(line);
    d[0] = lo + ((float)(best / (B * B)) + 0.5f) * width;
    d[1] = lo + ((float)((best / B) % B) + 0.5f) * width;
    d[2] = lo + ((float)(best % B) + 0.5f) * width;
    // ...and the middle of the steps round there.
    for (int it = 0; it < 4; it++) {
        double len = sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        double reach = 0.2 * len < 0.3 ? 0.3 : 0.2 * len;
        double sum[3] = {0, 0, 0};
        long near = 0;
        for (long i = 0; i < count; i++) {
            double e0 = deltas[i * 3] - d[0], e1 = deltas[i * 3 + 1] - d[1], e2 = deltas[i * 3 + 2] - d[2];
            if (sqrt(e0 * e0 + e1 * e1 + e2 * e2) < reach) {
                sum[0] += deltas[i * 3]; sum[1] += deltas[i * 3 + 1]; sum[2] += deltas[i * 3 + 2];
                near++;
            }
        }
        if (near < 10) break;
        for (int ch = 0; ch < 3; ch++) d[ch] = (float)(sum[ch] / (double)near);
    }
    free(deltas);
    return 1;
}

/// Shade told from sun by color, for a picture too busy to tell them by how dark each cell is (a field of flowers,
/// a harbor: a white thing in shade is brighter than a dark one in sun): starting from a first guess, each cell
/// goes to the side whose colors it's more like, those around it having a say, and the sides' colors are counted
/// again; a few rounds settle it. From the third round the shadow's own step (found across the sides' edge) has a
/// say too: a cell in shade has its twin in the sun, the same color brighter by that step, and a cell in the sun
/// has its twin in the shade; so a dark thing in the sun (a tree trunk), whose brighter twin is nowhere, isn't
/// taken for shade. `side` holds the guess and then the answer (every cell in shade, joined to the seed or not).
static void split_by_color(float *const c[3], const uint8_t *black, int gw, int gh, uint8_t *side, float *score, float *tmp) {
    enum { B = 18, BINS = B * B * B };
    const float lo = -6.3f, width = 0.4f;
    long n = (long)gw * gh;
    int *bin = (int *)malloc(sizeof(int) * (size_t)n), *up = (int *)malloc(sizeof(int) * (size_t)n), *down = (int *)malloc(sizeof(int) * (size_t)n);
    for (long i = 0; i < n; i++) {
        int b0 = clampi((int)((c[0][i] - lo) / width), 0, B - 1), b1 = clampi((int)((c[1][i] - lo) / width), 0, B - 1);
        int b2 = clampi((int)((c[2][i] - lo) / width), 0, B - 1);
        bin[i] = (b0 * B + b1) * B + b2;
    }
    float *hist[2] = {fnew(BINS), fnew(BINS)}, *line = fnew(BINS);
    for (int round = 0; round < 8; round++) {
        double total[2] = {0, 0};
        for (int k = 0; k < 2; k++) memset(hist[k], 0, sizeof(float) * BINS);
        for (long i = 0; i < n; i++) {
            if (black[i]) continue;
            hist[side[i] != 0][bin[i]] += 1;
            total[side[i] != 0] += 1;
        }
        if (total[0] < 50 || total[1] < 50) break;
        // (Each count spread to the bins beside it: a color a little off one seen is as likely that side's.)
        for (int k = 0; k < 2; k++) {
            static const int strides[3] = {B * B, B, 1};
            for (int axis = 0; axis < 3; axis++) {
                int st = strides[axis];
                memcpy(line, hist[k], sizeof(float) * BINS);
                for (int i = 0; i < BINS; i++) {
                    int at = (i / st) % B;
                    float v = 2 * line[i];
                    if (at > 0) v += line[i - st];
                    if (at < B - 1) v += line[i + st];
                    hist[k][i] = v / 4;
                }
            }
        }
        float d[3];
        int twins = round >= 2 && shadow_step(c, side, NULL, gw, gh, 8, 1, d);
        TRACE("    round %d: in shade %.3f in sun %.3f of what isn't black%s\n", round, total[1] / (total[0] + total[1]), total[0] / (total[0] + total[1]), twins ? ", with twins" : "");
        if (twins) {
            for (long i = 0; i < n; i++) {
                int u[3], v[3];
                int outside = 0;
                for (int ch = 0; ch < 3; ch++) {
                    u[ch] = (int)floorf((c[ch][i] + d[ch] - lo) / width);
                    v[ch] = (int)floorf((c[ch][i] - d[ch] - lo) / width);
                    outside |= (u[ch] < 0 || u[ch] >= B) | ((v[ch] < 0 || v[ch] >= B) << 1);
                }
                up[i] = outside & 1 ? -1 : (u[0] * B + u[1]) * B + u[2];
                down[i] = outside & 2 ? -1 : (v[0] * B + v[1]) * B + v[2];
            }
        }
        for (long i = 0; i < n; i++) {
            if (black[i]) { score[i] = 0; continue; }
            double in = (hist[1][bin[i]] + 0.25) / total[1], out = (hist[0][bin[i]] + 0.25) / total[0];
            score[i] = clampf((float)log(in / out), -3, 3);
            if (twins) {
                double lit_twin = ((up[i] < 0 ? 0 : hist[0][up[i]]) + 0.25) / total[0];
                double shaded_twin = ((down[i] < 0 ? 0 : hist[1][down[i]]) + 0.25) / total[1];
                score[i] += clampf((float)log(lit_twin / shaded_twin), -3, 3);
            }
        }
        box(score, tmp, gw, gh, 2);
        box(score, tmp, gw, gh, 2);
        long changed = 0;
        for (long i = 0; i < n; i++) {
            uint8_t now = score[i] > 0;
            changed += now != side[i];
            side[i] = now;
        }
        if (round >= 3 && changed * 500 < n) break;
    }
    free(bin); free(up); free(down); free(hist[0]); free(hist[1]); free(line);
}

// MARK: What a found part's edge is like

enum { EDGE_UNKNOWN = 0, EDGE_LIGHT, EDGE_RUNS_ON, EDGE_OTHER };
enum { EDGE_REACH = 6, EDGE_SIDE = 2 * EDGE_REACH + 1 };

/// What lies just outside a found part at one cell of its edge, against what lies just inside: the same surface
/// brighter by the shadow's step (the light's own edge), the same surface about as it is inside (it runs on: no
/// edge at all), or something else. `outside`: the cells that count as outside; `in`: the inside's color there.
static int edge_kind(float *const c[3], const uint8_t *black, const uint8_t *outside, const uint8_t *part, int gw, int gh, int x, int y,
                     const float d[3], float in[3]) {
    float vin[3][EDGE_SIDE * EDGE_SIDE], vout[3][EDGE_SIDE * EDGE_SIDE];
    int ni = 0, no = 0;
    for (int v = y - EDGE_REACH; v <= y + EDGE_REACH; v++) {
        for (int u = x - EDGE_REACH; u <= x + EDGE_REACH; u++) {
            if (u < 0 || v < 0 || u >= gw || v >= gh) continue;
            long q = (long)v * gw + u;
            if (black[q]) continue;
            if (part[q]) {
                if (abs(u - x) > 3 || abs(v - y) > 3) continue;
                for (int ch = 0; ch < 3; ch++) vin[ch][ni] = c[ch][q];
                ni++;
            } else if (outside[q]) {
                for (int ch = 0; ch < 3; ch++) vout[ch][no] = c[ch][q];
                no++;
            }
        }
    }
    if (ni < 4 || no < 12) return EDGE_UNKNOWN;
    double e[3], dd = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
    for (int ch = 0; ch < 3; ch++) { in[ch] = quantile(vin[ch], ni, 0.5); e[ch] = quantile(vout[ch], no, 0.5) - in[ch]; }
    double t = (e[0] * d[0] + e[1] * d[1] + e[2] * d[2]) / dd;
    double r0 = e[0] - t * d[0], r1 = e[1] - t * d[1], r2 = e[2] - t * d[2];
    double rho = sqrt(r0 * r0 + r1 * r1 + r2 * r2);
    if (t > 0.6 && t < 1.5 && rho < 0.4) return EDGE_LIGHT;
    if (t < 0.3 && rho < 0.35) return EDGE_RUNS_ON;
    return EDGE_OTHER;
}

/// How unlike two colors (log RGB) are as surfaces: by their hue, and by `level` (what's made of how much brighter
/// one is, which the light changes across a single surface).
static inline double unlike(const float a[3], const float b[3], double level) {
    double rg = (a[0] - a[1]) - (b[0] - b[1]), bg = (a[2] - a[1]) - (b[2] - b[1]);
    return sqrt(rg * rg + bg * bg + level * level);
}

/// How far two neighboring cells of one surface differ at most, in log RGB: an edge between two surfaces, spread over
/// three cells by the cells' own blur, is more.
#define SAME_SURFACE 0.2

/// Leaves out of a shadow found by its darkness a surface that only runs on out of it. Where the found part's edge
/// has no step across it (the same surface outside, a little brighter: a wall in its own shade, lighter toward the
/// top), that's no shadow's edge; and if the surface there isn't the clicked one, the shadow's own edge must lie
/// somewhere inside: where that surface ends (the wall's foot). So from those cells of the edge the surface is
/// followed inward, cell to cell while it changes little, and not into what's more the clicked surface's color
/// than its own (the things lying on the ground stay with the ground); then it's parted from the rest. Sets
/// `differs` if anything was left out. Returns the cells left out whose edge with what stays isn't the light's
/// (or NULL): there's nothing of the shadow to be learned there.
static uint8_t *leave_what_runs_on(float *const c[3], const uint8_t *black, const uint8_t *region, uint8_t *final, int gw, int gh,
                                   int sx, int sy, const float d[3], int *differs) {
    enum { MAX_TIES = 256 };
    long n = (long)gw * gh;
    uint8_t *tie = bnew(n), *outside = bnew(n), *apart = NULL;
    float *tie_color = fnew(3 * n);
    float sc[3] = {c[0][(long)sy * gw + sx], c[1][(long)sy * gw + sx], c[2][(long)sy * gw + sx]};
    {
        float v[3][25];
        int m = 0;
        for (int y = sy - 2; y <= sy + 2; y++) {
            for (int x = sx - 2; x <= sx + 2; x++) {
                if (x < 0 || y < 0 || x >= gw || y >= gh || !final[(long)y * gw + x] || black[(long)y * gw + x]) continue;
                for (int ch = 0; ch < 3; ch++) v[ch][m] = c[ch][(long)y * gw + x];
                m++;
            }
        }
        if (m > 0) for (int ch = 0; ch < 3; ch++) sc[ch] = quantile(v[ch], m, 0.5);
    }
    for (long i = 0; i < n; i++) outside[i] = !region[i];
    long tied = 0, own = 0, light = 0, other = 0;
    for (int y = 0; y < gh; y++) {
        for (int x = 0; x < gw; x++) {
            long i = (long)y * gw + x;
            if (!final[i]) continue;
            if (!((x + 1 < gw && !region[i + 1]) || (x > 0 && !region[i - 1]) || (y + 1 < gh && !region[i + gw]) || (y > 0 && !region[i - gw]))) continue;
            float in[3];
            int kind = edge_kind(c, black, outside, final, gw, gh, x, y, d, in);
            light += kind == EDGE_LIGHT; other += kind == EDGE_OTHER;
            if (kind != EDGE_RUNS_ON) continue;
            // (The clicked surface itself running on is another matter, a shadow that fades out: its edge is
            // judged as it always was.)
            if (unlike(in, sc, 0) < 0.2) { own++; continue; }
            tie[i] = 1;
            for (int ch = 0; ch < 3; ch++) tie_color[3 * i + ch] = in[ch];
            tied++;
        }
    }
    (void)own;                                                          // (only the lab's trace says it)
    TRACE("  by darkness: %ld cells of the edge run on without a step (and %ld more, of the clicked surface); %ld are the light's, %ld something else's\n", tied, own, light, other);
    // (Only where that's a fair part of the edge, and the light's own is there too: half as much of it running on
    // as is the light's, and as is anything else's. A found part edged mostly by other things is one of them, and
    // leaving the evidence against it aside would make a shadow of it.)
    if (tied >= 40 && light >= 30 && tied * 2 >= other && tied * 2 >= light) {
        float (*samples)[3] = malloc(sizeof(float[3]) * MAX_TIES);
        long step = tied / MAX_TIES + 1, seen = 0, like_click = 0, went = 0, kept_click = 0;
        int ns = 0;
        for (long i = 0; i < n && ns < MAX_TIES; i++) {
            if (!tie[i] || seen++ % step != 0) continue;
            for (int ch = 0; ch < 3; ch++) samples[ns][ch] = tie_color[3 * i + ch];
            ns++;
        }
        // The cells more the clicked surface's color than that of what runs on.
        uint8_t *clicked = bnew(n), *gone = bnew(n), *kept = bnew(n), *part = bnew(n);
        for (long i = 0; i < n; i++) {
            if (!final[i] || black[i]) continue;
            double above = ((c[0][i] + c[1][i] + c[2][i]) - (sc[0] + sc[1] + sc[2])) / 3;
            // (A thing much darker than the clicked surface says little by its color.)
            if (above < -0.6) continue;
            float here[3] = {c[0][i], c[1][i], c[2][i]};
            double ds = unlike(here, sc, 0.3 * above), dt = 1e9;
            for (int k = 0; k < ns; k++) {
                // (Further in, the surface that runs on is darker than where it leaves: only brighter counts against.)
                double up = ((c[0][i] + c[1][i] + c[2][i]) - (samples[k][0] + samples[k][1] + samples[k][2])) / 3;
                double v = unlike(here, samples[k], up > 0 ? 0.3 * up : 0);
                if (v < dt) dt = v;
            }
            if (ds < dt) { clicked[i] = 1; like_click++; }
        }
        free(samples);
        // (And what the click is joined to, cell to cell while it changes little and keeps the click's hue: the
        // ground is twice as dark by the wall as in the open, and one surface all the way.)
        int *queue = (int *)malloc(sizeof(int) * (size_t)n);
        long head = 0, tail = 0;
        for (int y = sy - 2; y <= sy + 2; y++) {
            for (int x = sx - 2; x <= sx + 2; x++) {
                long i = (long)y * gw + x;
                if (x < 0 || y < 0 || x >= gw || y >= gh) continue;
                like_click += final[i] && !clicked[i];
                clicked[i] = 1;
                if (final[i] && !black[i]) queue[tail++] = (int)i;
            }
        }
        while (head < tail) {
            int i = queue[head++], x = i % gw, y = i / gw;
            int nb[4], k = 0;
            if (x + 1 < gw) nb[k++] = i + 1;
            if (x > 0) nb[k++] = i - 1;
            if (y + 1 < gh) nb[k++] = i + gw;
            if (y > 0) nb[k++] = i - gw;
            for (int j = 0; j < k; j++) {
                int q = nb[j];
                if (!final[q] || black[q] || tie[q] || kept[q]) continue;
                double e0 = c[0][q] - c[0][i], e1 = c[1][q] - c[1][i], e2 = c[2][q] - c[2][i];
                if (sqrt(e0 * e0 + e1 * e1 + e2 * e2) >= SAME_SURFACE) continue;
                float here[3] = {c[0][q], c[1][q], c[2][q]};
                if (unlike(here, sc, 0) >= 0.15) continue;
                kept[q] = 1;                                            // (seen)
                like_click += !clicked[q];
                clicked[q] = 1;
                queue[tail++] = q;
            }
        }
        memset(kept, 0, (size_t)n);
        // What runs on, followed inward.
        head = tail = 0;
        for (long i = 0; i < n; i++) if (tie[i] && !clicked[i]) { gone[i] = 1; queue[tail++] = (int)i; }
        while (head < tail) {
            int i = queue[head++], x = i % gw, y = i / gw;
            int nb[4], k = 0;
            if (x + 1 < gw) nb[k++] = i + 1;
            if (x > 0) nb[k++] = i - 1;
            if (y + 1 < gh) nb[k++] = i + gw;
            if (y > 0) nb[k++] = i - gw;
            for (int j = 0; j < k; j++) {
                int q = nb[j];
                if (!final[q] || gone[q] || clicked[q] || black[q]) continue;
                double e0 = c[0][q] - c[0][i], e1 = c[1][q] - c[1][i], e2 = c[2][q] - c[2][i];
                if (sqrt(e0 * e0 + e1 * e1 + e2 * e2) >= SAME_SURFACE) continue;
                gone[q] = 1;
                queue[tail++] = q;
            }
        }
        free(queue);
        // Where that surface ends is then the cheapest line to part it from the rest: a cell it was followed into
        // costs something to keep, and a cell of the edge that runs on costs more; a cell more the clicked
        // surface's costs as much to leave out, and the click's surroundings can't be; and parting two neighbors
        // costs more the more alike they are. (So what the following missed of a wall, a darker patch at its foot,
        // goes with the wall, and a thing standing before it doesn't.)
        {
            float *zero = fnew(n), *one = fnew(n), *right = fnew(n), *down = fnew(n);
            uint8_t *labels = bnew(n);
            for (long i = 0; i < n; i++) {
                if (!final[i]) continue;
                if (gone[i]) zero[i] = tie[i] ? 1.0f : 0.5f;
                else if (clicked[i]) one[i] = 1.0f;
            }
            for (int y = sy - 2; y <= sy + 2; y++)
                for (int x = sx - 2; x <= sx + 2; x++)
                    if (x >= 0 && y >= 0 && x < gw && y < gh && final[(long)y * gw + x]) { one[(long)y * gw + x] = 1e6f; zero[(long)y * gw + x] = 0; }
            for (int y = 0; y < gh; y++) {
                for (int x = 0; x < gw; x++) {
                    long i = (long)y * gw + x;
                    if (!final[i]) continue;
                    for (int dir = 0; dir < 2; dir++) {
                        if (dir == 0 ? x + 1 >= gw : y + 1 >= gh) continue;
                        long q = dir == 0 ? i + 1 : i + gw;
                        if (!final[q]) continue;
                        // (Black cells say nothing of a surface: they part from anything for little.)
                        double e0 = c[0][q] - c[0][i], e1 = c[1][q] - c[1][i], e2 = c[2][q] - c[2][i];
                        double far = sqrt(e0 * e0 + e1 * e1 + e2 * e2) / 0.35;
                        float cost = (black[i] || black[q]) ? 0.3f : (float)(0.05 + 3.0 * exp(-far * far));
                        if (dir == 0) right[i] = cost; else down[i] = cost;
                    }
                }
            }
            if (iv_grid_cut(gw, gh, final, zero, one, right, down, labels)) {
                // (What goes is what that parts off and is joined to an edge that runs on.)
                int *q2 = (int *)malloc(sizeof(int) * (size_t)n);
                long h2 = 0, t2 = 0;
                memset(gone, 0, (size_t)n);
                for (long i = 0; i < n; i++) if (final[i] && labels[i] && tie[i]) { gone[i] = 1; q2[t2++] = (int)i; }
                while (h2 < t2) {
                    int i = q2[h2++], x = i % gw, y = i / gw;
                    if (x + 1 < gw && final[i + 1] && labels[i + 1] && !gone[i + 1]) { gone[i + 1] = 1; q2[t2++] = i + 1; }
                    if (x > 0 && final[i - 1] && labels[i - 1] && !gone[i - 1]) { gone[i - 1] = 1; q2[t2++] = i - 1; }
                    if (y + 1 < gh && final[i + gw] && labels[i + gw] && !gone[i + gw]) { gone[i + gw] = 1; q2[t2++] = i + gw; }
                    if (y > 0 && final[i - gw] && labels[i - gw] && !gone[i - gw]) { gone[i - gw] = 1; q2[t2++] = i - gw; }
                }
                free(q2);
            } else {
                memset(gone, 0, (size_t)n);
            }
            free(zero); free(one); free(right); free(down); free(labels);
        }
        for (long i = 0; i < n; i++) {
            kept[i] = final[i] && !gone[i];
            went += gone[i];
        }
        if (went > 0 && component(kept, gw, gh, sx, sy, part) > 0) {
            for (long i = 0; i < n; i++) kept_click += part[i] && clicked[i];
            // (Unless most of the clicked surface would go along: then this isn't a wall behind a shadow.)
            if (kept_click * 2 >= like_click) {
                memcpy(final, part, (size_t)n);
                *differs = 1;
                // Where what's left out meets what stays: the light's edge after all (a dark thing in the sun
                // beside the shadow), or the end of a surface, of which nothing's to be learned.
                apart = bnew(n);
                for (int y = 0; y < gh; y++) {
                    for (int x = 0; x < gw; x++) {
                        long i = (long)y * gw + x;
                        if (!final[i]) continue;
                        if (!((x + 1 < gw && gone[i + 1]) || (x > 0 && gone[i - 1]) || (y + 1 < gh && gone[i + gw]) || (y > 0 && gone[i - gw]))) continue;
                        float in[3];
                        if (edge_kind(c, black, gone, final, gw, gh, x, y, d, in) == EDGE_LIGHT) continue;
                        if (x + 1 < gw && gone[i + 1]) apart[i + 1] = 1;
                        if (x > 0 && gone[i - 1]) apart[i - 1] = 1;
                        if (y + 1 < gh && gone[i + gw]) apart[i + gw] = 1;
                        if (y > 0 && gone[i - gw]) apart[i - gw] = 1;
                    }
                }
            }
        }
        TRACE("  by darkness: %ld cells run on with them, %ld of %ld of the clicked surface's stay: %s\n", went, kept_click, like_click,
              apart ? "left out" : "left as found");
#ifdef IV_SHADOW_LAB
        if (getenv("IV_SHADOW_DUMP")) {
            char name[1024];
            snprintf(name, sizeof(name), "%s-runs-on.pgm", getenv("IV_SHADOW_DUMP"));
            FILE *f = fopen(name, "wb");
            if (f) {
                fprintf(f, "P5\n%d %d\n255\n", gw, gh);
                for (long i = 0; i < n; i++) fputc(tie[i] ? 255 : (apart && apart[i]) ? 40 : gone[i] ? 80 : final[i] ? (clicked[i] ? 180 : 130) : 0, f);
                fclose(f);
            }
        }
#endif
        free(clicked); free(gone); free(kept); free(part);
    }
    free(tie); free(outside); free(tie_color);
    return apart;
}

// MARK: A shadow on one thing

/// The surface the click is on: what's joined to it with its hue, or with the hue that has in the sun (redder and
/// less blue: the sky is what lights the shade), over the levels a shadow could span. Returns how many cells.
static long clicked_surface(float *const c[3], const float *lum, const uint8_t *black, int gw, int gh, int sx, int sy, float level,
                            const float hue[2], uint8_t *surface, int *queue) {
    const float to_rg = 0.12f, to_bg = -0.45f, off = 0.18f;
    memset(surface, 0, (size_t)((long)gw * gh));
    long head = 0, tail = 0;
    for (int y = sy - 2; y <= sy + 2; y++) {
        for (int x = sx - 2; x <= sx + 2; x++) {
            long i = (long)y * gw + x;
            if (x < 0 || y < 0 || x >= gw || y >= gh || black[i]) continue;
            surface[i] = 1;
            queue[tail++] = (int)i;
        }
    }
    while (head < tail) {
        int i = queue[head++], x = i % gw, y = i / gw;
        int nb[4], k = 0;
        if (x + 1 < gw) nb[k++] = i + 1;
        if (x > 0) nb[k++] = i - 1;
        if (y + 1 < gh) nb[k++] = i + gw;
        if (y > 0) nb[k++] = i - gw;
        for (int j = 0; j < k; j++) {
            int q = nb[j];
            if (surface[q] || black[q]) continue;
            float up = lum[q] - level;
            if (up < -1.6f || up > 3.0f) continue;
            float rg = c[0][q] - c[1][q] - hue[0], bg = c[2][q] - c[1][q] - hue[1];
            float t = clampf((rg * to_rg + bg * to_bg) / (to_rg * to_rg + to_bg * to_bg), 0, 1);
            float e0 = rg - t * to_rg, e1 = bg - t * to_bg;
            if (e0 * e0 + e1 * e1 > off * off) continue;
            surface[q] = 1;
            queue[tail++] = q;
        }
    }
    return tail;
}

/// How steep the outline of `part` is where it crosses the surface: the mean step in level from a cell inside it to
/// one three cells on, outside. `edge`: how much of it does.
static float outline_step(const float *lum, const uint8_t *surface, const uint8_t *part, int gw, int gh, long *edge) {
    double sum = 0;
    *edge = 0;
    for (int y = 2; y < gh - 2; y++) {
        for (int x = 2; x < gw - 2; x++) {
            long i = (long)y * gw + x;
            if (!part[i]) continue;
            const long to[4] = {1, -1, gw, -gw};
            for (int j = 0; j < 4; j++) {
                long o = i + to[j], far = o + to[j], in = i - to[j];
                if (part[o] || !surface[o] || !surface[far] || !surface[in]) continue;
                sum += lum[far] - lum[in];
                (*edge)++;
            }
        }
    }
    return *edge > 0 ? (float)(sum / (double)*edge) : 0;
}

/// The part of the surface joined to (sx, sy) that's in the shadow, into `part`; returns how many cells, 0 for none.
/// The shadow is what's below some level, and the level is the one whose outline is the steepest: raised from the
/// click's, it goes from the shade's own unevenness to the light's edge, and past that to the sunlit side's. A shade
/// can have a darker part with an edge of its own (a sleeve turned from the light), so of outlines nearly as steep
/// it's the highest one's.
static long under_steepest(const float *lum, const uint8_t *surface, int gw, int gh, int sx, int sy, float level, uint8_t *mask, uint8_t *part) {
    enum { STEPS = 56, LEAST = 60, EDGE = 40 };
    long n = (long)gw * gh;
    float steeps[STEPS] = {0}, steepest = 0;
    for (int step = 0; step < STEPS; step++) {
        float under = level + 0.2f + 0.05f * (float)step;
        for (long i = 0; i < n; i++) mask[i] = surface[i] && lum[i] < under;
        long edge = 0;
        if (component(mask, gw, gh, sx, sy, part) < LEAST) continue;
        float steep = outline_step(lum, surface, part, gw, gh, &edge);
        if (edge < EDGE) continue;
        steeps[step] = steep;
        if (steep > steepest) steepest = steep;
    }
    // (A cloud's outline, or a rounded thing's shaded side, isn't as steep as a shadow's edge.)
    if (steepest < 0.55f) return 0;
    int chosen = 0;
    for (int step = 0; step < STEPS; step++) {
        int peak = steeps[step] >= 0.8f * steepest && steeps[step] >= 0.55f;
        for (int k = step - 3; k <= step + 3 && peak; k++) if (k >= 0 && k < STEPS && steeps[k] > steeps[step]) peak = 0;
        if (peak) chosen = step;
    }
    // (And of levels about as good as that one, the highest: a shadow's lighter parts are in it too.)
    float good = 0.95f * steeps[chosen];
    while (chosen + 1 < STEPS && steeps[chosen + 1] >= good) chosen++;
    float at = level + 0.2f + 0.05f * (float)chosen;
    for (long i = 0; i < n; i++) mask[i] = surface[i] && lum[i] < at;
    long held = component(mask, gw, gh, sx, sy, part);
    TRACE("  on its surface: the steepest outline's step %.2f; %ld cells under %.2f, a step of %.2f\n", steepest, held, at, steeps[chosen]);
    return held;
}

/// Cloth turns away from the light at its edge, and is far darker there than `clicked_surface` follows it: what's
/// joined to the shadow, of the shade's own hue and up to thirteen times darker, is taken in, six cells of it at
/// most (left out, it was a black rim along a sleeve that had come out sunlit). A fold darkens by degrees; where it
/// drops by more than a factor of three within two cells it's another thing's edge, a black strap's of the shade's hue.
static void into_folds(float *const c[3], const float *lum, const uint8_t *black, int gw, int gh, const float hue[2], float level,
                       uint8_t *part, uint8_t *surface, int *queue) {
    long n = (long)gw * gh, head = 0, tail = 0;
    for (long i = 0; i < n; i++) if (part[i]) queue[tail++] = (int)i;
    for (int ring = 0; ring < 6; ring++) {
        long end = tail;
        while (head < end) {
            int i = queue[head++], x = i % gw, y = i / gw;
            const int nb[4] = {x + 1 < gw ? i + 1 : -1, x > 0 ? i - 1 : -1, y + 1 < gh ? i + gw : -1, y > 0 ? i - gw : -1};
            for (int j = 0; j < 4; j++) {
                int q = nb[j];
                if (q < 0 || part[q] || surface[q] || black[q] || lum[q] > level - 0.7f || lum[q] < level - 2.6f) continue;
                float rg = c[0][q] - c[1][q] - hue[0], bg = c[2][q] - c[1][q] - hue[1];
                if (rg * rg + bg * bg > 0.16f * 0.16f) continue;
                int qx = q % gw, qy = q / gw, steep = 0;
                for (int ny = qy - 2; ny <= qy + 2 && !steep; ny++) {
                    for (int nx = qx - 2; nx <= qx + 2 && !steep; nx++) {
                        if (nx < 0 || ny < 0 || nx >= gw || ny >= gh) continue;
                        long o = (long)ny * gw + nx;
                        steep = part[o] && lum[o] - lum[q] > 1.1f;
                    }
                }
                if (steep) continue;
                part[q] = surface[q] = 1;
                queue[tail++] = q;
            }
        }
    }
}

/// The shadow at the seed on the surface that was clicked, and on that alone: an arm's shadow on a shirt, a branch's
/// on a wall, in a picture whose dark hair, dark clothes and trees say more of what's dark in it than the shadow
/// does. See `clicked_surface` and `under_steepest`.
/// `d`: the step across its edge, by cells of the surface. `apart`: every cell that's no part of the surface; its
/// edge with the shadow says nothing of the light. NULL when there's none.
static uint8_t *shade_on_surface(float *const c[3], const float *lum, const uint8_t *black, int gw, int gh, int sx, int sy, float d[3], uint8_t **apart) {
    long n = (long)gw * gh;
    uint8_t *surface = bnew(n), *mask = bnew(n), *part = bnew(n), *found = NULL;
    int *queue = (int *)malloc(sizeof(int) * (size_t)n);
    float *v = (float *)malloc(sizeof(float) * (size_t)n);
    long held = 0;
    float clicked = 0;
    // (Where it was clicked; and if that comes to nothing, four cells to each side: a click on a strand of hair over
    // the shadow, a seam or a button has the color of that.)
    static const int aside[9][2] = {{0, 0}, {4, 0}, {-4, 0}, {0, 4}, {0, -4}, {4, 4}, {-4, -4}, {4, -4}, {-4, 4}};
    for (int turn = 0; turn < 9 && !found; turn++) {
        int x0 = sx + aside[turn][0], y0 = sy + aside[turn][1];
        if (x0 < 0 || y0 < 0 || x0 >= gw || y0 >= gh || black[(long)y0 * gw + x0]) continue;
        float at_click[3], around[25];
        for (int ch = 0; ch < 3; ch++) {
            int na = 0;
            for (int y = y0 - 2; y <= y0 + 2; y++)
                for (int x = x0 - 2; x <= x0 + 2; x++)
                    if (x >= 0 && y >= 0 && x < gw && y < gh) around[na++] = c[ch][(long)y * gw + x];
            at_click[ch] = quantile(around, na, 0.5);
        }
        float level = (at_click[0] + at_click[1] + at_click[2]) / 3, hue[2] = {at_click[0] - at_click[1], at_click[2] - at_click[1]};
        // (Not from the sun into a shadow beside it, or the other way: what's a little to the side is to be as dark.)
        if (turn == 0) clicked = level;
        else if (fabsf(level - clicked) > 0.35f) continue;
        long cells = clicked_surface(c, lum, black, gw, gh, x0, y0, level, hue, surface, queue);
        held = under_steepest(lum, surface, gw, gh, x0, y0, level, mask, part);
        if (held == 0) continue;
        // Again by the hue of what that found, from the nearest of it that has it, so that where in the shadow the
        // click fell, on a fold or the bluer end of the shade, makes little difference.
        for (int k = 0; k < 2; k++) {
            long m = 0;
            for (long i = 0; i < n; i++) if (part[i]) v[m++] = c[k ? 2 : 0][i] - c[1][i];
            hue[k] = quantile(v, m, 0.5);
        }
        long nearest = -1, best = 0;
        for (long i = 0; i < n; i++) {
            if (!part[i]) continue;
            float rg = c[0][i] - c[1][i] - hue[0], bg = c[2][i] - c[1][i] - hue[1];
            if (rg * rg + bg * bg > 0.08f * 0.08f) continue;
            long dx = i % gw - x0, dy = i / gw - y0, far = dx * dx + dy * dy;
            if (nearest < 0 || far < best) { nearest = i; best = far; }
        }
        if (nearest >= 0) {
            x0 = (int)(nearest % gw); y0 = (int)(nearest / gw);
            level = lum[nearest];
            cells = clicked_surface(c, lum, black, gw, gh, x0, y0, level, hue, surface, queue);
            held = under_steepest(lum, surface, gw, gh, x0, y0, level, mask, part);
        }
        TRACE("  on its surface: %ld of %ld cells are the clicked surface\n", cells, n);
        (void)cells;
        // (Not for more than a quarter of the picture: that's no one thing's shadow. Its step: by cells twelve apart
        // where it's narrow or lies aslant, and eight are too few to get across.)
        if (held > 0 && held * 4 <= n && (shadow_step(c, part, surface, gw, gh, 8, 1, d) || shadow_step(c, part, surface, gw, gh, 12, 1, d))) {
            TRACE("  on its surface: step %.2f %.2f %.2f\n", d[0], d[1], d[2]);
            into_folds(c, lum, black, gw, gh, hue, level, part, surface, queue);
            found = bnew(n);
            memcpy(found, part, (size_t)n);
            *apart = bnew(n);
            for (long i = 0; i < n; i++) (*apart)[i] = !surface[i];
        }
    }
    if (!found) TRACE("  on its surface: none\n");
#ifdef IV_SHADOW_LAB
    if (getenv("IV_SHADOW_DUMP")) {
        char name[1024];
        snprintf(name, sizeof(name), "%s-surface.pgm", getenv("IV_SHADOW_DUMP"));
        FILE *f = fopen(name, "wb");
        if (f) {
            fprintf(f, "P5\n%d %d\n255\n", gw, gh);
            for (long i = 0; i < n; i++) fputc(held > 0 && part[i] ? 255 : surface[i] ? 110 : 0, f);
            fclose(f);
        }
    }
#endif
    free(surface); free(mask); free(part); free(queue); free(v);
    return found;
}

// MARK: A shadow by its edge

/// The picture in patches: what's joined without a step in color or level over `tau`, two cells apart, and the
/// steps between shared out from there, the shallowest first. A rounded arm is one patch from its bright side to its
/// dark one however much its level changes, and the edge of a shadow across it parts it in two, where no one level
/// would. `grain`: how many cells the steps are taken over, each way. `label`: each cell's patch, from 1. Returns how many there are.
static int patches_of(float *const c[3], const uint8_t *black, int gw, int gh, float tau, int grain, int32_t *label) {
    enum { LEVELS = 512, LEAST = 6 };
    long n = (long)gw * gh;
    float *g = fnew(n);
    static const int along[4][2] = {{1, 0}, {0, 1}, {1, 1}, {1, -1}};
    for (int y = 0; y < gh; y++) {
        for (int x = 0; x < gw; x++) {
            long i = (long)y * gw + x;
            for (int k = 0; k < 4; k++) {
                int dx = along[k][0] * grain, dy = along[k][1] * grain;
                long a = (long)clampi(y + dy, 0, gh - 1) * gw + clampi(x + dx, 0, gw - 1), b = (long)clampi(y - dy, 0, gh - 1) * gw + clampi(x - dx, 0, gw - 1);
                float e[3] = {c[0][a] - c[0][b], c[1][a] - c[1][b], c[2][a] - c[2][b]}, mean = (e[0] + e[1] + e[2]) / 3;
                // (Hue counts twice what level does; not that of what's all but black.)
                float hue = black[a] || black[b] ? 0 : (e[0] - mean) * (e[0] - mean) + (e[1] - mean) * (e[1] - mean) + (e[2] - mean) * (e[2] - mean);
                float step = sqrtf(mean * mean + 4 * hue) / (dx != 0 && dy != 0 ? 1.2f : 1);
                if (step > g[i]) g[i] = step;
            }
        }
    }
    int *queue = (int *)malloc(sizeof(int) * (size_t)n), *next = (int *)malloc(sizeof(int) * (size_t)n), *first = (int *)malloc(sizeof(int) * LEVELS);
    memset(label, 0, sizeof(int32_t) * (size_t)n);
    int count = 0;
    for (long s = 0; s < n; s++) {
        if (label[s] || g[s] >= tau) continue;
        long head = 0, tail = 0;
        label[s] = ++count;
        queue[tail++] = (int)s;
        while (head < tail) {
            int i = queue[head++], x = i % gw, y = i / gw;
            const int nb[4] = {x + 1 < gw ? i + 1 : -1, x > 0 ? i - 1 : -1, y + 1 < gh ? i + gw : -1, y > 0 ? i - gw : -1};
            for (int j = 0; j < 4; j++) {
                if (nb[j] < 0 || label[nb[j]] || g[nb[j]] >= tau) continue;
                label[nb[j]] = count;
                queue[tail++] = nb[j];
            }
        }
        if (tail < LEAST) {
            for (long k = 0; k < tail; k++) { label[queue[k]] = 0; g[queue[k]] = tau; }
            count--;
        }
    }
    for (int k = 0; k < LEVELS; k++) first[k] = -1;
    for (long i = 0; i < n; i++) if (label[i]) { next[i] = first[0]; first[0] = (int)i; }
    for (int at = 0; at < LEVELS;) {
        int i = first[at];
        if (i < 0) { at++; continue; }
        first[at] = next[i];
        int x = i % gw, y = i / gw;
        const int nb[4] = {x + 1 < gw ? i + 1 : -1, x > 0 ? i - 1 : -1, y + 1 < gh ? i + gw : -1, y > 0 ? i - gw : -1};
        for (int j = 0; j < 4; j++) {
            int q = nb[j];
            if (q < 0 || label[q]) continue;
            label[q] = label[i];
            int to = clampi((int)(g[q] * 128), at, LEVELS - 1);
            next[q] = first[to];
            first[to] = q;
        }
    }
    free(g); free(queue); free(next); free(first);
    return count;
}

/// The shade the clicked patch is a part of: the patches joined to it that are about its hue and as dark, 1 for those
/// of `count` in `in`. A shadow across a face falls on a cheek, a beard and a chin, with a step in color between each
/// and the next, and only one of them may have its sunlit side beside it. (A watch in the shade of the arm it's on is
/// as dark, and nothing like it in hue.)
static void join_alike(float *const c[3], const uint8_t *black, const int32_t *label, int count, int patch, int gw, int gh, uint8_t *in) {
    enum { SHARED = 4 };
    long n = (long)gw * gh, most = 0;
    long *size = (long *)calloc((size_t)count + 1, sizeof(long)), *shared = (long *)calloc((size_t)count + 1, sizeof(long)), *first = (long *)calloc((size_t)count + 2, sizeof(long));
    float (*mid)[3] = calloc((size_t)count + 1, sizeof(*mid)), *v = fnew(n);
    int *cells = (int *)malloc(sizeof(int) * (size_t)n);
    uint8_t *dark = bnew(count + 1);
    for (long i = 0; i < n; i++) size[label[i]]++;
    for (int q = 0; q <= count; q++) first[q + 1] = first[q] + size[q];
    memset(size, 0, sizeof(long) * ((size_t)count + 1));
    for (long i = 0; i < n; i++) cells[first[label[i]] + size[label[i]]++] = (int)i;
    for (int q = 1; q <= count; q++) {
        long blacks = 0;
        for (int ch = 0; ch < 3 && size[q] > 0; ch++) {
            for (long k = 0; k < size[q]; k++) v[k] = c[ch][cells[first[q] + k]];
            mid[q][ch] = quantile(v, size[q], 0.5);
        }
        for (long k = 0; k < size[q]; k++) blacks += black[cells[first[q] + k]];
        dark[q] = blacks * 2 > size[q];
    }
    in[patch] = 1;
    most = size[patch] * 4 > n / 16 ? size[patch] * 4 : n / 16;      // (not a whole wall behind it)
    long all = size[patch];
    for (int more = 1; more;) {
        more = 0;
        memset(shared, 0, sizeof(long) * ((size_t)count + 1));
        for (int y = 0; y < gh; y++) {
            for (int x = 0; x < gw; x++) {
                long i = (long)y * gw + x;
                if (x + 1 < gw && in[label[i]] != in[label[i + 1]]) shared[in[label[i]] ? label[i + 1] : label[i]]++;
                if (y + 1 < gh && in[label[i]] != in[label[i + gw]]) shared[in[label[i]] ? label[i + gw] : label[i]]++;
            }
        }
        for (int q = 1; q <= count; q++) {
            if (in[q] || dark[q] || shared[q] < SHARED || all + size[q] > most) continue;
            float e[3] = {mid[q][0] - mid[patch][0], mid[q][1] - mid[patch][1], mid[q][2] - mid[patch][2]};
            float up = (e[0] + e[1] + e[2]) / 3, rg = e[0] - e[1], bg = e[2] - e[1];
            if (up > 0.35f || up < -0.6f || rg * rg + bg * bg > 0.4f * 0.4f) continue;
            TRACE("    joined by patch %d of %ld cells, %+.2f in level, %.2f off in hue\n", q, size[q], up, sqrtf(rg * rg + bg * bg));
            in[q] = 1;
            all += size[q];
            more = 1;
        }
    }
    free(size); free(shared); free(first); free(mid); free(v); free(cells); free(dark);
}

/// Whether a step out of a patch could be the light's: every channel rises, red at least about as much as blue (the sky
/// lights the shade), and none far more than another.
static int steps_as_light(const float s[3]) {
    float mean = (s[0] + s[1] + s[2]) / 3, least = fminf(s[0], fminf(s[1], s[2])), most = fmaxf(s[0], fmaxf(s[1], s[2]));
    return mean >= 0.4f && mean <= 2.8f && least >= 0.35f * most && s[0] >= s[2] - 0.2f;
}

/// Where the light's steps out of a shade (the patches `with` the clicked one) lead into a patch that's more than the
/// one thing, a sunlit cheek that runs on into a gray sideburn and the shirt, what they lead to is made a patch of its
/// own: what's joined to it there and like it in color. (The steps to a patch as a whole say little then: half of them
/// are the shirt's.) Returns how many patches there are now; `label` has room for that, whatever it is.
static int part_by_light(float *const c[3], int32_t *label, int count, const uint8_t *with, int grain, int gw, int gh) {
    const int FAR = 4 * grain;
    long n = (long)gw * gh;
    int was = count;
    long *steps = (long *)calloc((size_t)was + 1, sizeof(long)), *lights = (long *)calloc((size_t)was + 1, sizeof(long));
    int32_t *to_it = (int32_t *)calloc((size_t)n, sizeof(int32_t));       // the patch of a cell a light's step leads to
    int *queue = (int *)malloc(sizeof(int) * (size_t)n);
    float *v = fnew(n);
    static const int to[4][2] = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}};
    for (int y = 0; y < gh; y++) {
        for (int x = 0; x < gw; x++) {
            long i = (long)y * gw + x;
            if (!with[label[i]]) continue;
            for (int j = 0; j < 4; j++) {
                int fx = x + FAR * to[j][0], fy = y + FAR * to[j][1], ix = x - to[j][0], iy = y - to[j][1];
                if (fx < 0 || fy < 0 || fx >= gw || fy >= gh || ix < 0 || iy < 0 || ix >= gw || iy >= gh) continue;
                long far = (long)fy * gw + fx, in = (long)iy * gw + ix;
                if (with[label[i + to[j][0] + (long)to[j][1] * gw]] || with[label[far]] || !with[label[in]]) continue;
                float s[3] = {c[0][far] - c[0][in], c[1][far] - c[1][in], c[2][far] - c[2][in]};
                steps[label[far]]++;
                if (!steps_as_light(s)) continue;
                lights[label[far]]++;
                to_it[far] = label[far];
            }
        }
    }
    for (int q = 1; q <= was; q++) {
        if (lights[q] < 6 || lights[q] * 2 >= steps[q]) continue;
        long k = 0, tail = 0, head = 0;
        float mid[3];
        for (int ch = 0; ch < 3; ch++) {
            k = 0;
            for (long i = 0; i < n; i++) if (to_it[i] == q) v[k++] = c[ch][i];
            mid[ch] = quantile(v, k, 0.5);
        }
#define LIKE_IT(i) ({ float a_ = c[0][i] - mid[0], b_ = c[1][i] - mid[1], c_ = c[2][i] - mid[2], up_ = (a_ + b_ + c_) / 3; \
                      up_ > -0.5f && up_ < 0.6f && (a_ - b_) * (a_ - b_) + (c_ - b_) * (c_ - b_) < 0.3f * 0.3f; })
        count++;
        for (long i = 0; i < n; i++) if (to_it[i] == q && LIKE_IT(i)) { label[i] = count; queue[tail++] = (int)i; }
        while (head < tail) {
            int i = queue[head++], x = i % gw, y = i / gw;
            const int nb[4] = {x + 1 < gw ? i + 1 : -1, x > 0 ? i - 1 : -1, y + 1 < gh ? i + gw : -1, y > 0 ? i - gw : -1};
            for (int j = 0; j < 4; j++) {
                if (nb[j] < 0 || label[nb[j]] != q || !LIKE_IT(nb[j])) continue;
                label[nb[j]] = count;
                queue[tail++] = nb[j];
            }
        }
#undef LIKE_IT
        // (The soft edge between, which is neither yet, goes with it: it's the light's.)
        head = tail;
        for (int y = 0; y < gh; y++) {
            for (int x = 0; x < gw; x++) {
                long i = (long)y * gw + x;
                int between = 0;
                if (label[i] != q) continue;
                for (int j = 0; j < 4 && !between; j++) {
                    for (int t = 1; t < FAR && !between; t++) {
                        int px = x + t * to[j][0], py = y + t * to[j][1], ox = x - (FAR - t) * to[j][0], oy = y - (FAR - t) * to[j][1];
                        if (px < 0 || py < 0 || px >= gw || py >= gh || ox < 0 || oy < 0 || ox >= gw || oy >= gh) continue;
                        between = with[label[(long)py * gw + px]] && label[(long)oy * gw + ox] == count;
                    }
                }
                if (between) queue[tail++] = (int)i;
            }
        }
        for (long t = head; t < tail; t++) label[queue[t]] = count;
        TRACE("    parted from patch %d: patch %d of %ld cells, where %ld of %ld steps are the light's\n", q, count, tail, lights[q], steps[q]);
    }
    free(steps); free(lights); free(to_it); free(queue); free(v);
    return count;
}

/// A patch as a shadow: the brighter patches next to it that are the same thing in the sun, into `sun` (1 for those
/// of `count` that are), and the step across to them. A step is the light's when every channel rises, red at least
/// about as much as blue (the sky lights the shade), and none far more than another; and a patch is the same thing
/// when half of its edge with this one steps so. And not where the step is far sharper than along another of them:
/// that's a hand's outline in front of the shade, and the other the shadow's soft edge. Returns how much of the edge that is, in cells; 0 for none.
static long sun_beside(float *const c[3], float *const lin[3], int w, int cell, const int32_t *label, int count, int patch, int grain, int gw, int gh, uint8_t *sun, float d[3]) {
    const int FAR = 4 * grain;
    long n = (long)gw * gh, k = 0, room = 0;
    long *steps = (long *)calloc((size_t)count + 1, sizeof(long)), *lights = (long *)calloc((size_t)count + 1, sizeof(long));
    for (long i = 0; i < n; i++) room += label[i] == patch;
    // (Of a small patch's edge a few cells are a good part.)
    int fewest = clampi((int)(0.5f * sqrtf((float)room)), 4, 10);
    float *e[3], *sharp = fnew((long)count + 1);
    int32_t *of = (int32_t *)malloc(sizeof(int32_t) * (size_t)(4 * room + 1));
    for (int ch = 0; ch < 3; ch++) e[ch] = fnew(4 * room + 1);
    memset(sun, 0, (size_t)count + 1);
    for (int y = 0; y < gh; y++) {
        for (int x = 0; x < gw; x++) {
            long i = (long)y * gw + x;
            if (label[i] != patch) continue;
            static const int to[4][2] = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}};
            for (int j = 0; j < 4; j++) {
                int fx = x + FAR * to[j][0], fy = y + FAR * to[j][1], ix = x - to[j][0], iy = y - to[j][1];
                if (fx < 0 || fy < 0 || fx >= gw || fy >= gh || ix < 0 || iy < 0 || ix >= gw || iy >= gh) continue;
                long far = (long)fy * gw + fx, in = (long)iy * gw + ix;
                if (label[i + to[j][0] + (long)to[j][1] * gw] == patch || label[far] == patch || label[in] != patch) continue;
                float s[3] = {c[0][far] - c[0][in], c[1][far] - c[1][in], c[2][far] - c[2][in]};
                float mean = (s[0] + s[1] + s[2]) / 3;
                steps[label[far]]++;
                if (!steps_as_light(s)) continue;
                lights[label[far]]++;
                // (How much of the step is taken in two pixels, where it's steepest.)
                int ax = ix * cell + cell / 2, ay = iy * cell + cell / 2, len = (FAR + 1) * cell;
                float before[2] = {0}, steepest = 0;
                for (int t = 0; t <= len; t++) {
                    long at = (long)(ay + t * to[j][1]) * w + ax + t * to[j][0];
                    float level = (logf(lin[0][at] + 0.002f) + logf(lin[1][at] + 0.002f) + logf(lin[2][at] + 0.002f)) / 3;
                    if (t >= 2 && level - before[t % 2] > steepest) steepest = level - before[t % 2];
                    before[t % 2] = level;
                }
                sharp[label[far]] += steepest / mean;
                of[k] = label[far];
                for (int ch = 0; ch < 3; ch++) e[ch][k] = s[ch];
                k++;
            }
        }
    }
    long whole = 0;
    float softest = 1e9f;
    for (int q = 1; q <= count; q++) {
        if (lights[q] < fewest || (float)lights[q] < 0.5f * (float)steps[q]) continue;
        sharp[q] /= (float)lights[q];
        if (sharp[q] < softest) softest = sharp[q];
    }
    for (int q = 1; q <= count; q++) {
        if (steps[q] >= fewest) TRACE("    beside patch %d: %ld of %ld steps the light's\n", q, lights[q], steps[q]);
        if (lights[q] < fewest || (float)lights[q] < 0.5f * (float)steps[q]) continue;
        TRACE("    %.2f of its step in two pixels\n", sharp[q]);
        if (sharp[q] > 1.8f * softest) continue;
        sun[q] = 1;
        whole += lights[q];
    }
    if (whole > 0) {
        for (int ch = 0; ch < 3; ch++) {
            long m = 0;
            for (long i = 0; i < k; i++) if (sun[of[i]]) e[ch][m++] = e[ch][i];
            d[ch] = quantile(e[ch], m, 0.5);
        }
    }
    // What tells a shadow from a dark thing in front of a bright one, a ship on the sea or a cap over a face, which has
    // pairs that agree as well: its edge is soft, as nothing that throws one is quite near; it's up to
    // nine times as dark, not twenty; the sky that lights it is somewhat bluer than the sun, not of another color; and a
    // fair part of its outline is that edge. (Measured on the hundred pictures it's tried on: an arm's and a cheek's shadow
    // take under half of their step in two pixels, and no channel's is a fifth of the step more than another's;
    // the sea against the sky under the sun is as soft, and there it's two fifths and more.)
    if (whole > 0) {
        long rim = 0;
        float in_two = 0, dl = (d[0] + d[1] + d[2]) / 3;
        for (int y = 0; y < gh; y++) {
            for (int x = 0; x < gw; x++) {
                long i = (long)y * gw + x;
                if (label[i] != patch) continue;
                rim += (x + 1 < gw && label[i + 1] != patch) + (x > 0 && label[i - 1] != patch) + (y + 1 < gh && label[i + gw] != patch) + (y > 0 && label[i - gw] != patch);
            }
        }
        for (int q = 1; q <= count; q++) if (sun[q]) in_two += sharp[q] * (float)lights[q] / (float)whole;
        TRACE("    %ld of its outline's %ld cells, %.2f of the step in two pixels\n", whole, rim, in_two);
        if (in_two > 0.55f || dl > 2.2f || (float)whole < 0.14f * (float)rim) whole = 0;
    }
    for (int ch = 0; ch < 3; ch++) free(e[ch]);
    free(steps); free(lights); free(of); free(sharp);
    return whole;
}

/// All of the shadow a patch is of: the patch, and those `with` it; the darker ones next to it that are the same thing and have the same
/// sunlit side (an arm's side turned from the light, below its shadow); and the shade it runs out into, too narrow
/// to be a patch, a dozen cells of it at most.
static uint8_t *deeper_shade(float *const c[3], const uint8_t *black, const int32_t *label, int count, int patch, long held, int gw, int gh, const uint8_t *sun, const uint8_t *with, const uint8_t *meant, const float d[3], int face) {
    long n = (long)gw * gh, k = 0;
    uint8_t *mine = bnew(n);
    float *v = fnew(n), hue[2], level, dl = (d[0] + d[1] + d[2]) / 3;
    for (int ch = 0; ch < 2; ch++) {
        k = 0;
        for (long i = 0; i < n; i++) if (label[i] == patch) v[k++] = c[ch ? 2 : 0][i] - c[1][i];
        hue[ch] = quantile(v, k, 0.5);
    }
    k = 0;
    for (long i = 0; i < n; i++) if (label[i] == patch) v[k++] = (c[0][i] + c[1][i] + c[2][i]) / 3;
    level = quantile(v, k, 0.5);
    long *size = (long *)calloc((size_t)count + 1, sizeof(long)), *with_mine = (long *)calloc((size_t)count + 1, sizeof(long)), *with_sun = (long *)calloc((size_t)count + 1, sizeof(long));
    double *sums = (double *)calloc(3 * ((size_t)count + 1), sizeof(double));
    for (int y = 0; y < gh; y++) {
        for (int x = 0; x < gw; x++) {
            long i = (long)y * gw + x;
            int q = label[i];
            size[q]++;
            for (int ch = 0; ch < 3; ch++) sums[3 * q + ch] += c[ch][i];
            const long nb[4] = {x + 1 < gw ? i + 1 : -1, x > 0 ? i - 1 : -1, y + 1 < gh ? i + gw : -1, y > 0 ? i - gw : -1};
            for (int j = 0; j < 4; j++) {
                if (nb[j] < 0 || label[nb[j]] == q) continue;
                with_mine[q] += label[nb[j]] == patch;
                with_sun[q] += sun[label[nb[j]]];
            }
        }
    }
    uint8_t *of_it = bnew(count + 1);
    float deepest = 0.6f;
    of_it[patch] = 1;
    for (int q = 1; q <= count; q++) {
        if (with[q] && !sun[q]) of_it[q] = 1;
        if (of_it[q] || sun[q] || (meant && !meant[q]) || size[q] > held || with_mine[q] < 3 || with_sun[q] < 3) continue;
        float m[3];
        for (int ch = 0; ch < 3; ch++) m[ch] = (float)(sums[3 * q + ch] / (double)size[q]);
        float rg = m[0] - m[1] - hue[0], bg = m[2] - m[1] - hue[1], down = level - (m[0] + m[1] + m[2]) / 3;
        TRACE("    patch %d of %ld cells beside it: %.2f darker, %.2f off in hue\n", q, size[q], down, sqrtf(rg * rg + bg * bg));
        if (rg * rg + bg * bg > 0.3f * 0.3f || down < -0.3f || down > 2.6f) continue;
        of_it[q] = 1;
        if (down + 0.3f > deepest) deepest = down + 0.3f;
    }
    // (On a face a lip runs on out of the shadow: in the sun it's as red as the skin and hardly brighter than the shade,
    // so it's told by being redder than the skin and as red as in the sun. Lifted again, it glowed.)
    float red = 0;
    if (face) {
        k = 0;
        for (long i = 0; i < n; i++) if (label[i] == patch) v[k++] = c[0][i];
        red = quantile(v, k, 0.5);
    }
#define LIT_LIP(i) (face && label[i] != patch && c[0][i] - red > 0.35f * d[0] && c[0][i] - c[1][i] - hue[0] > 0.1f)
    for (long i = 0; i < n; i++) mine[i] = of_it[label[i]] && !LIT_LIP(i);
    // (From the shadow into its sunlit side while it's nearer the shade than the sun. That's by the shade right beside
    // it: what's in the sun on a round arm's dark side is no brighter than the shade is on the whole. Skin's own
    // unevenness, a fifth, doesn't count. And what's beside the dark gap between two arms is the other arm.)
    float *near = fnew(n);
    for (int y = 0; y < gh; y++) {
        for (int x = 0; x < gw; x++) {
            long i = (long)y * gw + x;
            near[i] = level;
            if (!mine[i]) continue;
            float sum = 0;
            int of = 0;
            for (int yy = y > 4 ? y - 4 : 0; yy <= y + 4 && yy < gh; yy++) {
                for (int xx = x > 4 ? x - 4 : 0; xx <= x + 4 && xx < gw; xx++) {
                    long j = (long)yy * gw + xx;
                    if (label[j] == label[i]) { sum += (c[0][j] + c[1][j] + c[2][j]) / 3; of++; }
                }
            }
            near[i] = sum / (float)of;
        }
    }
    for (int ring = 0; ring < 12; ring++) {
        long more = 0;
        for (int y = 0; y < gh; y++) {
            for (int x = 0; x < gw; x++) {
                long i = (long)y * gw + x;
                if (mine[i] || black[i]) continue;
                const long nb[4] = {x + 1 < gw ? i + 1 : -1, x > 0 ? i - 1 : -1, y + 1 < gh ? i + gw : -1, y > 0 ? i - gw : -1};
                float beside = 0, of = 0;
                for (int j = 0; j < 4; j++) if (nb[j] >= 0 && mine[nb[j]] == 1) { beside += near[nb[j]]; of++; }
                if (of == 0) continue;
                beside /= of;
                float now = (c[0][i] + c[1][i] + c[2][i]) / 3, up = now - level, rg = c[0][i] - c[1][i] - hue[0], bg = c[2][i] - c[1][i] - hue[1];
                if (now - fminf(beside + 0.2f, level) > 0.35f * dl) continue;
                if (!sun[label[i]] && LIT_LIP(i)) continue;
                // (Or into a patch that holds more than the one thing: there it must be like the shade in hue, too.)
                if (!sun[label[i]] && (up < -deepest || rg * rg + bg * bg > 0.3f * 0.3f)) continue;
                mine[i] = 2;
                near[i] = beside;
                more++;
            }
        }
        for (long i = 0; i < n; i++) if (mine[i] == 2) mine[i] = 1;
        if (more == 0) break;
    }
#undef LIT_LIP
    free(v); free(near); free(size); free(with_mine); free(with_sun); free(sums); free(of_it);
    return mine;
}

/// The patch that's meant by paint over some: of those at least half under it (`meant` 2; 1 where it only touches them), the one with most of its edge
/// the light's. A shadow painted over by hand has the paint run over what's beside it, and short of its corners: which
/// patches are under it says better than its own outline where the shadow ends. 0 for none.
static int painted_patch(float *const c[3], float *const lin[3], int w, int cell, const int32_t *label, int count, const uint8_t *lim, int grain, int gw, int gh, uint8_t *sun, float d[3], uint8_t *meant) {
    long n = (long)gw * gh, most = 0;
    long *size = (long *)calloc((size_t)count + 1, sizeof(long)), *under = (long *)calloc((size_t)count + 1, sizeof(long));
    int best = 0;
    for (long i = 0; i < n; i++) { size[label[i]]++; under[label[i]] += lim[i] != 0; }
    for (int q = 1; q <= count; q++) meant[q] = under[q] * 2 >= size[q] && under[q] > 0 ? 2 : under[q] * 10 >= size[q] && under[q] > 0;
    for (int q = 1; q <= count; q++) {
        if (meant[q] < 2 || size[q] < 20) continue;
        long its = sun_beside(c, lin, w, cell, label, count, q, grain, gw, gh, sun, d);
        if (its > most) { most = its; best = q; }
    }
    free(size); free(under);
    return best;
}

/// The patch nearest the clicked cell, of those within `reach` of it that it's like, but for its own, which is too big
/// to be a shadow: a gray beard's shade, say, that runs out into a gray shirt. 0 for none.
static int like_it_nearby(float *const c[3], const int32_t *label, int own, int sx, int sy, int reach, int gw, int gh) {
    long n = (long)gw * gh, seed = (long)sy * gw + sx;
    float *v = fnew(n);
    int best = 0, nearest = reach * reach + 1;
    int32_t tried[64];
    int some = 0;
    for (int y = clampi(sy - reach, 0, gh - 1); y <= clampi(sy + reach, 0, gh - 1); y++) {
        for (int x = clampi(sx - reach, 0, gw - 1); x <= clampi(sx + reach, 0, gw - 1); x++) {
            int q = label[(long)y * gw + x], away = (x - sx) * (x - sx) + (y - sy) * (y - sy), known = 0;
            if (q == best && away < nearest) nearest = away;
            if (q == own || q == best || away >= nearest) continue;
            for (int k = 0; k < some; k++) known |= tried[k] == q;
            if (known) continue;
            float e[3];
            for (int ch = 0; ch < 3; ch++) {
                long k = 0;
                for (long i = 0; i < n; i++) if (label[i] == q) v[k++] = c[ch][i];
                e[ch] = c[ch][seed] - quantile(v, k, 0.5);
            }
            float up = (e[0] + e[1] + e[2]) / 3, rg = e[0] - e[1], bg = e[2] - e[1];
            if (up > 0.35f || up < -0.6f || rg * rg + bg * bg > 0.4f * 0.4f) {
                if (some < 64) tried[some++] = q;
                continue;
            }
            best = q;
            nearest = away;
        }
    }
    free(v);
    return best;
}

/// Whether the shade found is what was painted: `part` and more of the painted cells that are as dark as it are of it.
/// (Paint over a dark thing and a patch of its shadow means both, and one of them lifted isn't it.)
static int covers(float *const c[3], const uint8_t *mine, const uint8_t *lim, const int32_t *label, const uint8_t *sun, int patch, const float d[3], long n, float part) {
    float *v = fnew(n), level;
    long k = 0, dark = 0, of_it = 0;
    for (long i = 0; i < n; i++) if (label[i] == patch) v[k++] = (c[0][i] + c[1][i] + c[2][i]) / 3;
    level = quantile(v, k, 0.5) + 0.35f * (d[0] + d[1] + d[2]) / 3;
    for (long i = 0; i < n; i++) {
        if (!lim[i] || (sun[label[i]] && !mine[i]) || (!mine[i] && (c[0][i] + c[1][i] + c[2][i]) / 3 > level)) continue;
        dark++;
        of_it += mine[i];
    }
    free(v);
    TRACE("  by its edge: %ld of the %ld painted cells in shade are of it\n", of_it, dark);
    return (float)of_it >= part * (float)dark;
}

/// The shadow at the seed by its edge: the patch that was clicked, if a brighter one next to it is the same thing in
/// the sun; or, with `lim`, the shade of what was painted (see `painted_patch`). `apart`: every cell of neither; `deeper`: those of them that are shade of the same thing. NULL when there's none.
static uint8_t *shade_by_edge(float *const c[3], float *const lin[3], int w, int cell, const uint8_t *black, int gw, int gh, int sx, int sy, const uint8_t *lim, int grain, float d[3], uint8_t **apart, uint8_t **deeper) {
    static const float taus[3] = {0.36f, 0.28f, 0.45f};
    long n = (long)gw * gh;
    int32_t *label = (int32_t *)malloc(sizeof(int32_t) * (size_t)n);
    uint8_t *found = NULL;
    // (In a close-up, hairs and pores are left out of it: the cells' levels are taken over a few of them.)
    float *at[3], *tmp = fnew(n);
    for (int ch = 0; ch < 3; ch++) {
        at[ch] = fnew(n);
        memcpy(at[ch], c[ch], sizeof(float) * (size_t)n);
        for (int k = 1; k < grain; k++) { box(at[ch], tmp, gw, gh, 1); box(at[ch], tmp, gw, gh, 1); }
    }
    free(tmp);
    for (int turn = 0; turn < 3 && !found; turn++) {
        int count = patches_of(at, black, gw, gh, taus[turn], grain, label), patch = label[(long)sy * gw + sx];
        // (Room for as many again: a patch may be parted once.)
        uint8_t *sun = bnew(2 * count + 1), *with = bnew(2 * count + 1), *meant = lim ? bnew(2 * count + 1) : NULL;
        if (lim) patch = painted_patch(at, lin, w, cell, label, count, lim, grain, gw, gh, sun, d, meant);
#ifdef IV_SHADOW_LAB
        if (getenv("IV_SHADOW_LABELS")) {
            char name[1024];
            snprintf(name, sizeof(name), "%s-%d.i32", getenv("IV_SHADOW_LABELS"), turn);
            FILE *f = fopen(name, "wb");
            if (f) { int32_t head[3] = {gw, gh, count}; fwrite(head, 4, 3, f); fwrite(label, 4, (size_t)n, f); fclose(f); }
        }
#endif
        long held = 0;
        for (long i = 0; i < n; i++) held += label[i] == patch;
        if (!lim && held * 4 > n) {
            patch = like_it_nearby(at, label, patch, sx, sy, 6 * grain, gw, gh);
            held = 0;
            for (long i = 0; i < n; i++) held += label[i] == patch;
        }
        if (patch == 0 || held < (lim ? 20 : 40) || held * 4 > n) { free(sun); free(with); free(meant); continue; }
        join_alike(at, black, label, count, patch, gw, gh, with);
        for (int q = 1; q <= count && meant; q++) with[q] = with[q] && meant[q] == 2;
        count = part_by_light(at, label, count, with, grain, gw, gh);
        long edge = sun_beside(at, lin, w, cell, label, count, patch, grain, gw, gh, sun, d);
        // (The one with most of its edge the light's says what the light does, clicked or not: the end of a moustache
        // has a cell or two of it, the cheek beside it a whole side.)
        int best = patch;
        for (int q = 1; q <= count; q++) {
            if (!with[q] || q == patch) continue;
            long its = sun_beside(at, lin, w, cell, label, count, q, grain, gw, gh, sun, d);
            if (its > edge) { edge = its; best = q; }
        }
        if (edge > 0) sun_beside(at, lin, w, cell, label, count, best, grain, gw, gh, sun, d);
        // (A click on what's in the sun beside it isn't on the shadow.)
        if (best != patch && !lim && sun[patch]) edge = 0;
        if (best != patch) {
            patch = best;
            held = 0;
            for (long i = 0; i < n; i++) held += label[i] == patch;
        }
        TRACE("  by its edge: at %.2f, %ld cells, %ld of its edge the light's, a step of %.2f %.2f %.2f\n", taus[turn], held, edge, edge ? d[0] : 0, edge ? d[1] : 0, edge ? d[2] : 0);
        if (edge > 0) {
            uint8_t *mine = deeper_shade(at, black, label, count, patch, held, gw, gh, sun, with, meant, d, grain > 1);
            // (Nearly all of it: paint along a shadow that lies on a shirt and an arm means both, and what the paint
            // alone gave lifts both. The arm by itself, painted roughly, is 0.85 to all of it, and one of two things
            // 0.7. On a face half will do: what's tried after it lifts a beard to a flat brown.)
            if (lim && !covers(at, mine, lim, label, sun, patch, d, n, grain > 1 ? 0.5f : 0.78f)) { free(mine); free(sun); free(with); free(meant); continue; }
            found = bnew(n);
            *apart = bnew(n);
            *deeper = bnew(n);
            for (long i = 0; i < n; i++) { (*deeper)[i] = mine[i] && label[i] != patch && !sun[label[i]]; found[i] = mine[i] && !(*deeper)[i]; (*apart)[i] = !found[i] && !sun[label[i]]; }
            free(mine);
#ifdef IV_SHADOW_LAB
            if (getenv("IV_SHADOW_DUMP")) {
                char name[1024];
                snprintf(name, sizeof(name), "%s-patch.pgm", getenv("IV_SHADOW_DUMP"));
                FILE *f = fopen(name, "wb");
                if (f) {
                    fprintf(f, "P5\n%d %d\n255\n", gw, gh);
                    for (long i = 0; i < n; i++) fputc(found[i] ? 255 : !(*apart)[i] ? 170 : label[i] * 37 % 110, f);
                    fclose(f);
                }
            }
#endif
        }
        free(sun); free(with); free(meant);
    }
    free(label);
    for (int ch = 0; ch < 3; ch++) free(at[ch]);
    return found;
}

/// The shadow at the seed, on a grid of cells `cell` pixels wide: what's as dark as it there, with nothing
/// sunlit close by, and joined to it; less the dark things its own edge shows to be lit; with what it encloses.
/// Or, with `by_color` 1, what's in shade there by the colors of each side (see `split_by_color`).
/// Or, with `by_color` 2, by darkness again with the click taken at its word, for a point the other two make
/// nothing of, in a deep shadow only: the level is the clicked surface's and not the one spot's; a part its edge
/// showed to be lit that holds the click, or lies beside the click's, is shade after all if its own edge with
/// the outside is the light's; and what runs on out of the found part without a step, and isn't the clicked
/// surface, is left out (see `leave_what_runs_on`). It comes to nothing unless one of the last two changed
/// what was found, and if what it finds is over two fifths of the picture.
/// Or, with `by_color` 3, on the clicked surface alone (see `shade_on_surface`), for a point the others make nothing
/// of: everything else in the picture is `apart`, and says nothing for the shadow or against it.
/// Or, with `by_color` 4, by its edge (see "A shadow by its edge" and `shade_by_edge`): the picture parted wherever
/// it steps sharply, and the clicked or painted part the shadow if a brighter one beside it, across an edge that's the
/// light's, is the same thing in the sun. With 5 the same on a close-up (a face), its steps taken over twice as far, and
/// with 6 on cells of the next best size.
/// Returns 0 when there's none.
static int find_shadow(float *const lin[3], int w, int h, int seed_x, int seed_y, const uint8_t *limit, int by_color, Found *out) {
    int S = w > h ? w : h;
    int cell = (int)lround(S / 256.0);
    // (On a close-up what's found hangs on the grid: a beard's edges are lost in cells a third wider, and in finer ones
    // its hairs are patches of their own. About 280 across is best, and cells are whole pixels: the nearest to it, then
    // the next. A face's part differs by a few pixels from one click to the next, and with one size only a click that
    // found the shadow found none once the arm's had been lifted.)
    if (by_color >= 5) {
        double best = S / 280.0;
        cell = (int)lround(best);
        if (by_color == 6) cell += best > cell ? 1 : -1;
        if (cell < 1) return 0;
    }
    if (cell < 1) cell = 1;
    int gw = w / cell, gh = h / cell;
    if (gw < 8 || gh < 8) return 0;
    long n = (long)gw * gh;
    float *raw[3], *c[3];
    float *tmp = fnew(n), *lum = fnew(n);
    uint8_t *lim = limit ? bnew(n) : NULL;
    for (int ch = 0; ch < 3; ch++) {
        raw[ch] = fnew(n);
        c[ch] = fnew(n);
        for (int gy = 0; gy < gh; gy++) {
            for (int gx = 0; gx < gw; gx++) {
                double sum = 0;
                for (int y = gy * cell; y < (gy + 1) * cell; y++) {
                    const float *row = lin[ch] + (long)y * w + (long)gx * cell;
                    for (int x = 0; x < cell; x++) sum += row[x];
                }
                raw[ch][(long)gy * gw + gx] = (float)(sum / (cell * cell));
            }
        }
        memcpy(c[ch], raw[ch], sizeof(float) * (size_t)n);
        box(c[ch], tmp, gw, gh, 1);
    }
    if (lim) {
        for (int gy = 0; gy < gh; gy++) {
            for (int gx = 0; gx < gw; gx++) {
                long in = 0;
                for (int y = gy * cell; y < (gy + 1) * cell; y++)
                    for (int x = gx * cell; x < (gx + 1) * cell; x++) in += limit[(long)y * w + x] != 0;
                lim[(long)gy * gw + gx] = in * 2 > (long)cell * cell;
            }
        }
    }
    uint8_t *black = bnew(n);
    for (long i = 0; i < n; i++) {
        float m = c[0][i] > c[1][i] ? c[0][i] : c[1][i];
        if (c[2][i] > m) m = c[2][i];
        black[i] = m < 0.006f;
        for (int ch = 0; ch < 3; ch++) c[ch][i] = logf(c[ch][i] + 0.002f);
        lum[i] = (c[0][i] + c[1][i] + c[2][i]) / 3;
    }
    int sx = clampi(seed_x / cell, 0, gw - 1), sy = clampi(seed_y / cell, 0, gh - 1);
    uint8_t *mask = bnew(n), *first = bnew(n), *region = bnew(n);
    uint8_t *final = NULL, *apart = NULL, *deeper = NULL;
    int found = 0;
    // (The third way: by darkness again, with the click taken at its word.)
    int at_its_word = by_color == 2, differs = 0, on_surface = 0, by_edge = by_color >= 4, grain = by_color >= 5 ? 2 : 1;
    if (at_its_word) by_color = 0;
    float d[3], dl;
    if (lim) {
        long k = 0;
        for (long i = 0; i < n; i++) k += lim[i];
        if (k == 0) goto done;
        // What the paint encloses is painted: a ring round a shadow (a loop too tight for the editor to have
        // filled) means the shadow, and a ring of lifted shade round a dark middle is never what was meant.
        {
            int *queue = (int *)malloc(sizeof(int) * (size_t)n);
            long head = 0, tail = 0;
            memset(mask, 0, (size_t)n);                     // (mask: reached from the picture's edge without crossing paint)
            for (int y = 0; y < gh; y++) {
                for (int x = 0; x < gw; x++) {
                    if (x != 0 && y != 0 && x != gw - 1 && y != gh - 1) continue;
                    long i = (long)y * gw + x;
                    if (!lim[i] && !mask[i]) { mask[i] = 1; queue[tail++] = (int)i; }
                }
            }
            while (head < tail) {
                int i = queue[head++];
                int x = i % gw, y = i / gw;
                if (x + 1 < gw && !lim[i + 1] && !mask[i + 1]) { mask[i + 1] = 1; queue[tail++] = i + 1; }
                if (x > 0 && !lim[i - 1] && !mask[i - 1]) { mask[i - 1] = 1; queue[tail++] = i - 1; }
                if (y + 1 < gh && !lim[i + gw] && !mask[i + gw]) { mask[i + gw] = 1; queue[tail++] = i + gw; }
                if (y > 0 && !lim[i - gw] && !mask[i - gw]) { mask[i - gw] = 1; queue[tail++] = i - gw; }
            }
            for (long i = 0; i < n; i++) if (!lim[i] && !mask[i]) { lim[i] = 1; k++; }
            free(queue);
        }
        if (by_edge) goto its_edge;
        final = bnew(n);
        memcpy(final, lim, (size_t)n);
        if (by_color) {
            // What was painted, trimmed to the shade in it: a shadow circled, or painted over with a broad brush,
            // has a band of sunlit ground round it inside the paint, and the shadow's edge is somewhere in that
            // band. Two things are sure: the middle of the paint is in shade, and what lies just outside the paint
            // isn't this shadow. If the second is the brighter (sunlit ground: there is something to trim), the
            // cells between go to the one whose colors they're more like, the deeper in the paint the likelier
            // shade, those around each having a say.
            enum { B = 18, BINS = B * B * B };
            const float lo = -6.3f, width = 0.4f;
            int far = gw > gh ? gw : gh;
            uint16_t *depth = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n), *away = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n);
            for (long i = 0; i < n; i++) mask[i] = !lim[i];
            distance_to(mask, gw, gh, far, depth);          // of a painted cell: how deep in the paint it is
            distance_to(lim, gw, gh, far, away);            // of an unpainted cell: how far from the paint
            int deepest = 0;
            for (long i = 0; i < n; i++) if (lim[i] && depth[i] > deepest && depth[i] < far) deepest = depth[i];
            int sure = (int)lroundf(0.6f * (float)deepest), ring = deepest < 24 ? (deepest < 6 ? 6 : deepest) : 24;
            if (sure < 3) sure = 3;
            float *bright = fnew(n), *score = fnew(n), *in = (float *)malloc(sizeof(float) * (size_t)n), *outside = (float *)malloc(sizeof(float) * (size_t)n);
            memcpy(bright, lum, sizeof(float) * (size_t)n);
            extreme(bright, tmp, gw, gh, 4, 1);
            extreme(bright, tmp, gw, gh, 4, -1);
            long nin = 0, nout = 0;
            for (long i = 0; i < n; i++) {
                if (lim[i] && depth[i] >= sure) in[nin++] = bright[i];
                else if (!lim[i] && away[i] <= ring) outside[nout++] = bright[i];
            }
            float brighter = nin >= 30 && nout >= 30 ? quantile(outside, nout, 0.5) - quantile(in, nin, 0.5) : 0;
            TRACE("  painted: %ld cells, %d deep; %ld surely in shade, %ld just outside, brighter by %.2f\n", k, deepest, nin, nout, brighter);
            free(in); free(outside);
            long kept = 0;
            if (brighter > 0.1f) {
                int *bin = (int *)malloc(sizeof(int) * (size_t)n);
                for (long i = 0; i < n; i++) {
                    int b0 = clampi((int)((c[0][i] - lo) / width), 0, B - 1), b1 = clampi((int)((c[1][i] - lo) / width), 0, B - 1);
                    int b2 = clampi((int)((c[2][i] - lo) / width), 0, B - 1);
                    bin[i] = (b0 * B + b1) * B + b2;
                }
                float *hist[2] = {fnew(BINS), fnew(BINS)}, *line = fnew(BINS);
                // (mask: 1 in shade, 0 not; to begin with, only what's sure.)
                for (long i = 0; i < n; i++) mask[i] = lim[i] && depth[i] >= sure;
                for (int round = 0; round < 3; round++) {
                    double total[2] = {0, 0};
                    for (int j = 0; j < 2; j++) memset(hist[j], 0, sizeof(float) * BINS);
                    for (long i = 0; i < n; i++) {
                        if (black[i]) continue;
                        // (The first round counts only what's sure; the next, what the last made of the rest too.)
                        int which = mask[i] ? 1 : (!lim[i] && away[i] <= ring) || (round > 0 && lim[i]) ? 0 : -1;
                        if (round == 0 && lim[i] && depth[i] < sure) which = -1;
                        if (which < 0) continue;
                        hist[which][bin[i]] += 1;
                        total[which] += 1;
                    }
                    if (total[0] < 30 || total[1] < 30) break;
                    for (int j = 0; j < 2; j++) {
                        static const int strides[3] = {B * B, B, 1};
                        for (int axis = 0; axis < 3; axis++) {
                            int st = strides[axis];
                            memcpy(line, hist[j], sizeof(float) * BINS);
                            for (int i = 0; i < BINS; i++) {
                                int at = (i / st) % B;
                                float v = 2 * line[i];
                                if (at > 0) v += line[i - st];
                                if (at < B - 1) v += line[i + st];
                                hist[j][i] = v / 4;
                            }
                        }
                    }
                    for (long i = 0; i < n; i++) {
                        if (!lim[i]) { score[i] = -3; continue; }
                        if (depth[i] >= sure) { score[i] = 3; continue; }
                        float deep = clampf(2 * (float)depth[i] / (float)(sure < 16 ? sure : 16) - 1, -1, 1);
                        if (black[i]) { score[i] = deep; continue; }
                        double shade = (hist[1][bin[i]] + 0.25) / total[1], sun = (hist[0][bin[i]] + 0.25) / total[0];
                        score[i] = clampf((float)log(shade / sun), -3, 3) + deep;
                    }
                    box(score, tmp, gw, gh, 2);
                    box(score, tmp, gw, gh, 2);
                    for (long i = 0; i < n; i++) mask[i] = lim[i] && (depth[i] >= sure || score[i] > 0);
                }
                for (long i = 0; i < n; i++) { final[i] = mask[i]; kept += final[i]; }
                TRACE("  painted: %ld of them in shade\n", kept);
                free(bin); free(hist[0]); free(hist[1]); free(line);
            }
            free(bright); free(score); free(depth); free(away);
            if (kept * 100 < k * 15 || kept * 100 > k * 97) { free(final); goto done; }
            if (!shadow_step(c, final, NULL, gw, gh, 8, 0, d) || d[0] + d[1] + d[2] < 0.9f) { d[0] = d[1] = 1.2f; d[2] = 0.9f; }
            dl = (d[0] + d[1] + d[2]) / 3;
            goto enclosed;
        }
        // Painted over: that is the shadow (its edge is found again pixel by pixel afterwards). Its step, if its
        // edge shows one, is only a first guess for what follows.
        if (!shadow_step(c, final, NULL, gw, gh, 8, 0, d) || d[0] + d[1] + d[2] < 0.9f) { d[0] = d[1] = 1.2f; d[2] = 0.9f; }
        goto finish;
    }
    if (by_edge) {
its_edge:
        by_color = 0;
        on_surface = 1;
        final = shade_by_edge(c, lin, w, cell, black, gw, gh, sx, sy, lim, grain, d, &apart, &deeper);
        if (!final) goto done;
        dl = (d[0] + d[1] + d[2]) / 3;
        goto enclosed;
    }
    if (by_color == 3) {
        by_color = 0;
        on_surface = 1;
        final = shade_on_surface(c, lum, black, gw, gh, sx, sy, d, &apart);
        if (!final) goto done;
        dl = (d[0] + d[1] + d[2]) / 3;
        // (Twice as dark at least, and seven times at most: a shallower step is as often a surface's own shading, and
        // a deeper one, on one surface alone, a dark thing's edge.)
        if (dl < 0.7f || dl > 2.0f || d[0] < d[2] - 0.25f) { free(final); goto done; }
        goto enclosed;
    }
    float around[25];
    int na = 0;
    for (int y = sy - 2; y <= sy + 2; y++)
        for (int x = sx - 2; x <= sx + 2; x++)
            if (x >= 0 && y >= 0 && x < gw && y < gh) around[na++] = lum[(long)y * gw + x];
    float seed_lum = quantile(around, na, 0.5);

    if (by_color) {
        // The first guess: the brightest thing near each cell (its dark detail closed over) darker than the
        // picture's split in two. Then the sides told apart by their colors.
        float *bright = fnew(n);
        memcpy(bright, lum, sizeof(float) * (size_t)n);
        extreme(bright, tmp, gw, gh, 4, 1);
        extreme(bright, tmp, gw, gh, 4, -1);
        float at = bright[(long)sy * gw + sx], t0 = otsu(bright, n);
        if (at >= t0 - 0.2f) t0 = at + 0.7f;
        for (long i = 0; i < n; i++) mask[i] = bright[i] < t0;
        split_by_color(c, black, gw, gh, mask, bright, tmp);
        free(bright);
        if (component(mask, gw, gh, sx, sy, first) == 0) { TRACE("  by color: the point isn't in shade\n"); goto done; }
        if (!shadow_step(c, first, NULL, gw, gh, 8, 1, d)) { TRACE("  by color: no step across the edge\n"); goto done; }
        TRACE("  by color: step %.2f %.2f %.2f\n", d[0], d[1], d[2]);
        dl = (d[0] + d[1] + d[2]) / 3;
        if (dl < 0.5f || d[0] < 0.2f || d[1] < 0.2f || d[2] < 0.2f || d[0] < d[2] - 0.25f) goto done;
        final = bnew(n);
        memcpy(final, first, (size_t)n);
        goto enclosed;
    }
    // 0. The shadow's step, from a first guess: darker than the picture's split in two, and joined to the seed.
    float t0 = otsu(lum, n);
    if (seed_lum >= t0 - 0.2f) t0 = seed_lum + 0.7f;
    for (long i = 0; i < n; i++) mask[i] = lum[i] < t0;
    mask[(long)sy * gw + sx] = 1;
    component(mask, gw, gh, sx, sy, first);
    if (!shadow_step(c, first, NULL, gw, gh, 8, 1, d)) { TRACE("  by darkness: no step across the first guess's edge\n"); goto done; }
    TRACE("  by darkness: step %.2f %.2f %.2f\n", d[0], d[1], d[2]);
    dl = (d[0] + d[1] + d[2]) / 3;
    // (A shadow darkens every channel, by half at least here, and blue least: shade is lit by the sky. Anything
    // else found from a point is some dark thing's edge, not a shadow's; painting over a shadow has no such test.)
    if (dl < 0.5f || d[0] < 0.2f || d[1] < 0.2f || d[2] < 0.2f || d[0] < d[2] - 0.25f) goto done;
    double dd = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
    // (At its word only in a deep shadow: seven times is no step to miss, where a shallow shadow's soft edge looks
    // like a surface running on, and so does a backlit town. And not past thirty times: no sky leaves its shade
    // that dark, and what is that dark is black fur or a tree's trunk.)
    if (at_its_word && (dl <= 2.0f || dl > 3.4f)) { TRACE("  by darkness: a step of %.2f isn't one to take the click's word on\n", dl); goto done; }
    if (at_its_word) {
        // (Where on a surface the click fell shouldn't matter, and shaded ground can be twice as dark by a wall as
        // in the open: clicked there, half the shadow's depth above the click fell short of the rest of the ground
        // and of the pale things lying on it. So the level is that of the surface's brighter parts: of what the
        // click is joined to within the first guess, cell to cell while it changes little.)
        uint8_t *surface = bnew(n);
        int *queue = (int *)malloc(sizeof(int) * (size_t)n);
        float *levels = fnew(n);
        float at_click[3] = {c[0][(long)sy * gw + sx], c[1][(long)sy * gw + sx], c[2][(long)sy * gw + sx]};
        long head = 0, tail = 0;
        for (int y = sy - 2; y <= sy + 2; y++) {
            for (int x = sx - 2; x <= sx + 2; x++) {
                long i = (long)y * gw + x;
                if (x < 0 || y < 0 || x >= gw || y >= gh || !first[i] || black[i]) continue;
                surface[i] = 1;
                queue[tail++] = (int)i;
            }
        }
        while (head < tail) {
            int i = queue[head++], x = i % gw, y = i / gw;
            int nb[4], k = 0;
            if (x + 1 < gw) nb[k++] = i + 1;
            if (x > 0) nb[k++] = i - 1;
            if (y + 1 < gh) nb[k++] = i + gw;
            if (y > 0) nb[k++] = i - gw;
            for (int j = 0; j < k; j++) {
                int q = nb[j];
                if (!first[q] || surface[q] || black[q]) continue;
                double e0 = c[0][q] - c[0][i], e1 = c[1][q] - c[1][i], e2 = c[2][q] - c[2][i];
                if (sqrt(e0 * e0 + e1 * e1 + e2 * e2) >= SAME_SURFACE) continue;
                // (And of the click's own hue: a pale animal lying against a wall is joined to it as smoothly.)
                float here[3] = {c[0][q], c[1][q], c[2][q]};
                if (unlike(here, at_click, 0) >= 0.15) continue;
                surface[q] = 1;
                queue[tail++] = q;
            }
        }
        for (long k = 0; k < tail; k++) levels[k] = lum[queue[k]];
        float level = tail > 0 ? quantile(levels, tail, 0.75) : seed_lum;
        TRACE("  by darkness: the click's level %.2f, its surface's (%ld cells) %.2f\n", seed_lum, tail, level);
        // (Not past where the sun's side begins for the click itself.)
        if (level > seed_lum) seed_lum = level < seed_lum + 0.35f * dl ? level : seed_lum + 0.35f * dl;
        free(surface); free(queue); free(levels);
    }

    // 1. Dark enough, with nothing sunlit close by, and joined to the seed.
    memcpy(tmp, lum, sizeof(float) * (size_t)n);
    {
        float *t2 = fnew(n);
        extreme(tmp, t2, gw, gh, 1, 1);
        free(t2);
    }
    for (long i = 0; i < n; i++) mask[i] = tmp[i] < seed_lum + 0.5f * dl;
    mask[(long)sy * gw + sx] = 1;
    if (component(mask, gw, gh, sx, sy, region) == 0) goto done;

    // 2. Dark things the shadow's own edge shows to be lit: the brighter side of a step of its color inside the
    //    region (not at its own soft edge), and what's joined to that on the same surface.
    {
        uint8_t *deep = bnew(n), *lit = bnew(n);
        memcpy(deep, region, (size_t)n);
        morph(deep, gw, gh, 2, 0);
        // (Only in deep shade: in a shallow one a step this size is as often the picture's own texture.)
        for (int k = 2; k <= 3 && dl > 2.0f; k++) {
            for (int dir = 0; dir < 2; dir++) {
                int dx = dir == 0 ? k : 0, dy = dir == 0 ? 0 : k;
                for (int y = 0; y + dy < gh; y++) {
                    for (int x = 0; x + dx < gw; x++) {
                        long a = (long)y * gw + x, b = (long)(y + dy) * gw + x + dx;
                        if (!deep[a] || !deep[b] || black[a] || black[b]) continue;
                        double e[3] = {c[0][b] - c[0][a], c[1][b] - c[1][a], c[2][b] - c[2][a]};
                        double t = (e[0] * d[0] + e[1] * d[1] + e[2] * d[2]) / dd;
                        double r0 = e[0] - t * d[0], r1 = e[1] - t * d[1], r2 = e[2] - t * d[2];
                        double rho = sqrt(r0 * r0 + r1 * r1 + r2 * r2);
                        if (fabs(t) > 0.5 && rho < 0.35 * fabs(t) * sqrt(dd) + 0.2) lit[t > 0 ? b : a] = 1;
                    }
                }
            }
        }
        // (Spread to cells like the one the edge showed, not through black.)
        int *queue = (int *)malloc(sizeof(int) * 2 * (size_t)n);
        long head = 0, tail = 0;
        for (long i = 0; i < n; i++) if (lit[i]) { queue[tail * 2] = (int)i; queue[tail * 2 + 1] = (int)i; tail++; }
        while (head < tail) {
            int i = queue[head * 2], o = queue[head * 2 + 1];
            head++;
            int x = i % gw, y = i / gw;
            int nb[4], k = 0;
            if (x + 1 < gw) nb[k++] = i + 1;
            if (x > 0) nb[k++] = i - 1;
            if (y + 1 < gh) nb[k++] = i + gw;
            if (y > 0) nb[k++] = i - gw;
            for (int j = 0; j < k; j++) {
                int q = nb[j];
                if (!region[q] || black[q] || lit[q]) continue;
                double e0 = c[0][q] - c[0][o], e1 = c[1][q] - c[1][o], e2 = c[2][q] - c[2][o];
                if (sqrt(e0 * e0 + e1 * e1 + e2 * e2) >= 0.6) continue;
                lit[q] = 1;
                queue[tail * 2] = q; queue[tail * 2 + 1] = o; tail++;
            }
        }
        free(queue);
        // (If that makes the click itself lit, or what lies right beside the part it's in, either it is (a dark
        // thing in the sun) or the step was a thing's and not the light's: a dark animal on the shaded ground it
        // stands on, black on a pale coat. Such a part's own edge tells: where it meets the outside, the same
        // surface brighter by the shadow's whole step means shade, and what was taken for lit there isn't.)
        if (at_its_word) {
            uint8_t *mine = bnew(n), *part = bnew(n), *outside = bnew(n), *seen = bnew(n);
            for (long i = 0; i < n; i++) { outside[i] = !region[i]; part[i] = region[i] && !lit[i]; }
            component(part, gw, gh, sx, sy, mine);
            int tries = 0;
            for (long s0 = 0; s0 < n && tries < 24; s0++) {
                if (!lit[s0] || seen[s0]) continue;
                int x0 = (int)(s0 % gw), y0 = (int)(s0 / gw);
                if (!(s0 == (long)sy * gw + sx || (x0 + 1 < gw && mine[s0 + 1]) || (x0 > 0 && mine[s0 - 1]) || (y0 + 1 < gh && mine[s0 + gw]) || (y0 > 0 && mine[s0 - gw]))) continue;
                tries++;
                long light = 0, other = 0, runs = 0;
                component(lit, gw, gh, x0, y0, part);
                for (int y = 0; y < gh; y++) {
                    for (int x = 0; x < gw; x++) {
                        long i = (long)y * gw + x;
                        if (!part[i]) continue;
                        seen[i] = 1;
                        if (!((x + 1 < gw && !region[i + 1]) || (x > 0 && !region[i - 1]) || (y + 1 < gh && !region[i + gw]) || (y > 0 && !region[i - gw]))) continue;
                        float in[3];
                        int kind = edge_kind(c, black, outside, part, gw, gh, x, y, d, in);
                        light += kind == EDGE_LIGHT; other += kind == EDGE_OTHER; runs += kind == EDGE_RUNS_ON;
                    }
                }
                (void)runs;                                             // (only the lab's trace says it)
                TRACE("  by darkness: a part counted as lit %s; its edge: %ld cells the light's, %ld something else's, %ld running on\n",
                      s0 == (long)sy * gw + sx || part[(long)sy * gw + sx] ? "holds the click" : "lies beside the click's", light, other, runs);
                // (On made shadows: clicks in the sun showed 4 such cells at most, clicks in shade up to 178.)
                if (light >= 30 && light * 2 >= other) {
                    for (long i = 0; i < n; i++) if (part[i]) lit[i] = 0;
                    differs = 1;
                }
            }
            free(mine); free(part); free(outside); free(seen);
        }
        // 3. Black cells say nothing of the light: each goes with the nearest cell that does.
        int8_t *lab = (int8_t *)malloc((size_t)n), *next = (int8_t *)malloc((size_t)n);
        for (long i = 0; i < n; i++) lab[i] = (region[i] && black[i]) ? -1 : (region[i] && !lit[i] ? 1 : 0);
        int rounds = gw > gh ? gw : gh;
        for (int it = 0; it < rounds; it++) {
            long filled = 0, unknown = 0;
            memcpy(next, lab, (size_t)n);
            for (int y = 0; y < gh; y++) {
                for (int x = 0; x < gw; x++) {
                    long i = (long)y * gw + x;
                    if (lab[i] >= 0) continue;
                    unknown++;
                    int s1 = 0, s0 = 0;
                    if (x + 1 < gw) { s1 += lab[i + 1] == 1; s0 += lab[i + 1] == 0; }
                    if (x > 0) { s1 += lab[i - 1] == 1; s0 += lab[i - 1] == 0; }
                    if (y + 1 < gh) { s1 += lab[i + gw] == 1; s0 += lab[i + gw] == 0; }
                    if (y > 0) { s1 += lab[i - gw] == 1; s0 += lab[i - gw] == 0; }
                    if (s1 + s0 > 0) { next[i] = s1 >= s0; filled++; }
                }
            }
            memcpy(lab, next, (size_t)n);
            if (unknown == 0 || filled == 0) break;
        }
        for (long i = 0; i < n; i++) mask[i] = lab[i] == 1;
        free(lab); free(next); free(deep); free(lit);
    }
    final = bnew(n);
    if (component(mask, gw, gh, sx, sy, final) == 0) { TRACE("  by darkness: the click itself is lit\n"); free(final); goto done; }
    if (at_its_word) {
        // (A surface that leaves the found part without a step isn't in the shadow.)
        apart = leave_what_runs_on(c, black, region, final, gw, gh, sx, sy, d, &differs);
        // (Nothing found that the first try didn't have: it would only fail again.)
        if (!differs) { TRACE("  by darkness: nothing new\n"); free(final); goto done; }
        // (And the click's word isn't taken for half the picture: a click on something between the two levels,
        // a bush in the sun, makes shade of everything darker than the sunlit ground.)
        long held = 0;
        for (long i = 0; i < n; i++) held += final[i];
        TRACE("  by darkness: %ld of %ld cells at the click's word\n", held, n);
        if (held * 5 > n * 2) { TRACE("  by darkness: too much of the picture to take on the click's word\n"); free(final); goto done; }
    }
    // (At its word, too: a sunlit thing in the shadow thinner than a few cells, an animal's horns or a fence's
    // rails, makes the cells beside it sunlit (step 1): a strip of shade either side of it, and all of what's
    // between two of them, ground as dark as the rest that was left unlifted. A cell as dark as the click's shade,
    // close to the shadow, with such a thin sunlit thing close on one side of it and another or the shadow close
    // on the other, is in the shadow. No brighter than the shade is: a black stripe in the sun is a little
    // brighter, and stays. Not as near a surface left out as the shadow, or a cell nearer: its foot is as dark as
    // the shade, and between two horns that cross it there's no telling where it ends but by how near each is.)
    if (at_its_word) {
        enum { REACH = 3, CLOSE = 5 };
        float *level = fnew(n);
        uint8_t *sunlit = bnew(n);
        uint16_t *to_shadow = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n), *to_apart = NULL;
        uint16_t *to_sun = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n * 8), *to_shade = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n * 8);
        for (long i = 0; i < n; i++) {
            level[i] = (logf(raw[0][i] + 0.002f) + logf(raw[1][i] + 0.002f) + logf(raw[2][i] + 0.002f)) / 3;
            sunlit[i] = level[i] > seed_lum + 0.5f * dl;
        }
        distance_to(final, gw, gh, CLOSE + 1, to_shadow);
        if (apart) {
            to_apart = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n);
            distance_to(apart, gw, gh, CLOSE + 1, to_apart);
        }
        // (Only beside a thin thing, under three cells across. A wider one's margin the edge's own search reaches;
        // and a dark marking across a wide sunlit thing, a black stripe on a lit flank with pale fur either side,
        // is as dark as the shade and as close to it, and must stay.)
        {
            uint8_t *thin = bnew(n);
            memcpy(thin, sunlit, (size_t)n);
            morph(thin, gw, gh, 1, 0);
            morph(thin, gw, gh, 1, 1);
            for (long i = 0; i < n; i++) thin[i] = sunlit[i] && !thin[i];
            runs_to(thin, gw, gh, to_sun);
            free(thin);
        }
        runs_to(final, gw, gh, to_shade);
        long added = 0;
        for (long i = 0; i < n; i++) {
            if (final[i] || black[i] || to_shadow[i] > CLOSE || (to_apart && to_apart[i] <= to_shadow[i] + 1) || level[i] >= seed_lum + 0.25f) continue;
            for (int k = 0; k < 8; k += 2) {
                int sun_a = to_sun[(long)k * n + i] <= REACH, sun_b = to_sun[(long)(k + 1) * n + i] <= REACH;
                int shade_a = to_shade[(long)k * n + i] <= REACH, shade_b = to_shade[(long)(k + 1) * n + i] <= REACH;
                if ((sun_a && (sun_b || shade_b)) || (sun_b && shade_a)) { sunlit[i] = 2; added++; break; }
            }
        }
        for (long i = 0; i < n; i++) if (sunlit[i] == 2) final[i] = 1;
        TRACE("  by darkness: %ld cells of shade beside sunlit things\n", added);
        (void)added;
        free(level); free(sunlit); free(to_shadow); free(to_sun); free(to_shade); free(to_apart);
    }
enclosed:
    // 4. What the shadow encloses is in it, unless too bright to be a matte thing in shade (a reflection, a lamp).
    {
        uint8_t *outside = bnew(n);
        int *queue = (int *)malloc(sizeof(int) * (size_t)n);
        long head = 0, tail = 0;
        for (int y = 0; y < gh; y++) {
            for (int x = 0; x < gw; x++) {
                if (x != 0 && y != 0 && x != gw - 1 && y != gh - 1) continue;
                long i = (long)y * gw + x;
                if (!final[i] && !outside[i]) { outside[i] = 1; queue[tail++] = (int)i; }
            }
        }
        while (head < tail) {
            int i = queue[head++];
            int x = i % gw, y = i / gw;
            if (x + 1 < gw && !final[i + 1] && !outside[i + 1]) { outside[i + 1] = 1; queue[tail++] = i + 1; }
            if (x > 0 && !final[i - 1] && !outside[i - 1]) { outside[i - 1] = 1; queue[tail++] = i - 1; }
            if (y + 1 < gh && !final[i + gw] && !outside[i + gw]) { outside[i + gw] = 1; queue[tail++] = i + gw; }
            if (y > 0 && !final[i - gw] && !outside[i - gw]) { outside[i - gw] = 1; queue[tail++] = i - gw; }
        }
        // (Too bright for this picture: against how bright things outside the shadow get, where that's brighter
        // than white, as in an HDR photo.)
        float top = 1;
        {
            float *levels = (float *)malloc(sizeof(float) * (size_t)n);
            long k = 0;
            for (long i = 0; i < n; i++) if (outside[i]) levels[k++] = (logf(raw[0][i] + 1e-4f) + logf(raw[1][i] + 1e-4f) + logf(raw[2][i] + 1e-4f)) / 3;
            if (k > 20) top = expf(quantile(levels, k, 0.98)) / 0.75f;
            if (top < 1) top = 1;
            free(levels);
        }
        float matte_max = logf(1.3f * top) - dl + 0.4f;
        for (long i = 0; i < n; i++) {
            if (final[i] || outside[i]) continue;
            float level = (logf(raw[0][i] + 1e-4f) + logf(raw[1][i] + 1e-4f) + logf(raw[2][i] + 1e-4f)) / 3;
            // (By its edge, what's in the sun is known: a spot of it in the middle of the shadow stays.)
            if (level < matte_max && !(by_edge && !apart[i])) final[i] = 1;
        }
        if (on_surface) for (long i = 0; i < n; i++) if (final[i]) apart[i] = 0;
        free(outside); free(queue);
    }
finish:
    out->gw = gw; out->gh = gh; out->cell = cell;
    out->shadow = final;
    out->apart = apart;
    apart = NULL;
    // (Not of one known by its edge: that must show itself a shadow, painted or not.)
    out->painted = lim != NULL && !by_edge;
    out->surface = on_surface;
    out->by_edge = by_edge;
    out->deeper = deeper;
    deeper = NULL;
    out->rough = by_color || out->painted;
    memcpy(out->d, d, sizeof(d));
    found = 1;
done:
    free(apart); free(deeper);
    free(mask); free(first); free(region);
    for (int ch = 0; ch < 3; ch++) { free(raw[ch]); free(c[ch]); }
    free(tmp); free(lum); free(black); free(lim);
    return found;
}

// MARK: What shade becomes in sun

/// For one channel: what a level in shade (log) becomes in sun, as a table over LUT_LO...LUT_HI. Through the
/// middles of the samples, level by level; never falling, never steeper than a plain brightening; carried on below
/// them at the texture's slope and above them at 1.
static void make_curve(const float *us, const float *ul, long n, float b, float *lut) {
    long *order = (long *)malloc(sizeof(long) * (size_t)n);
    float *sorted_s = (float *)malloc(sizeof(float) * (size_t)n), *sorted_l = (float *)malloc(sizeof(float) * (size_t)n);
    // (Sorted by the level in shade: an index sort, by way of a copy.)
    typedef struct { float s, l; } Pair;
    Pair *pairs = (Pair *)malloc(sizeof(Pair) * (size_t)n);
    for (long i = 0; i < n; i++) { pairs[i].s = us[i]; pairs[i].l = ul[i]; }
    qsort(pairs, (size_t)n, sizeof(Pair), cmp_float);      // (s is the first member)
    for (long i = 0; i < n; i++) { sorted_s[i] = pairs[i].s; sorted_l[i] = pairs[i].l; }
    free(pairs); free(order);
    int groups = clampi((int)(n / 60), 4, 14);
    float xs[16], ys[16];
    int k = 0;
    float *scratch = (float *)malloc(sizeof(float) * (size_t)n);
    for (int g = 0; g < groups; g++) {
        long a = n * g / groups, e = n * (g + 1) / groups;
        if (e <= a) continue;
        float x = sorted_s[a + (e - a) / 2];               // (already sorted: its middle)
        memcpy(scratch, sorted_l + a, sizeof(float) * (size_t)(e - a));
        float y = quantile(scratch, e - a, 0.5);
        if (k > 0 && x - xs[k - 1] <= 0.03f) continue;
        if (k > 0) y = clampf(y, ys[k - 1] + 0.3f * (x - xs[k - 1]), ys[k - 1] + 1.0f * (x - xs[k - 1]));
        xs[k] = x; ys[k] = y; k++;
    }
    free(scratch); free(sorted_s); free(sorted_l);
    for (int i = 0; i < LUT_N; i++) {
        float u = LUT_LO + (LUT_HI - LUT_LO) * (float)i / (LUT_N - 1);
        if (k == 0) { lut[i] = u; continue; }
        if (u <= xs[0]) lut[i] = ys[0] + b * (u - xs[0]);
        else if (u >= xs[k - 1]) lut[i] = ys[k - 1] + (u - xs[k - 1]);
        else {
            int j = 1;
            while (j < k - 1 && xs[j] < u) j++;
            float f = (u - xs[j - 1]) / (xs[j] - xs[j - 1]);
            lut[i] = ys[j - 1] + f * (ys[j] - ys[j - 1]);
        }
    }
}

static inline float curve_at(const float *lut, float u) {
    float at = (u - LUT_LO) / (LUT_HI - LUT_LO) * (LUT_N - 1);
    if (at <= 0) return lut[0] + (u - LUT_LO) * (lut[1] - lut[0]) / ((LUT_HI - LUT_LO) / (LUT_N - 1));
    if (at >= LUT_N - 1) return lut[LUT_N - 1] + (u - LUT_HI);
    int i = (int)at;
    float f = at - (float)i;
    return lut[i] * (1 - f) + lut[i + 1] * f;
}

// MARK: The plan (at the working size) and laying it on (at full size)

typedef struct {
    int w, h;
    float *off[3], *slope[3], *alpha, *guard;
    float bright;        // how bright the sunlit side gets (the top of its levels beside the edge)
    int by_edge;         // that surface is known by its edge
    int surface;         // it's one surface's shadow: nothing in it is lifted past what that is in the sun
    int mixed;           // the sunlit side beside it is several things, none of them half of it
    // On one surface: its hue in the sun (each channel's log less their mean), how bright what's lifted is about here
    // (the log's mean), how near another thing is and how near the shadow's edge (0...1), and how much of the shade's own speckle of color is kept.
    float *hue[3], *level, *beside, *edge, speckle, sure, above;
} Plan;

static void plan_free(Plan *p) {
    for (int ch = 0; ch < 3; ch++) { free(p->off[ch]); free(p->slope[ch]); }
    for (int ch = 0; ch < 3; ch++) free(p->hue[ch]);
    free(p->alpha); free(p->guard); free(p->level); free(p->beside); free(p->edge);
}

/// What the one surface a shadow was found on is in the sun, for `apply_row` to hold the lift to: `hue`, from the
/// sunlit side near by and from all of it further in; `level`, what the lift comes to round about, away from other
/// things; `beside`, how near those are; `edge`, how near the shadow's edge is. `um`, `u`: the picture's levels (log), smoothed and not; `D`: the distance
/// to the shadow's edge.
static void sunlit_surface(Plan *p, float *const um[3], float *const u[3], const uint8_t *other, const int16_t *D, int R, float bright, float *tmp) {
    int w = p->w, h = p->h;
    long n = (long)w * h, sunlit = 0, shaded = 0;
    uint8_t *sun = bnew(n), *lifted = bnew(n);
    float *v = fnew(n), *den = fnew(n), *some = fnew(n), least = logf(bright > EPS ? bright : EPS) - 1;
    uint16_t *away = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n);
    distance_to(other, w, h, 3 * R, away);
    for (long i = 0; i < n; i++) {
        sun[i] = D[i] >= R && away[i] > R / 2 && (um[0][i] + um[1][i] + um[2][i]) / 3 > least;
        lifted[i] = D[i] <= -R && away[i] > R;
        sunlit += sun[i]; shaded += lifted[i];
    }
    float all[3] = {0};
    long step = sunlit / 40000 + 1, k = 0, seen = 0;
    for (int ch = 0; ch < 3; ch++) {
        p->hue[ch] = fnew(n);
        k = 0; seen = 0;
        for (long i = 0; i < n; i++) if (sun[i] && seen++ % step == 0) some[k++] = um[ch][i] - (um[0][i] + um[1][i] + um[2][i]) / 3;
        all[ch] = quantile(some, k, 0.5);
        for (long i = 0; i < n; i++) v[i] = um[ch][i] - (um[0][i] + um[1][i] + um[2][i]) / 3;
        masked_mean(v, sun, w, h, 6 * R, p->hue[ch], den, tmp);
        for (long i = 0; i < n; i++) p->hue[ch][i] = all[ch] + (p->hue[ch][i] - all[ch]) * den[i] / (den[i] + 0.1f);
    }
    // A pattern's own colors, stripes or checks, aren't speckle: how far the sunlit side's are from its hue counts on
    // both sides, less what any plain cloth has.
    k = 0; seen = 0; step = sunlit / 40000 + 1;
    for (long i = 0; i < n; i++) {
        if (!sun[i] || seen++ % step != 0) continue;
        float mean = (u[0][i] + u[1][i] + u[2][i]) / 3, off = 0;
        for (int ch = 0; ch < 3; ch++) { float e = u[ch][i] - mean - p->hue[ch][i]; off += e * e; }
        some[k++] = sqrtf(off);
    }
    float own = fmaxf(quantile(some, k, 0.5) - 0.02f, 0), more = 0;
    // The speckle: how unlike in hue two pixels a little apart are, on each side; across and down, and the way it
    // differs less between the sides counts. (Stripes as wide as the two are apart are all unlike one way, and alike
    // the other.)
    // (A strip of shade no wider than that has no two that far apart across it, and says nothing that way.)
    p->speckle = 0.1f;
    int ways = 0;
    for (int way = 0; way < 2; way++) {
        int apart = R / 2;
        long next = way % 2 ? (long)apart * w : apart;
        float speck[2] = {0};
        long pairs[2] = {0};
        for (int side = 0; side < 2; side++) {
            const uint8_t *of = side ? lifted : sun;
            step = (side ? shaded : sunlit) / 40000 + 1; k = 0; seen = 0;
            for (long i = 0; i + next < n; i++) {
                if (!of[i] || !of[i + next] || (way % 2 == 0 && i % w + apart >= w) || seen++ % step != 0) continue;
                float e[3], mean = 0, off = 0;
                for (int ch = 0; ch < 3; ch++) { e[ch] = (side ? p->slope[ch][i] : 1) * (u[ch][i + next] - u[ch][i]); mean += e[ch] / 3; }
                for (int ch = 0; ch < 3; ch++) off += (e[ch] - mean) * (e[ch] - mean);
                some[k++] = sqrtf(off);
            }
            speck[side] = quantile(some, k, 0.5);
            pairs[side] = k;
        }
        if (pairs[0] < 50 || pairs[1] < 50) continue;
        float same = sqrtf((speck[0] * speck[0] + own * own + 1e-6f) / (speck[1] * speck[1] + own * own + 1e-6f));
        if (same > p->speckle) p->speckle = same < 1 ? same : 1;
        float extra = sqrtf(fmaxf(speck[1] * speck[1] - speck[0] * speck[0], 0));
        if (ways++ == 0 || extra < more) more = extra;
        TRACE("  on its surface: its speckle %.3f in the sun, %.3f lifted\n", speck[0], speck[1]);
    }
    // (And what's further off than the shade's speckle reaches is a color of the surface's own.)
    // (Never under 0.08: the small copy has averaged a big picture's finest noise away.)
    if (ways == 0) { p->speckle = 0.3f; more = 1; }
    p->sure = clampf(5 * more, 0.08f, 0.16f);
    TRACE("  on its surface: in the sun its hue is %.2f %.2f %.2f, its own colors %.3f off that; of the speckle %.2f is kept, all from %.3f\n",
          all[0], all[1], all[2], own, p->speckle, p->sure);
    // How bright what's lifted is.
    p->level = fnew(n); p->beside = fnew(n); p->edge = fnew(n);
    for (long i = 0; i < n; i++) {
        v[i] = 0;
        for (int ch = 0; ch < 3; ch++) v[i] += (lifted[i] ? p->off[ch][i] + p->slope[ch][i] * um[ch][i] : um[ch][i]) / 3;
        lifted[i] |= sun[i];
    }
    masked_mean(v, lifted, w, h, 2 * R, p->level, den, tmp);
    for (long i = 0; i < n; i++) {
        // (Far from any of it, how bright it gets in the sun.)
        float top = logf(bright > EPS ? bright : EPS);
        p->level[i] = den[i] > 1e-6f ? top + (p->level[i] - top) * den[i] / (den[i] + 0.01f) : top;
    }
    // How far above that its brighter parts are, stripes or the ridges of folds.
    step = (sunlit + shaded) / 40000 + 1; k = 0; seen = 0;
    for (long i = 0; i < n; i++) if (lifted[i] && seen++ % step == 0) some[k++] = v[i] - p->level[i];
    p->above = clampf(quantile(some, k, 0.8), 0, 0.5f);
    TRACE("  its brighter parts are %.2f above the level near by\n", p->above);
    for (long i = 0; i < n; i++) {
        p->beside[i] = 1 - smoothstep(0.5f * (float)R, 1.5f * (float)R, (float)away[i]);
        p->edge[i] = 1 - smoothstep((float)R, 1.5f * (float)R, (float)abs(D[i]));
    }
    // At another thing's edge a pixel is the surface as far as its hue, lifted, is the surface's: a beard's hairs
    // over the shirt aren't lifted with it; nor is what would come out far too bright. (A few pixels together, not one at a time: its speckle would show.)
    for (long i = 0; i < n; i++) {
        float mean = 0, off = 0, c[3];
        for (int ch = 0; ch < 3; ch++) { c[ch] = p->off[ch][i] + p->slope[ch][i] * um[ch][i]; mean += c[ch] / 3; }
        for (int ch = 0; ch < 3; ch++) off += (c[ch] - mean - p->hue[ch][i]) * (c[ch] - mean - p->hue[ch][i]);
        v[i] = D[i] < R ? fmaxf(smoothstep(0.15f, 0.4f, sqrtf(off)), smoothstep(p->above, p->above + 0.3f, mean - p->level[i])) : 0;
    }
    blur(v, tmp, w, h, 1);
    // (Not of a patch known by its edge, whose border with another thing is known too.)
    if (!p->by_edge) for (long i = 0; i < n; i++) p->alpha[i] *= 1 - p->beside[i] * v[i];
    free(sun); free(lifted); free(v); free(den); free(some); free(away);
}

/// Chessboard distance to the other side of `inside`'s edge, up to `reach`: negative inside. (-1 and 1 are the
/// pixels either side of the edge; beyond `reach`, -(reach + 1) and reach + 1.)
static void signed_distance(const uint8_t *inside, int w, int h, int reach, int16_t *D) {
    long n = (long)w * h;
    int far = reach + 1;
    int16_t *d = (int16_t *)malloc(sizeof(int16_t) * (size_t)n);
    for (int side = 0; side < 2; side++) {
        // Distance of each pixel on this side to the nearest pixel of the other.
        for (long i = 0; i < n; i++) d[i] = ((inside[i] != 0) == (side == 0)) ? (int16_t)far : 0;
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                long i = (long)y * w + x;
                int v = d[i];
                if (v == 0) continue;
                if (x > 0 && d[i - 1] + 1 < v) v = d[i - 1] + 1;
                if (y > 0) {
                    if (d[i - w] + 1 < v) v = d[i - w] + 1;
                    if (x > 0 && d[i - w - 1] + 1 < v) v = d[i - w - 1] + 1;
                    if (x + 1 < w && d[i - w + 1] + 1 < v) v = d[i - w + 1] + 1;
                }
                d[i] = (int16_t)v;
            }
        }
        for (int y = h - 1; y >= 0; y--) {
            for (int x = w - 1; x >= 0; x--) {
                long i = (long)y * w + x;
                int v = d[i];
                if (v == 0) continue;
                if (x + 1 < w && d[i + 1] + 1 < v) v = d[i + 1] + 1;
                if (y + 1 < h) {
                    if (d[i + w] + 1 < v) v = d[i + w] + 1;
                    if (x > 0 && d[i + w - 1] + 1 < v) v = d[i + w - 1] + 1;
                    if (x + 1 < w && d[i + w + 1] + 1 < v) v = d[i + w + 1] + 1;
                }
                d[i] = (int16_t)(v > far ? far : v);
            }
        }
        for (long i = 0; i < n; i++) if (d[i] != 0) D[i] = (int16_t)(side == 0 ? -d[i] : d[i]);
    }
    free(d);
}

static void upsample_plane(const float *a, int gw, int gh, int cell, float *out, int w, int h) {
    for (int y = 0; y < h; y++) {
        float fy = ((float)y + 0.5f) / (float)cell - 0.5f;
        int y0 = clampi((int)floorf(fy), 0, gh - 1), y1 = clampi(y0 + 1, 0, gh - 1);
        float ty = clampf(fy - (float)y0, 0, 1);
        for (int x = 0; x < w; x++) {
            float fx = ((float)x + 0.5f) / (float)cell - 0.5f;
            int x0 = clampi((int)floorf(fx), 0, gw - 1), x1 = clampi(x0 + 1, 0, gw - 1);
            float tx = clampf(fx - (float)x0, 0, 1);
            float top = a[(long)y0 * gw + x0] * (1 - tx) + a[(long)y0 * gw + x1] * tx;
            float bot = a[(long)y1 * gw + x0] * (1 - tx) + a[(long)y1 * gw + x1] * tx;
            out[(long)y * w + x] = top * (1 - ty) + bot * ty;
        }
    }
}

/// The edge of a shadow known by it: how much of the step each pixel is lifted by, from none in the sun to all of it
/// inside. Each pixel says itself how far from sun to shade it is, and each channel for itself: along a shadow's edge
/// skin is far redder than either side, as light comes through it, and there red is out of the shade before green and
/// blue. (Taken by distance, the steps of a slanting edge showed as a row of teeth.) Not far from what the edge has at
/// that distance, but where it's steepest: a vein or a fold beside the shadow isn't the shadow's. The step is the one
/// inside: the soft edge and the inside are lifted by one rule, and nothing shows where they meet. `shade`: the pixels in
/// the shadow; `cells`: those of its cells, more roughly; `other`: those of neither side, whose border with it is no edge of the light's.
static void edge_of_patch(Plan *p, float *const u[3], uint8_t *shade, const uint8_t *cells, uint8_t *other, const float d[3], int R, int cell) {
    int w = p->w, h = p->h;
    long n = (long)w * h;
    float *tmp = fnew(n), *level = fnew(n), *in = fnew(n), *out = fnew(n), *din = fnew(n), *dout = fnew(n);
    uint8_t *lit = bnew(n), *inside = bnew(n), *outside = bnew(n);
    uint16_t *to_sun = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n), *to_shade = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n);
    float *most[3];
    // Where the shadow ends at another thing, a hand held in front of it or a watch, the cells are a few pixels off, and
    // the lift would show as a bright rim on that: each pixel there goes to the side it's nearer to in color.
    {
        float *a[3], *b[3];
        distance_to(other, w, h, 3 * R, to_sun);
        distance_to(shade, w, h, 3 * R, to_shade);
        for (long i = 0; i < n; i++) { inside[i] = shade[i] && to_sun[i] > cell + 1; outside[i] = other[i] && to_shade[i] > cell + 1; }
        for (int ch = 0; ch < 3; ch++) {
            a[ch] = fnew(n); b[ch] = fnew(n);
            masked_mean(u[ch], inside, w, h, 3 * cell, a[ch], din, tmp);
            masked_mean(u[ch], outside, w, h, 3 * cell, b[ch], dout, tmp);
            // (What's between the two can't be brighter than both: the soft border of a dark gap between two arms, lifted
            // by the whole step, was a light line along the other arm.)
            most[ch] = fnew(n);
            for (long i = 0; i < n; i++) most[ch][i] = to_sun[i] <= 2 * cell && din[i] >= 0.02f && dout[i] >= 0.02f ? fmaxf(a[ch][i] + d[ch], b[ch][i]) + 0.05f : 1e6f;
        }
        for (long i = 0; i < n; i++) {
            if (!(shade[i] && to_sun[i] <= cell + 1) && !(other[i] && to_shade[i] <= cell + 1)) continue;
            if (din[i] < 0.02f || dout[i] < 0.02f) continue;
            float to_a = 0, to_b = 0, apart = 0;
            for (int ch = 0; ch < 3; ch++) {
                to_a += (u[ch][i] - a[ch][i]) * (u[ch][i] - a[ch][i]);
                to_b += (u[ch][i] - b[ch][i]) * (u[ch][i] - b[ch][i]);
                apart += (a[ch][i] - b[ch][i]) * (a[ch][i] - b[ch][i]);
            }
            if (apart < 0.3f * 0.3f) continue;
            // (And to the shade only if it's like it: a black strap beside a hand is nearer to dark skin than to the hand.)
            shade[i] = to_a < to_b && (shade[i] || to_a < 0.4f * 0.4f);
            other[i] = !shade[i];
        }
        for (int ch = 0; ch < 3; ch++) { free(a[ch]); free(b[ch]); }
    }
    // (What the finer edge left out of the shadow's own cells goes with what's nearer, the sunlit side or another thing.)
    for (long i = 0; i < n; i++) inside[i] = !cells[i] && !other[i];
    distance_to(inside, w, h, 3 * R, to_sun);
    distance_to(other, w, h, 3 * R, to_shade);
    for (long i = 0; i < n; i++) lit[i] = !shade[i] && !other[i] && (!cells[i] || to_sun[i] < to_shade[i]);
    distance_to(lit, w, h, 3 * R, to_sun);
    distance_to(shade, w, h, 3 * R, to_shade);
    for (long i = 0; i < n; i++) {
        inside[i] = shade[i] && to_sun[i] >= R && to_sun[i] < 3 * R;
        outside[i] = lit[i] && to_shade[i] >= R && to_shade[i] < 3 * R;
    }
    for (int ch = 0; ch < 3; ch++) {
        masked_mean(u[ch], inside, w, h, 2 * R, in, din, tmp);
        masked_mean(u[ch], outside, w, h, 2 * R, out, dout, tmp);
        memcpy(level, u[ch], sizeof(float) * (size_t)n);
        blur(level, tmp, w, h, 1);
        // (How much of the step the edge has at each distance: 0...2R - 1 from R inside it to R outside.)
        double sum[256] = {0};
        long of[256] = {0};
        for (int pass = 0; pass < 2; pass++) {
            for (long i = 0; i < n; i++) {
                int at = shade[i] ? -(int)to_sun[i] : lit[i] ? (int)to_shade[i] : R;
                if (at >= R || at <= -R || R > 127) continue;
                float sun = out[i], gap = out[i] - in[i];
                // (Where one side has none of it near by, the step is the whole edge's.)
                if (dout[i] <= 0.03f) sun = din[i] > 0.03f ? in[i] + d[ch] : u[ch][i] + (shade[i] ? d[ch] : 0);
                if (dout[i] <= 0.03f || din[i] <= 0.03f || gap < 0.4f * d[ch]) gap = d[ch];
                if (pass == 0) {
                    if (dout[i] > 0.03f && din[i] > 0.03f) { sum[at + R] += clampf((sun - level[i]) / gap, 0, 1); of[at + R]++; }
                    continue;
                }
                float middle = clampf(1.25f - (float)abs(at) / 4, 0, 1), along = of[at + R] > 0 ? (float)(sum[at + R] / (double)of[at + R]) : at < 0 ? 1 : 0;
                float may = 0.12f + 0.88f * middle, here = u[ch][i] + (1 - middle) * (level[i] - u[ch][i]);
                float share = clampf(clampf((sun - here) / gap, along - may, along + may), 0, 1);
                // (All of it, or none, by where the soft edge ends: what's dark or pale there is the thing's own.)
                share += smoothstep(0.35f * (float)R, 0.9f * (float)R, (float)abs(at)) * ((at < 0 ? 1.0f : 0.0f) - share);
                p->off[ch][i] *= share;
                p->slope[ch][i] = 1;
            }
        }
    }
    for (int ch = 0; ch < 3; ch++) {
        for (long i = 0; i < n; i++) if (shade[i]) p->off[ch][i] = fminf(p->off[ch][i], fmaxf(most[ch][i] - u[ch][i], 0));
        free(most[ch]);
    }
    // (At another thing's border the lift keeps to its own side.)
    for (long i = 0; i < n; i++) level[i] = !shade[i] && !lit[i] ? 1.0f : 0.0f;
    blur(level, tmp, w, h, 1);
    for (long i = 0; i < n; i++) {
        p->guard[i] = 0;
        // (Nor is anything left to lift by where nothing is: at full size it would come in between the pixels of this
        // copy, as a light line along the end of the soft edge.)
        if (lit[i] && to_shade[i] >= R) for (int ch = 0; ch < 3; ch++) { p->off[ch][i] = 0; p->slope[ch][i] = 1; }
        p->alpha[i] = shade[i] ? clampf(1 - 2 * level[i], 0, 1) : lit[i] && to_shade[i] < R ? clampf(((float)R - (float)to_shade[i]) / (float)cell, 0, 1) : 0;
    }
    free(tmp); free(level); free(in); free(out); free(din); free(dout); free(lit); free(inside); free(outside); free(to_sun); free(to_shade);
}

/// From the shadow found (on cells) to the plan: its edge found again pixel by pixel, the samples either side of
/// it, the curves, and what its soft edge takes. Returns 0, or 2 when there's nothing sunlit beside it to go by.
static int make_plan(float *const lin[3], int w, int h, const Found *found, float *transfer, int have_transfer, Plan *plan) {
    long n = (long)w * h;
    int S = w > h ? w : h, cell = found->cell, gw = found->gw, gh = found->gh;
    int R = (int)lround(S / 85.0);
    if (R < 4) R = 4;
    float *tmp = fnew(n), *t2 = fnew(n), *t3 = fnew(n), *t4 = fnew(n);
    int status = 0, mixed = 0;

    // The edge again, where the picture's light steps: between the levels either side of the cells' edge.
    uint8_t *S0 = bnew(n), *core_in = bnew(n), *core_out = bnew(n), *refined = bnew(n);
    // (The cells stop short of the right and bottom edges where the picture isn't a whole number of them: the
    // few pixels left over go with the last cell, or a shadow running off the picture would keep a dark rim there.)
    for (int y = 0; y < h; y++) {
        int gy = y / cell < gh ? y / cell : gh - 1;
        for (int x = 0; x < w; x++) {
            int gx = x / cell < gw ? x / cell : gw - 1;
            S0[(long)y * w + x] = found->shadow[(long)gy * gw + gx];
        }
    }
    float *lY = fnew(n);
    for (long i = 0; i < n; i++) lY[i] = LUM[0] * lin[0][i] + LUM[1] * lin[1][i] + LUM[2] * lin[2][i];
    blur(lY, tmp, w, h, S / 500.0);
    for (long i = 0; i < n; i++) lY[i] = logf(lY[i] + 1e-4f);
    // (A painted edge, or one told by color, is looked for twice as far from where the cells put it.)
    int snap = (found->rough ? 4 : found->surface ? 3 : 2) * cell;
    // Beside a surface left out as running on, the edge is that surface's end, not the light's: it says nothing
    // for the shadow or against it, and has no soft part to bring level.
    uint8_t *aside = bnew(n), *other = NULL, *clear_of = NULL;
    if (found->apart) {
        for (int y = 0; y < h; y++) {
            int gy = y / cell < gh ? y / cell : gh - 1;
            for (int x = 0; x < w; x++) {
                int gx = x / cell < gw ? x / cell : gw - 1;
                aside[(long)y * w + x] = found->apart[(long)gy * gw + gx];
            }
        }
        // (Of everything that isn't the one surface a shadow was found on, only what's close: on a sleeve or a
        // forearm there would be nothing left of the edge. Its light is no sunlit side either.)
        if (found->surface) {
            other = bnew(n);
            memcpy(other, aside, (size_t)n);
        }
        // (Of a patch known by its edge the pairs keep half as far from it: a cheek between a beard and a shirt had 18
        // left with a face's part a few pixels larger, and 200 with a smaller.)
        if (found->by_edge) {
            clear_of = bnew(n);
            memcpy(clear_of, aside, (size_t)n);
            morph(clear_of, w, h, (R + 1) / 2, 1);
        }
        morph(aside, w, h, found->surface ? R : snap + 2 * R, 1);
    }
    memcpy(core_in, S0, (size_t)n);
    morph(core_in, w, h, snap, 0);
    for (long i = 0; i < n; i++) core_out[i] = !S0[i];
    morph(core_out, w, h, snap, 0);
    masked_mean(lY, core_in, w, h, snap + cell, t2, t3, tmp);       // t2: shade level, t3: how much of it near
    {
        float *lit_level = fnew(n), *lit_near = fnew(n);
        masked_mean(lY, core_out, w, h, snap + cell, lit_level, lit_near, tmp);
        for (long i = 0; i < n; i++) {
            // (Only where the two sides differ: part of a shadow painted over has an edge that runs through the
            // shade, the same either side, and there the edge is where it was painted, not wherever the picture's
            // own darker and lighter things would put it.)
            int band = !core_in[i] && !core_out[i] && t3[i] > 0.02f && lit_near[i] > 0.02f && lit_level[i] - t2[i] > 0.25f;
            t4[i] = (band ? lY[i] < (t2[i] + lit_level[i]) / 2 : S0[i]) ? 1.0f : 0.0f;
        }
        if (found->surface) {
            // (Where the one surface ends at another thing, each pixel goes with the side whose color it's nearer:
            // the cells there are a mix of both, and a sleeve against a black top kept a dark rim.)
            float *shade = fnew(n), *thing = fnew(n), *v = fnew(n), *nearer = fnew(n);
            uint8_t *beyond = bnew(n);
            for (long i = 0; i < n; i++) beyond[i] = core_out[i] && other[i];
            for (int k = 0; k < 3; k++) {
                // (By their hues, and a third as much by how bright they are.)
                for (long i = 0; i < n; i++) {
                    float r = logf(lin[0][i] + 0.002f), g = logf(lin[1][i] + 0.002f), e = logf(lin[2][i] + 0.002f);
                    v[i] = k == 0 ? r - g : k == 1 ? e - g : (r + g + e) / 9;
                }
                blur(v, tmp, w, h, S / 500.0);
                masked_mean(v, core_in, w, h, snap + cell, shade, t3, tmp);
                masked_mean(v, beyond, w, h, snap + cell, thing, lit_near, tmp);
                for (long i = 0; i < n; i++) nearer[i] += (v[i] - shade[i]) * (v[i] - shade[i]) - (v[i] - thing[i]) * (v[i] - thing[i]);
            }
            for (long i = 0; i < n; i++) {
                if (aside[i] && !core_in[i] && !core_out[i] && t3[i] > 0.02f && lit_near[i] > 0.02f) t4[i] = nearer[i] < 0 ? 1.0f : 0.0f;
            }
            free(shade); free(thing); free(v); free(nearer); free(beyond);
        } else if (found->apart) {
            // (Where a surface was left out the two sides may be as dark as each other, a wall's foot and the
            // shaded ground before it, or the surface a little brighter and darkest where it ends: there the
            // edge is where the color changes, each pixel going with the side whose color it's nearer. Not
            // where the step is the light's own, which this way finds only deep.)
            float *hue[2], *in_hue[2], *out_hue[2];
            for (int k = 0; k < 2; k++) {
                hue[k] = fnew(n); in_hue[k] = fnew(n); out_hue[k] = fnew(n);
                for (long i = 0; i < n; i++) hue[k][i] = logf(lin[k ? 2 : 0][i] + 1e-4f) - logf(lin[1][i] + 1e-4f);
                blur(hue[k], tmp, w, h, S / 500.0);
                masked_mean(hue[k], core_in, w, h, snap + cell, in_hue[k], t3, tmp);
                masked_mean(hue[k], core_out, w, h, snap + cell, out_hue[k], lit_near, tmp);
            }
            for (long i = 0; i < n; i++) {
                if (!aside[i] || core_in[i] || core_out[i] || t3[i] <= 0.02f || lit_near[i] <= 0.02f || lit_level[i] - t2[i] > 1.0f) continue;
                float a0 = hue[0][i] - in_hue[0][i], a1 = hue[1][i] - in_hue[1][i], b0 = hue[0][i] - out_hue[0][i], b1 = hue[1][i] - out_hue[1][i];
                float c0 = in_hue[0][i] - out_hue[0][i], c1 = in_hue[1][i] - out_hue[1][i];
                if (c0 * c0 + c1 * c1 < 0.1f * 0.1f) continue;
                t4[i] = a0 * a0 + a1 * a1 < b0 * b0 + b1 * b1 ? 1.0f : 0.0f;
            }
            for (int k = 0; k < 2; k++) { free(hue[k]); free(in_hue[k]); free(out_hue[k]); }
        }
        free(lit_level); free(lit_near);
    }
    box(t4, tmp, w, h, 1);
    for (long i = 0; i < n; i++) refined[i] = t4[i] > 0.5f;
    free(lY); free(core_in); free(core_out);

    int16_t *D = (int16_t *)malloc(sizeof(int16_t) * (size_t)n);
    signed_distance(refined, w, h, R, D);

    // The picture's level either side of the edge, beyond its soft part.
    uint8_t *far_in = bnew(n), *far_out = bnew(n), *near = bnew(n);
    for (long i = 0; i < n; i++) near[i] = D[i] > -R;
    morph(near, w, h, 2 * cell, 1);
    for (long i = 0; i < n; i++) far_in[i] = D[i] <= -R && near[i];
    for (long i = 0; i < n; i++) near[i] = D[i] < R;
    morph(near, w, h, 2 * cell, 1);
    for (long i = 0; i < n; i++) far_out[i] = D[i] >= R && near[i] && !(other && other[i]);
    float *lr[3], *den_in = fnew(n), *den_out = fnew(n);
    for (int ch = 0; ch < 3; ch++) {
        lr[ch] = fnew(n);
        masked_mean(lin[ch], far_in, w, h, 6 * cell, t2, den_in, tmp);
        masked_mean(lin[ch], far_out, w, h, 6 * cell, t3, den_out, tmp);
        for (long i = 0; i < n; i++) lr[ch][i] = logf((t3[i] > 1e-5f ? t3[i] : 1e-5f) / (t2[i] > 1e-5f ? t2[i] : 1e-5f));
    }
    free(far_in); free(far_out);

    // The shadow's depth: the commonest step across the edge, where it has one. (Part of a shadow painted over has
    // an edge that runs through the shade for some of its length, with no step there to count: taken with the
    // rest, it halved the depth, and the lift with it. A tenth of the edge with a step is an edge to go by.)
    float d[3] = {found->d[0], found->d[1], found->d[2]};
    {
        long count = 0, stepped = 0;
        for (long i = 0; i < n; i++) {
            if (!(abs(D[i]) < R && !aside[i] && den_in[i] > 0.01f && den_out[i] > 0.01f)) continue;
            count++;
            stepped += lr[0][i] + lr[1][i] + lr[2][i] >= 0.9f;
        }
        int partly = stepped >= 200 && stepped * 10 >= count;
        if (count > 0) {
            long of = partly ? stepped : count;
            long step = of / 50000 + 1, k = 0, seen = 0;
            float *v = (float *)malloc(sizeof(float) * (size_t)(of / step + 2));
            float g0[3];
            for (int ch = 0; ch < 3; ch++) {
                k = 0; seen = 0;
                for (long i = 0; i < n; i++) {
                    if (!(abs(D[i]) < R && !aside[i] && den_in[i] > 0.01f && den_out[i] > 0.01f)) continue;
                    if (partly && lr[0][i] + lr[1][i] + lr[2][i] < 0.9f) continue;
                    if (seen++ % step == 0) v[k++] = lr[ch][i];
                }
                g0[ch] = quantile(v, k, 0.5);
            }
            free(v);
            double sum[3] = {0, 0, 0};
            long ok = 0;
            for (long i = 0; i < n; i++) {
                if (!(abs(D[i]) < R && !aside[i] && den_in[i] > 0.01f && den_out[i] > 0.01f)) continue;
                double e0 = lr[0][i] - g0[0], e1 = lr[1][i] - g0[1], e2 = lr[2][i] - g0[2];
                if (sqrt(e0 * e0 + e1 * e1 + e2 * e2) < 0.5) { sum[0] += lr[0][i]; sum[1] += lr[1][i]; sum[2] += lr[2][i]; ok++; }
            }
            for (int ch = 0; ch < 3; ch++) d[ch] = ok > 100 ? (float)(sum[ch] / (double)ok) : g0[ch];
            TRACE("  edge: %ld pixels, %ld of them with a step\n", count, stepped);
        } else if (!have_transfer) {
            status = 2;
        }
    }
    // (No step across the edge to speak of, as around a patch painted in the middle of a shadow: nothing sunlit
    // beside it to learn from. What an earlier shadow taught has to do.)
    int flat = (d[0] + d[1] + d[2]) / 3 < 0.3f;
    // (Or a thing standing in a shadow that's been lifted round it, painted over: its edge is the thing against
    // the lifted ground, one color against another, and nothing to learn a shadow from. `have_transfer` 2 says so.)
    int borrowed = have_transfer == 2 && transfer[3 * LUT_N + 6] > 0.5f;
    if (borrowed) { flat = 1; status = 0; }
    if (flat && have_transfer && transfer[3 * LUT_N + 6] > 0.5f) {
        for (int ch = 0; ch < 3; ch++) d[ch] = transfer[3 * LUT_N + 3 + ch];
    } else if (flat) {
        status = 2;
    }
    // (Found from a point, the step across the edge must still be a shadow's: every channel darker, blue least.)
    // (Nor is one channel many times deeper than another: that's one color against another, not light against shade.)
    if (!found->painted && !flat) {
        float least = fminf(d[0], fminf(d[1], d[2])), most = fmaxf(d[0], fmaxf(d[1], d[2]));
        if (least < 0.2f || d[0] < d[2] - 0.1f || least < 0.3f * most) status = 2;
    }
    // (By its edge: neither far deeper than a shadow gets nor of another color, see `sun_beside`. And bluer than the sun:
    // what lights it is the sky, so of its step blue's is less than red's, by a tenth and more on a photo's arms, cheek
    // and walls. A face in even light, indoors, has darker sides with an edge as soft, and there it's no less.)
    if (found->by_edge && !flat) {
        float mean = (d[0] + d[1] + d[2]) / 3;
        if (mean > 2.2f || fmaxf(d[0], fmaxf(d[1], d[2])) - fminf(d[0], fminf(d[1], d[2])) > 0.28f * mean || d[0] - d[2] < 0.05f * mean) status = 2;
    }
    float dlen = sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    if (dlen < 1e-3f) dlen = 1e-3f;
    float dn[3] = {d[0] / dlen, d[1] / dlen, d[2] / dlen};

    // log of the picture, its small local means and spreads
    float *u[3], *um[3], *sd[3];
    int r4 = R / 4 < 1 ? 1 : R / 4;
    for (int ch = 0; ch < 3; ch++) {
        u[ch] = fnew(n); um[ch] = fnew(n); sd[ch] = fnew(n);
        for (long i = 0; i < n; i++) { u[ch][i] = logf(lin[ch][i] + EPS); um[ch][i] = u[ch][i]; sd[ch][i] = u[ch][i] * u[ch][i]; }
        blur(um[ch], tmp, w, h, r4);
        blur(sd[ch], tmp, w, h, r4);
        for (long i = 0; i < n; i++) {
            float var = sd[ch][i] - um[ch][i] * um[ch][i];
            sd[ch][i] = sqrtf(var > 1e-6f ? var : 1e-6f);
        }
    }

    // Samples of the same surface in shade and in sun: points a little inside the edge with the points as far
    // outside it, straight across; kept where the step between them is the shadow's own color.
    enum { MAX_SAMPLES = 20000 };
    float *e_pos = (float *)malloc(sizeof(float) * 2 * MAX_SAMPLES);
    float *e_us = (float *)malloc(sizeof(float) * 3 * MAX_SAMPLES), *e_ul = (float *)malloc(sizeof(float) * 3 * MAX_SAMPLES);
    float *e_ratio = (float *)malloc(sizeof(float) * 3 * MAX_SAMPLES);
    long samples = 0, tried = 0, agreed = 0;
    enum { MAX_TRIED = 20000 };
    float *shade_level = (float *)malloc(sizeof(float) * MAX_TRIED), *sun_level = (float *)malloc(sizeof(float) * MAX_TRIED);
    if (status == 0 && !flat) {
        for (long i = 0; i < n; i++) t2[i] = (float)D[i];
        blur(t2, tmp, w, h, R / 2 < 1 ? 1 : R / 2);
        long candidates = 0;
        const uint8_t *off = clear_of ? clear_of : aside;
        for (long i = 0; i < n; i++) candidates += D[i] <= -(R + 1) / 2 && D[i] >= -R && !off[i];
        long step = candidates / 6000 + 1, seen = 0;
        // (Nearer to it on a patch known by its edge: a cheek has no more than a few of them to its side.)
        const float reaches[3] = {found->by_edge ? 2.0f : 2.5f, found->by_edge ? 2.5f : 3.5f, found->by_edge ? 3.5f : 5.0f};
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                long i = (long)y * w + x;
                if (!(D[i] <= -(R + 1) / 2 && D[i] >= -R) || off[i]) continue;
                if (seen++ % step != 0) continue;
                float gx = (t2[(long)y * w + clampi(x + 1, 0, w - 1)] - t2[(long)y * w + clampi(x - 1, 0, w - 1)]) / (x > 0 && x < w - 1 ? 2.0f : 1.0f);
                float gy = (t2[(long)clampi(y + 1, 0, h - 1) * w + x] - t2[(long)clampi(y - 1, 0, h - 1) * w + x]) / (y > 0 && y < h - 1 ? 2.0f : 1.0f);
                float len = sqrtf(gx * gx + gy * gy);
                if (len <= 0.2f) continue;
                float nx = gx / len, ny = gy / len;                 // toward the sun
                for (int k = 0; k < 3 && samples < MAX_SAMPLES; k++) {
                    int qx = (int)lroundf((float)x + nx * reaches[k] * (float)R), qy = (int)lroundf((float)y + ny * reaches[k] * (float)R);
                    int px = (int)lroundf((float)x - nx * (reaches[k] - 2) * (float)R), py = (int)lroundf((float)y - ny * (reaches[k] - 2) * (float)R);
                    if (qx < 0 || qy < 0 || qx >= w || qy >= h || px < 0 || py < 0 || px >= w || py >= h) continue;
                    long q = (long)qy * w + qx, p = (long)py * w + px;
                    if (D[q] < R || D[p] > -(R + 1) / 2 || off[q]) continue;
                    tried++;
                    float st[3] = {um[0][q] - um[0][p], um[1][q] - um[1][p], um[2][q] - um[2][p]};
                    if (tried <= MAX_TRIED) {
                        shade_level[tried - 1] = (um[0][p] + um[1][p] + um[2][p]) / 3;
                        sun_level[tried - 1] = (um[0][q] + um[1][q] + um[2][q]) / 3;
                    }
                    float mag = st[0] * dn[0] + st[1] * dn[1] + st[2] * dn[2];
                    float slen = sqrtf(st[0] * st[0] + st[1] * st[1] + st[2] * st[2]) + 1e-6f;
                    if (mag / slen <= 0.94f || mag <= 0.4f * dlen || mag >= 1.5f * dlen) continue;
                    agreed++;
                    // (And of a texture not too unlike: a smooth wall beside rough paving is another surface, however
                    // alike their colors. Shade's texture is often the stronger, a camera's tone curve being steep
                    // in the dark: two or three times is usual.)
                    float rough = (sd[0][q] + sd[1][q] + sd[2][q]) / (sd[0][p] + sd[1][p] + sd[2][p] + 1e-4f);
                    if (rough < 0.12f || rough > 3.0f) continue;
                    e_pos[samples * 2] = (float)px; e_pos[samples * 2 + 1] = (float)py;
                    for (int ch = 0; ch < 3; ch++) {
                        e_us[samples * 3 + ch] = um[ch][p]; e_ul[samples * 3 + ch] = um[ch][q];
                        e_ratio[samples * 3 + ch] = sd[ch][q] / (sd[ch][p] > 1e-3f ? sd[ch][p] : 1e-3f);
                    }
                    samples++;
                }
            }
        }
    }

    // What shade becomes in sun: a curve per channel, and how much flatter the sunlit texture is.
    float *luts = transfer, *b = transfer + 3 * LUT_N, *kept_d = transfer + 3 * LUT_N + 3;
    int learned = samples >= 50;
    // (Found from a point, a shadow must show itself. Its edge has the same things either side of it, so the two
    // sides' levels are spread about as widely (dark rock against snow, or flowers against the sky, are not); a
    // fair part of the pairs across it agree on its color; and (below) most of its edge is the light's own. Less,
    // and what was found is something else that's dark.)
    transfer[3 * LUT_N + 7] = tried > 0 ? (float)agreed / (float)tried : 0;      // (for looking at: how many pairs agreed)
    float spread = 1;
    if (tried > 20) {
        // (Between the quarters of each side's levels, so that a lamp or a white sign beside the edge doesn't count
        // for more than its share.)
        long k = tried < MAX_TRIED ? tried : MAX_TRIED;
        float in_shade = (quantile(shade_level, k, 0.75) - quantile(shade_level, k, 0.25)) / 1.35f;
        float in_sun = (quantile(sun_level, k, 0.75) - quantile(sun_level, k, 0.25)) / 1.35f;
        spread = (in_sun + 0.1f) / (in_shade + 0.1f);
        TRACE("  the levels beside the edge are spread %.2f in the sun, %.2f in the shade\n", in_sun, in_shade);
    }
    // How bright the sunlit side gets: what a lifted thing is measured against to tell a lamp or a reflection from
    // a matte thing in shade. (From an earlier lift's, where this one has nothing sunlit beside it.)
    float bright = tried > 20 ? expf(quantile(sun_level, tried < MAX_TRIED ? tried : MAX_TRIED, 0.98)) : 0;
    if (bright <= 0 && have_transfer && transfer[3 * LUT_N + 10] > 0) bright = transfer[3 * LUT_N + 10];
    free(shade_level); free(sun_level);
    transfer[3 * LUT_N + 9] = spread;                                             // (for looking at, too)
    TRACE("  final step %.2f %.2f %.2f%s; pairs tried %ld agreed %ld kept %ld; spread of the sun's side to the shade's %.2f\n", d[0], d[1], d[2],
          status ? " (not a shadow's)" : "", tried, agreed, samples, spread);
    if (!found->painted && (samples < 50 || (float)agreed < 0.4f * (float)tried || (!found->by_edge && (spread < 0.5f || spread > 3.0f)))) { status = 2; goto cleanup_early; }
    // (On one surface alone the pairs must agree far better: there's nothing but the surface and the light in them. A
    // shirt's shadow has 95 in 100 agree; clouds, foliage and a road from half to seven in ten.)
    if (found->surface && ((float)agreed < 0.75f * (float)tried || spread < (found->by_edge ? 0.35f : 0.6f) || spread > (found->by_edge ? 2.5f : 1.7f))) { status = 2; goto cleanup_early; }
    if (learned) {
        float *col = (float *)malloc(sizeof(float) * (size_t)samples), *cs = (float *)malloc(sizeof(float) * (size_t)samples), *cl = (float *)malloc(sizeof(float) * (size_t)samples);
        // How much flatter the sunlit side's texture is: one figure for all three channels (each its own would tint
        // the texture: its dark joints one way, its highlights the other), and not below two thirds: the pairs put
        // it lower in deep shade than looks right, and a lift left a little crisp passes where a hazy one doesn't.
        for (long i = 0; i < samples; i++) col[i] = (e_ratio[i * 3] + e_ratio[i * 3 + 1] + e_ratio[i * 3 + 2]) / 3;
        float flatter = clampf(quantile(col, samples, 0.5), 0.65f, 1.0f);
        TRACE("  the sunlit side's texture: %.2f of the shade's by the pairs, taken as %.2f\n", quantile(col, samples, 0.5), flatter);
        for (int ch = 0; ch < 3; ch++) {
            for (long i = 0; i < samples; i++) { cs[i] = e_us[i * 3 + ch]; cl[i] = e_ul[i * 3 + ch]; }
            b[ch] = flatter;
            make_curve(cs, cl, samples, b[ch], luts + ch * LUT_N);
            // (A patch known by its edge is one thing, and rounded as often as not: it's the light that differs, by so
            // much, and its own shading is to stay. A curve through the pairs would flatten it to the sun's level.)
            if (found->by_edge) {
                b[ch] = 1;
                for (int i = 0; i < LUT_N; i++) luts[ch * LUT_N + i] = LUT_LO + (LUT_HI - LUT_LO) * (float)i / (LUT_N - 1) + d[ch];
            }
            kept_d[ch] = d[ch];
        }
        free(col); free(cs); free(cl);
        transfer[3 * LUT_N + 6] = 1;
        transfer[3 * LUT_N + 10] = bright;
    } else if (have_transfer && transfer[3 * LUT_N + 6] > 0.5f) {
        // (Nothing to learn from here: what an earlier shadow in this picture taught.)
        status = 0;
    } else if (status == 0) {
        // No pairs, but a depth: a plain brightening by it.
        for (int ch = 0; ch < 3; ch++) {
            b[ch] = 1;
            kept_d[ch] = d[ch];
            for (int i = 0; i < LUT_N; i++) luts[ch * LUT_N + i] = LUT_LO + (LUT_HI - LUT_LO) * (float)i / (LUT_N - 1) + d[ch];
        }
        transfer[3 * LUT_N + 6] = 0;
    }
    if (status != 0) goto cleanup_early;

    // What the curves leave over at each sample (a wall's shade is shallower than the ground's), averaged over the
    // samples near each cell.
    long gn = (long)gw * gh;
    float *resid[3];
    for (int ch = 0; ch < 3; ch++) resid[ch] = fnew(gn);
    if (learned) {
        long use = samples > 500 ? 500 : samples, stride = samples / use;
        float *rp = (float *)malloc(sizeof(float) * 2 * (size_t)use), *rr = (float *)malloc(sizeof(float) * 3 * (size_t)use);
        for (long k = 0; k < use; k++) {
            long i = k * stride;
            rp[k * 2] = e_pos[i * 2]; rp[k * 2 + 1] = e_pos[i * 2 + 1];
            for (int ch = 0; ch < 3; ch++) rr[k * 3 + ch] = e_ul[i * 3 + ch] - curve_at(luts + ch * LUT_N, e_us[i * 3 + ch]);
        }
        float sp = (float)S / 10.0f, inv = 1.0f / (2 * sp * sp), inv_far = 1.0f / (2 * 16 * sp * sp);
        float *dist = (float *)malloc(sizeof(float) * (size_t)use);
        for (int gy = 0; gy < gh; gy++) {
            for (int gx = 0; gx < gw; gx++) {
                float cx = ((float)gx + 0.5f) * (float)cell, cy = ((float)gy + 0.5f) * (float)cell;
                float dmin = 1e30f;
                for (long k = 0; k < use; k++) {
                    float ex = cx - rp[k * 2], ey = cy - rp[k * 2 + 1];
                    dist[k] = ex * ex + ey * ey;
                    if (dist[k] < dmin) dmin = dist[k];
                }
                double sum[3] = {0, 0, 0}, wsum = 0;
                for (long k = 0; k < use; k++) {
                    float arg = (dist[k] - dmin) * inv;
                    if (arg > 12) continue;
                    float wt = expf(-arg);
                    wsum += wt;
                    sum[0] += wt * rr[k * 3]; sum[1] += wt * rr[k * 3 + 1]; sum[2] += wt * rr[k * 3 + 2];
                }
                float nearw = expf(-dmin * inv_far);
                for (int ch = 0; ch < 3; ch++) resid[ch][(long)gy * gw + gx] = (float)(sum[ch] / (wsum > 1e-9 ? wsum : 1e-9)) * nearw;
            }
        }
        free(rp); free(rr); free(dist);
        float *gt = fnew(gn);
        for (int ch = 0; ch < 3; ch++) box(resid[ch], gt, gw, gh, 2);
        free(gt);
    }

    // The shade isn't lit alike all over: deep in a shadow less of the sky and of the sunlit ground reaches it than
    // at its edge, where the curves were learned, so the same paving lifted by them comes out a different color
    // (bluer, usually) far from the edge. Where one surface makes up most of the sunlit side of the edge (paving,
    // grass, sand, a wall), that surface is followed across the shadow: wherever it shows, lifted, it's to be the
    // color it is in the sun, and what it's off by there, smoothed wide, is taken off everything near (the light
    // is what drifted, and it lit the things standing there too). A busy edge has no one surface to follow: left.
#ifdef IV_SHADOW_LAB
    if (learned && samples >= 200 && !getenv("IV_SHADOW_NODRIFT")) {
#else
    if (learned && samples >= 200) {
#endif
        // The commonest color on the sunlit side of the samples, and how many of them are it.
        enum { B = 36, BINS = B * B * B };
        const float lo = -6.3f, width = 0.2f;
        float *hist = fnew(BINS);
        for (long i = 0; i < samples; i++) {
            int b0 = clampi((int)((e_ul[i * 3] - lo) / width), 0, B - 1), b1 = clampi((int)((e_ul[i * 3 + 1] - lo) / width), 0, B - 1);
            int b2 = clampi((int)((e_ul[i * 3 + 2] - lo) / width), 0, B - 1);
            hist[(b0 * B + b1) * B + b2] += 1;
        }
        int best = 0;
        for (int i = 1; i < BINS; i++) if (hist[i] > hist[best]) best = i;
        free(hist);
        float target[3] = {lo + ((float)(best / (B * B)) + 0.5f) * width, lo + ((float)((best / B) % B) + 0.5f) * width, lo + ((float)(best % B) + 0.5f) * width};
        long of_it = 0;
        for (int it = 0; it < 3; it++) {
            double sum[3] = {0, 0, 0};
            of_it = 0;
            for (long i = 0; i < samples; i++) {
                float e0 = e_ul[i * 3] - target[0], e1 = e_ul[i * 3 + 1] - target[1], e2 = e_ul[i * 3 + 2] - target[2];
                if (e0 * e0 + e1 * e1 + e2 * e2 < 0.35f * 0.35f) { sum[0] += e_ul[i * 3]; sum[1] += e_ul[i * 3 + 1]; sum[2] += e_ul[i * 3 + 2]; of_it++; }
            }
            if (of_it < 20) break;
            for (int ch = 0; ch < 3; ch++) target[ch] = (float)(sum[ch] / (double)of_it);
        }
        mixed = of_it * 2 < samples;
        TRACE("  the sunlit side's commonest color %.2f %.2f %.2f: %ld of %ld samples\n", target[0], target[1], target[2], of_it, samples);
        if (of_it * 2 >= samples) {
            // Each cell of the shadow, lifted as planned (its middle's level through the curves, with what's left over).
            float *lifted[3], *drift[3], *weight = fnew(gn), *gt = fnew(gn);
            uint8_t *inside = bnew(gn);
            float *deep = fnew(gn);
            for (int ch = 0; ch < 3; ch++) { lifted[ch] = fnew(gn); drift[ch] = fnew(gn); }
            for (int gy = 0; gy < gh; gy++) {
                for (int gx = 0; gx < gw; gx++) {
                    long g = (long)gy * gw + gx;
                    int cx = clampi(gx * cell + cell / 2, 0, w - 1), cy = clampi(gy * cell + cell / 2, 0, h - 1);
                    long i = (long)cy * w + cx;
                    inside[g] = D[i] <= -R;
                    for (int ch = 0; ch < 3; ch++) lifted[ch][g] = curve_at(luts + ch * LUT_N, um[ch][i]) + resid[ch][g];
                }
            }
            // (Nothing near the edge, which is brought to the sunlit side's level its own way: from there in, over
            // twice the soft edge's width, more and more.)
            {
                uint16_t *far_in = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)gn);
                uint8_t *out_of_it = bnew(gn);
                for (long g = 0; g < gn; g++) out_of_it[g] = !inside[g];
                distance_to(out_of_it, gw, gh, gw + gh, far_in);
                for (long g = 0; g < gn; g++) deep[g] = smoothstep(0, 2 * (float)R / (float)cell, (float)far_in[g]);
                free(far_in); free(out_of_it);
            }
            static const float reach[3] = {0.5f, 0.4f, 0.35f};
            int wide = gw > gh ? gw / 10 : gh / 10;
            if (wide < 4) wide = 4;
            for (int round = 0; round < 3; round++) {
                memset(weight, 0, sizeof(float) * (size_t)gn);
                float *off_by[3] = {fnew(gn), fnew(gn), fnew(gn)};
                for (long g = 0; g < gn; g++) {
                    if (!inside[g]) continue;
                    float e0 = lifted[0][g] - drift[0][g] - target[0], e1 = lifted[1][g] - drift[1][g] - target[1], e2 = lifted[2][g] - drift[2][g] - target[2];
                    if (e0 * e0 + e1 * e1 + e2 * e2 >= reach[round] * reach[round]) continue;
                    weight[g] = 1;
                    for (int ch = 0; ch < 3; ch++) off_by[ch][g] = lifted[ch][g] - target[ch];
                }
                box(weight, gt, gw, gh, wide);
                box(weight, gt, gw, gh, wide);
                for (int ch = 0; ch < 3; ch++) {
                    box(off_by[ch], gt, gw, gh, wide);
                    box(off_by[ch], gt, gw, gh, wide);
                    // (Where little of the surface shows nearby, less is made of it.)
                    for (long g = 0; g < gn; g++) drift[ch][g] = clampf(off_by[ch][g] / (weight[g] > 0.08f ? weight[g] : 0.08f), -0.7f, 0.7f);
                    free(off_by[ch]);
                }
            }
            double most = 0;
            for (long g = 0; g < gn; g++) {
                for (int ch = 0; ch < 3; ch++) {
                    float take = drift[ch][g] * deep[g];
                    resid[ch][g] -= take;
                    if (fabsf(take) > most) most = fabsf(take);
                }
            }
            TRACE("  the shade's light drifts by up to %.2f across the shadow\n", most);
            for (int ch = 0; ch < 3; ch++) { free(lifted[ch]); free(drift[ch]); }
            free(weight); free(gt); free(inside); free(deep);
        }
    }

    // The plan inside the shadow: the level's curve, what's left over, and the texture at its slope.
    plan->w = w; plan->h = h;
    plan->bright = bright;
    plan->surface = found->surface;
    plan->by_edge = found->by_edge;
    plan->mixed = mixed;
    plan->alpha = fnew(n); plan->guard = fnew(n);
    for (int ch = 0; ch < 3; ch++) {
        plan->off[ch] = fnew(n); plan->slope[ch] = fnew(n);
        upsample_plane(resid[ch], gw, gh, cell, t3, w, h);
        const float *lut = luts + ch * LUT_N;
        for (long i = 0; i < n; i++) {
            if (D[i] < R || found->by_edge) {
                plan->off[ch][i] = curve_at(lut, um[ch][i]) + t3[i] - b[ch] * um[ch][i];
                plan->slope[ch][i] = b[ch];
            } else {
                plan->off[ch][i] = 0; plan->slope[ch][i] = 1;
            }
        }
        free(resid[ch]);
    }

    // The soft edge, where it's the light's own (the far sides' step is the shadow's color): at each distance from
    // the edge, the picture's level (averaged along it) brought to the sunlit side's, its texture eased from the
    // shade's slope to none.
    {
        uint8_t *soft = bnew(n), *sel = bnew(n), *inside = bnew(n), *outside = bnew(n);
        long any = 0, colored = 0;
        // (The far sides' texture: how rough each is, near the edge.)
        float *rough_in = fnew(n), *rough_out = fnew(n);
        for (long i = 0; i < n; i++) t4[i] = sd[0][i] + sd[1][i] + sd[2][i];
        for (long i = 0; i < n; i++) sel[i] = D[i] <= -R;
        masked_mean(t4, sel, w, h, 6 * cell, rough_in, t2, tmp);
        for (long i = 0; i < n; i++) sel[i] = D[i] >= R;
        masked_mean(t4, sel, w, h, 6 * cell, rough_out, t2, tmp);
        for (long i = 0; i < n; i++) {
            // (On one surface, a strip of shade too narrow to have a side beyond its soft part has the whole step.
            // That's taken for granted, so it says nothing for this being a shadow: it isn't counted.)
            int granted = found->surface && abs(D[i]) < R && den_in[i] <= 0.01f;
            if (granted) {
                for (int ch = 0; ch < 3; ch++) lr[ch][i] = d[ch];
                den_in[i] = 1;
            }
            if (abs(D[i]) >= R || aside[i] || den_in[i] <= 0.01f || den_out[i] <= 0.01f) continue;
            float mag = lr[0][i] * dn[0] + lr[1][i] * dn[1] + lr[2][i] * dn[2];
            float len = sqrtf(lr[0][i] * lr[0][i] + lr[1][i] * lr[1][i] + lr[2][i] * lr[2][i]) + 1e-6f;
            float rough = rough_out[i] / (rough_in[i] + 1e-4f);
            int color = mag / len > 0.94f && mag > 0.4f * dlen && mag < 1.5f * dlen;
            colored += color && !granted;
            // (A borrowed lift has no soft edge of the light's to bring level: what's beside it is another thing.)
            soft[i] = !borrowed && color && (found->surface || (rough > 0.12f && rough < 3.0f));
            any += soft[i];
        }
        free(rough_in); free(rough_out);
        {
            long edge = 0;
            for (long i = 0; i < n; i++) edge += abs(D[i]) < R && !aside[i];
            transfer[3 * LUT_N + 8] = edge > 0 ? (float)colored / (float)edge : 0;      // (how much of the edge is the light's own)
            TRACE("  edge %ld, the light's own %ld\n", edge, colored);
            if (!found->painted && (float)colored < (found->surface ? 0.63f : found->rough ? 0.6f : 0.5f) * (float)edge) status = 2;
        }
        float *m_sharp = fnew(n);
        for (long i = 0; i < n; i++) m_sharp[i] = refined[i] ? 1.0f : 0.0f;
        blur(m_sharp, tmp, w, h, 1);
        if (any > 0 && !found->by_edge) {
            for (long i = 0; i < n; i++) near[i] = D[i] > -R;
            morph(near, w, h, 3 * R, 1);
            for (long i = 0; i < n; i++) inside[i] = D[i] <= -R && near[i];
            for (long i = 0; i < n; i++) near[i] = D[i] < R;
            morph(near, w, h, 3 * R, 1);
            for (long i = 0; i < n; i++) outside[i] = D[i] >= R && near[i] && !(other && other[i]);
            float *ms[3], *ml[3], *P[3], *ds = fnew(n), *dlit = fnew(n), *frac = fnew(n);
            for (int ch = 0; ch < 3; ch++) {
                ms[ch] = fnew(n); ml[ch] = fnew(n); P[ch] = fnew(n);
                masked_mean(u[ch], inside, w, h, 2 * R, ms[ch], ds, tmp);
                masked_mean(u[ch], outside, w, h, 2 * R, ml[ch], dlit, tmp);
                if (found->surface) for (long i = 0; i < n; i++) if (ds[i] <= 0.03f) ms[ch][i] = ml[ch][i] - d[ch];
            }
            if (found->surface) for (long i = 0; i < n; i++) if (ds[i] <= 0.03f) ds[i] = 1;
            // An edge of the shadow's color isn't always the light's. A sunlit thing standing or lying in the shadow
            // (an animal's head, a post, a rail) has an outline against the shade behind it that's as deep a step,
            // with nothing along it the same either side. Brought level like a soft edge, the ground beside it
            // takes the thing's color in a band as wide as the soft edge, and the thing itself is lit a second
            // time. Two things together tell such an outline from the light's edge: the sunlit side is only a
            // patch, no wider than six of the soft edge's halves, and the step is sharp, a few pixels from shade
            // to sun (its height over its slope where it's crossed). A shadow's edge across a patch of light is
            // seldom that sharp; where it is, it's treated the same, and a thin line can show along it. There the
            // edge is a plain one: the shade lifted as planned up to it, and nothing done beyond it.
            uint8_t *outline = bnew(n);
            {
                uint8_t *wide = bnew(n);
                for (long i = 0; i < n; i++) wide[i] = !refined[i];
                morph(wide, w, h, 3 * R, 0);
                morph(wide, w, h, 4 * R + 1, 1);
                float *slope = fnew(n), *weight = fnew(n);
                for (long i = 0; i < n; i++) t2[i] = LUM[0] * lin[0][i] + LUM[1] * lin[1][i] + LUM[2] * lin[2][i];
                for (int y = 1; y < h - 1; y++) {
                    for (int x = 1; x < w - 1; x++) {
                        long i = (long)y * w + x;
                        if (abs(D[i]) > 2) continue;
                        float gx = (t2[i + 1] - t2[i - 1]) / 2, gy = (t2[i + w] - t2[i - w]) / 2;
                        float lit = LUM[0] * expf(ml[0][i]) + LUM[1] * expf(ml[1][i]) + LUM[2] * expf(ml[2][i]);
                        float shade = LUM[0] * expf(ms[0][i]) + LUM[1] * expf(ms[1][i]) + LUM[2] * expf(ms[2][i]);
                        if (lit - shade < 1e-4f) continue;
                        // (Weighted by itself: the steepest part of the step is what counts.)
                        float g = sqrtf(gx * gx + gy * gy) / (lit - shade);
                        slope[i] = g * g; weight[i] = g;
                    }
                }
                blur(slope, tmp, w, h, R / 2 < 1 ? 1 : R / 2);
                blur(weight, tmp, w, h, R / 2 < 1 ? 1 : R / 2);
                float sharp = fmaxf(3.5f, (float)S / 290.0f);
                long of = 0, outlines = 0;
                for (long i = 0; i < n; i++) {
                    int edge = soft[i] && ds[i] > 0.03f && dlit[i] > 0.03f;
                    t2[i] = edge ? 1.0f : 0.0f;
                    t4[i] = edge && !wide[i] && weight[i] > 1e-5f && slope[i] * sharp > weight[i] ? 1.0f : 0.0f;
                }
                // (A stretch of the edge at a time, not pixel by pixel.)
                blur(t4, tmp, w, h, R);
                blur(t2, tmp, w, h, R);
                for (long i = 0; i < n; i++) {
                    if (!(soft[i] && ds[i] > 0.03f && dlit[i] > 0.03f)) continue;
                    // (On one surface a sunlit thing is another thing, and known for one: the edge is the light's.)
                    outline[i] = !found->surface && t4[i] > 0.5f * t2[i];
                    of++; outlines += outline[i];
                }
                TRACE("  soft edge: %ld pixels, %ld of them a sunlit thing's outline\n", of, outlines);
                (void)of; (void)outlines;
                free(wide); free(slope); free(weight);
            }
            for (int bin = -R + 1; bin < R; bin++) {
                if (bin == 0) continue;
                long count = 0;
                for (long i = 0; i < n; i++) { sel[i] = D[i] == bin && !(other && other[i]); count += sel[i]; }
                if (count == 0) continue;
                for (long i = 0; i < n; i++) t3[i] = sel[i] ? 1.0f : 0.0f;
                blur(t3, tmp, w, h, 6 * cell);
                for (int ch = 0; ch < 3; ch++) {
                    for (long i = 0; i < n; i++) t2[i] = sel[i] ? u[ch][i] : 0;
                    blur(t2, tmp, w, h, 6 * cell);
                    for (long i = 0; i < n; i++) if (sel[i]) P[ch][i] = t2[i] / (t3[i] > 1e-6f ? t3[i] : 1e-6f);
                }
                if (!found->surface) continue;
                // (On one surface it's how far from sun to shade that's the same along the edge, not the level: a
                // sleeve is far darker round its side than in front, and brought to one level, the front of it came
                // out brighter than the sun and the cloth beside it darker than it was.)
                for (long i = 0; i < n; i++) {
                    t3[i] = t2[i] = 0;
                    if (!sel[i]) continue;
                    for (int ch = 0; ch < 3; ch++) {
                        float gap = ml[ch][i] - ms[ch][i];
                        if (gap < 0.2f) continue;
                        t2[i] += clampf(ml[ch][i] - u[ch][i], -0.5f * gap, 1.5f * gap); t3[i] += gap;
                    }
                }
                // (Over a short stretch: the edge wanders, and over a long one a dark line was left where it did.)
                blur(t2, tmp, w, h, 0.75 * cell);
                blur(t3, tmp, w, h, 0.75 * cell);
                for (long i = 0; i < n; i++) {
                    if (!sel[i]) continue;
                    float share = t3[i] > 1e-6f ? clampf(t2[i] / t3[i], 0, 1) : (bin < 0 ? 1.0f : 0.0f);
                    for (int ch = 0; ch < 3; ch++) P[ch][i] = ml[ch][i] - share * (ml[ch][i] - ms[ch][i]);
                }
            }
            float ramp = 0.35f * (float)R < 1 ? 1 : 0.35f * (float)R;
            // (On a shadow found on one surface, the soft edge gives way to the plain one little by little where it
            // ends, near another thing or where the step isn't the light's: the two meet in a visible corner
            // otherwise.)
            float *ease = NULL;
            if (other) {
                uint16_t *to_other = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n);
                distance_to(other, w, h, 3 * R, to_other);
                ease = fnew(n);
                for (long i = 0; i < n; i++) ease[i] = (soft[i] && ds[i] > 0.03f && dlit[i] > 0.03f && !outline[i]) || abs(D[i]) >= R ? 1.0f : 0.0f;
                blur(ease, tmp, w, h, R / 2 < 1 ? 1 : R / 2);
                for (long i = 0; i < n; i++) ease[i] = smoothstep(0.5f, 1, ease[i]) * smoothstep(0.4f * (float)R, 1.2f * (float)R, (float)to_other[i]);
                free(to_other);
            }
            for (long i = 0; i < n; i++) {
                soft[i] = soft[i] && ds[i] > 0.03f && dlit[i] > 0.03f && !outline[i];
                if (!soft[i]) continue;
                float f = 0;
                for (int ch = 0; ch < 3; ch++) {
                    float gap = ml[ch][i] - ms[ch][i];
                    f += (ml[ch][i] - P[ch][i]) / (gap > 0.2f ? gap : 0.2f);
                }
                frac[i] = clampf(f / 3, 0, 1);
                for (int ch = 0; ch < 3; ch++) {
                    float s = 1 + frac[i] * (b[ch] - 1);
                    float o = ml[ch][i] - P[ch][i] * s;
                    float in = ease ? ease[i] : 1;
                    plan->slope[ch][i] += in * (s - plan->slope[ch][i]);
                    plan->off[ch][i] += in * (o - plan->off[ch][i]);
                }
                plan->alpha[i] = D[i] < 0 ? 1 : clampf(((float)R - (float)D[i]) / ramp, 0, 1);
                if (ease) plan->alpha[i] += (1 - ease[i]) * (m_sharp[i] - plan->alpha[i]);
                plan->guard[i] = 0;
            }
            for (int ch = 0; ch < 3; ch++) { free(ms[ch]); free(ml[ch]); free(P[ch]); }
            free(ds); free(dlit); free(frac); free(outline); free(ease);
        }
        for (long i = 0; i < n; i++) {
            if (soft[i]) continue;
            // (At the end of a surface left out the lift keeps to its own side: lifted as the shade is, a
            // pixel's width of a wall's foot is a bright line, where the last pixel of ground left a little
            // dark is nothing.)
            plan->alpha[i] = abs(D[i]) < R ? (aside[i] ? clampf(3 * m_sharp[i] - 2, 0, 1) : m_sharp[i]) : (D[i] < 0 ? 1.0f : 0.0f);
            plan->guard[i] = found->surface && !aside[i] ? 0 : 1;
        }
        free(m_sharp); free(soft); free(sel); free(inside); free(outside);
        if (found->by_edge) {
            if (found->deeper) {
                // (The deeper shade is of the shadow now, and so are the pixels between the two.)
                uint8_t *deep = bnew(n), *rest = bnew(n);
                uint16_t *to_deep = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n), *to_rest = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)n);
                for (int y = 0; y < h; y++) {
                    int gy = y / cell < gh ? y / cell : gh - 1;
                    for (int x = 0; x < w; x++) {
                        int gx = x / cell < gw ? x / cell : gw - 1;
                        long i = (long)y * w + x;
                        deep[i] = found->deeper[(long)gy * gw + gx];
                        rest[i] = !deep[i] && !S0[i];
                    }
                }
                distance_to(deep, w, h, 3 * R, to_deep);
                distance_to(rest, w, h, 3 * R, to_rest);
                for (long i = 0; i < n; i++) {
                    if (deep[i]) { refined[i] = S0[i] = 1; other[i] = 0; }
                    else if (S0[i] && to_deep[i] < 3 * R && (to_deep[i] < to_rest[i] || to_rest[i] > cell / 2)) { refined[i] = 1; other[i] = 0; }
                }
                free(deep); free(rest); free(to_deep); free(to_rest);
            }
            edge_of_patch(plan, u, refined, S0, other, d, R, cell);
        }
    }

    if (found->surface && status == 0) sunlit_surface(plan, um, u, other, D, R, bright, tmp);
    if (status != 0) {
        plan_free(plan);
        memset(plan, 0, sizeof(*plan));
    }
cleanup_early:
    for (int ch = 0; ch < 3; ch++) { free(u[ch]); free(um[ch]); free(sd[ch]); free(lr[ch]); }
    free(e_pos); free(e_us); free(e_ul); free(e_ratio);
    free(den_in); free(den_out); free(near); free(D); free(refined); free(aside); free(other); free(clear_of); free(S0);
    free(tmp); free(t2); free(t3); free(t4);
    return status;
}

// MARK: A shadow across a face

/// `v` averaged nearby by the weights `wgt` (three box blurs of radius r), into `mean`; `den`: the weight nearby.
static void weighted_blur(const float *v, const float *wgt, int w, int h, double r, float *mean, float *den, float *tmp) {
    long n = (long)w * h;
    for (long i = 0; i < n; i++) { mean[i] = v[i] * wgt[i]; den[i] = wgt[i]; }
    blur(mean, tmp, w, h, r);
    blur(den, tmp, w, h, r);
    for (long i = 0; i < n; i++) mean[i] /= den[i] > 1e-6f ? den[i] : 1e-6f;
}

/// k * log(1 + exp(x / k)): x where it's well above nothing, nothing where it's well below, and smooth between.
static inline float softplus(float x, float k) {
    float t = x / k;
    return t > 30 ? x : (t < -30 ? 0 : k * log1pf(expf(t)));
}

/// The median of each channel of `c` over the pixels `pick` marks (a sample of them, if they're many).
static long medians(float *const c[3], const uint8_t *pick, long n, float out[3]) {
    long count = 0;
    for (long i = 0; i < n; i++) count += pick[i] != 0;
    if (count == 0) return 0;
    long step = count / 40000 + 1, kept = 0, seen = 0;
    float *v = (float *)malloc(sizeof(float) * (size_t)(count / step + 2));
    for (int ch = 0; ch < 3; ch++) {
        kept = 0; seen = 0;
        for (long i = 0; i < n; i++) if (pick[i] && seen++ % step == 0) v[kept++] = c[ch][i];
        out[ch] = quantile(v, kept, 0.5);
    }
    free(v);
    return count;
}

#ifdef IV_SHADOW_LAB
/// (The lab's: one of the face planner's maps, written as <IV_SHADOW_DUMP>-<what>.pgm.)
static void dump_map(const char *what, const float *v, int w, int h, float scale) {
    const char *to = getenv("IV_SHADOW_DUMP");
    if (!to) return;
    char name[1024];
    snprintf(name, sizeof(name), "%s-%s.pgm", to, what);
    FILE *f = fopen(name, "wb");
    if (!f) return;
    fprintf(f, "P5\n%d %d\n255\n", w, h);
    for (long i = 0; i < (long)w * h; i++) fputc((int)(clampf(v[i] * scale, 0, 1) * 255), f);
    fclose(f);
}
#define DUMP(what, v, scale) dump_map(what, v, w, h, scale)
#else
#define DUMP(what, v, scale) do {} while (0)
#endif

/// A shadow across a face. Skin is one surface, so there's no need of an edge to learn from: the face has two
/// commonest colors of skin a shadow's step apart, the shade's and the sun's, and its skin parts into the two at
/// the level least common between them. (No such gap, every level about as common as the next: a face evenly lit,
/// or one whose own modelling is as deep as a shadow, and nothing is done; unless it's painted, and then the paint
/// is the shade.) What isn't skin is told by its hue not being what skin that bright would have (glasses, hair, a
/// beard, the wall behind), and by being much darker than the shade next to skin in the sun (hair).
///
/// The lift then is a matter of levels: the skin's level at large, smoothed over a quarter of the face's half
/// width among skin of about its own level (so a hard shadow line stays a line, and the face's own modelling and
/// texture ride on it and are kept), is raised to three quarters of the level of the sunlit skin near it, with the
/// hue the face's sunlit skin has at that level; skin darker than the face's commonest shade keeps a part of its
/// extra depth. What isn't skin but lies among it (a bare eye,
/// lips, brows, the rims of glasses) goes with the skin round it; a small dark mark among sunlit skin (a wrinkle)
/// isn't a shadow.
///
/// `ex, ey, rx, ry`: the face, an ellipse, in pixels, its radii across the face and down it. `eyes`: the two eyes
/// (x, y, x, y, pixels), or NULL; `mouth` (x, y), or NULL. They give the face's own way up, whichever way the
/// head or the picture is turned. What's very dark round an eye is the lens of a pair of glasses as likely as
/// skin in deep shade, and isn't taken for skin; whether an eye is bare is told by the skin round it.
///
/// Returns 0 with the plan; 2 when the face shows no shade and sun to tell apart, or nothing comes of it.
static int face_plan(float *const lin[3], int w, int h, int seed_x, int seed_y, const uint8_t *limit,
                     double ex, double ey, double rx, double ry, const double *eyes, const double *mouth, Plan *plan) {
    long n = (long)w * h;
    const float tau = 0.75f, kappa = 0.3f;
    float *lg[3], *ls[3], *tmp = fnew(n), *e = fnew(n), *lum = fnew(n), *down = fnew(n), *zone = fnew(n);
    uint8_t *pick = bnew(n), *joined = bnew(n);
    for (int ch = 0; ch < 3; ch++) {
        lg[ch] = fnew(n); ls[ch] = fnew(n);
        for (long i = 0; i < n; i++) ls[ch][i] = logf(lin[ch][i] + 0.002f);
        blur(ls[ch], tmp, w, h, 2);
    }
    // The face's own way up: across it along the line of its eyes, and down it toward the mouth (down the
    // picture, when the mouth isn't known). A head is as often tilted as not, and a picture may be on its side.
    double ux = 1, uy = 0, eye_apart = 1;
    if (eyes) {
        eye_apart = hypot(eyes[2] - eyes[0], eyes[3] - eyes[1]);
        if (eye_apart >= 1) { ux = (eyes[2] - eyes[0]) / eye_apart; uy = (eyes[3] - eyes[1]) / eye_apart; }
        else eye_apart = 1;
    }
    double vx = -uy, vy = ux;
    if (eyes && mouth ? (mouth[0] - (eyes[0] + eyes[2]) / 2) * vx + (mouth[1] - (eyes[1] + eyes[3]) / 2) * vy < 0 : vy < 0) { vx = -vx; vy = -vy; }
    long in_face = 0;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            long i = (long)y * w + x;
            double px = x + 0.5 - ex, py = y + 0.5 - ey;
            double dx = (px * ux + py * uy) / rx, dy = (px * vx + py * vy) / ry;
            e[i] = (float)sqrt(dx * dx + dy * dy);
            down[i] = (float)dy;                                      // (below the face's middle, in its half heights)
            in_face += e[i] < 1;
            lum[i] = LUM[0] * ls[0][i] + LUM[1] * ls[1][i] + LUM[2] * ls[2][i];
            // (Round an eye: as far as a lens reaches, a little over half the way to the other eye along the line
            // of the eyes, and less than that above and below it. 0 there, 1 away from both.)
            zone[i] = 1;
            if (eyes) {
                for (int k = 0; k < 2; k++) {
                    double qx = x + 0.5 - eyes[k * 2], qy = y + 0.5 - eyes[k * 2 + 1];
                    double along = (qx * ux + qy * uy) / 0.55, across = (qx * vx + qy * vy) / 0.38;
                    zone[i] *= clampf((float)(sqrt(along * along + across * across) / eye_apart - 0.75) / 0.25f, 0, 1);
                }
            }
        }
    }
    int status = 2;
    float *sv = NULL, *conf = NULL, *base[3] = {NULL, NULL, NULL}, *near[3] = {NULL, NULL, NULL}, *g[3] = {NULL, NULL, NULL};
    float *mean = NULL, *den = NULL, *wk = NULL, *frac = NULL, *support = NULL, *thin_gap = NULL, *in_sun = NULL, *in_shade = NULL, *loose = NULL;

    // The skin's color at the point: around it, then over what's like that and joined to it, in the face. (Under
    // paint: over the darker half of what's painted of the face and could be skin, so paint over the whole face
    // starts from its shade as a point in the shade would.)
    float seed[3];
    if (limit) {
        long k = 0;
        for (long i = 0; i < n; i++) {
            pick[i] = limit[i] && e[i] < 1 && ls[0][i] - ls[1][i] > 0.05f;
            if (pick[i]) tmp[k++] = lum[i];
        }
        if (k < 16) goto done;
        float middle = quantile(tmp, k, 0.5);
        for (long i = 0; i < n; i++) pick[i] = pick[i] && lum[i] <= middle;
        if (medians(ls, pick, n, seed) < 8) goto done;
    } else {
        int r0 = (int)lround(rx / 12);
        if (r0 < 2) r0 = 2;
        for (int y = clampi(seed_y - r0, 0, h - 1); y <= clampi(seed_y + r0, 0, h - 1); y++)
            for (int x = clampi(seed_x - r0, 0, w - 1); x <= clampi(seed_x + r0, 0, w - 1); x++)
                pick[(long)y * w + x] = (x - seed_x) * (x - seed_x) + (y - seed_y) * (y - seed_y) <= r0 * r0;
        medians(ls, pick, n, seed);
        for (int round = 0; round < 2; round++) {
            float sl = LUM[0] * seed[0] + LUM[1] * seed[1] + LUM[2] * seed[2];
            for (long i = 0; i < n; i++) {
                float rg = (ls[0][i] - ls[1][i]) - (seed[0] - seed[1]), bg = (ls[2][i] - ls[1][i]) - (seed[2] - seed[1]);
                pick[i] = e[i] < 1 && fabsf(lum[i] - sl) < 0.45f && fabsf(rg) < 0.22f && fabsf(bg) < 0.22f;
            }
            if (component(pick, w, h, seed_x, seed_y, joined) < 16) break;
            medians(ls, joined, n, seed);
        }
    }
    // What painting says: what's painted is the shade, and the sun is outside it. Not when it's the whole face
    // that's painted: that says no more than a point on the face does, and is judged as one.
    const uint8_t *says = limit;
    if (limit) {
        long painted_face = 0;
        for (long i = 0; i < n; i++) painted_face += limit[i] && e[i] < 1;
        if (painted_face * 100 >= in_face * 85) says = NULL;
    }
    // The face's two colors, which don't depend on just where the point is. The sun's: the commonest skin in the
    // face that's clearly brighter than the point's and of a hue the point's could be the shade of; or the
    // point's own, if nothing is. Then the shade's: the commonest skin clearly darker than that, past what the
    // turning of a cheek from the sun does (0.9 and more under it); or less deep, if there's little of that and
    // much more of the other. Not round the eyes: the commonest dark thing there may be a pair of dark lenses.
    // (Under paint the sun's side is looked for outside the paint first, and the shade's in it, shallower if need
    // be: that's what painting says.)
    float S[3], T[3];
    int found = 0, brighter = 0;
    for (int ch = 0; ch < 3; ch++) T[ch] = seed[ch];
    for (int pass = 0; pass < 2 && !found; pass++) {
        for (int anywhere = says ? 0 : 1; anywhere < 2; anywhere++) {
            // pass 0: brighter than the point's (the sun's side). 1: darker than the sun's.
            const float *from = pass == 0 ? seed : T;
            float least = pass == 0 ? 0.5f : anywhere ? 0.7f : 0.4f, most = pass == 0 ? 4.5f : 2.4f;
            float fl = LUM[0] * from[0] + LUM[1] * from[1] + LUM[2] * from[2], rgf = from[0] - from[1], bgf = from[2] - from[1];
            enum { BINS = 40 };
            const float wide = 0.1f;
            double hist[BINS] = {0};
            for (long i = 0; i < n; i++) {
                float rg = ls[0][i] - ls[1][i], bg = ls[2][i] - ls[1][i];
                float step = pass == 0 ? lum[i] - fl : fl - lum[i];
                // (Shade is the redder of the two on skin lit by what's about it, the bluer under an open sky;
                // never by very much. And skin is never blue.)
                int hue = pass == 0 ? (rg > rgf - 0.9f && rg < rgf + 0.5f && bg > bgf - 0.6f && bg < bgf + 0.4f)
                                    : (rg > rgf - 0.5f && rg < rgf + 0.9f && bg > bgf - 0.4f && bg < bgf + 0.6f);
                // (The shade no more than three stops and a bit under the sun: darker things of skin's hue there
                // are in plenty, hair and dark lenses and the underside of a hat, and they aren't the face's shade.)
                pick[i] = e[i] < 1 && zone[i] > 0.5f && step > least && step < most && hue && rg > 0.05f
                    && (anywhere || (pass == 0 ? !limit[i] : limit[i]));
                if (pick[i]) hist[clampi((int)(step / wide), 0, BINS - 1)] += 1;
            }
            // (The commonest level, in the deeper part and in the shallower: `at` 0 and 1.)
            int best[2] = {-1, -1};
            double high[2] = {0, 0}, count[2] = {0, 0};
            for (int k = 0; k < BINS; k++) {
                int at = pass == 1 && ((float)k + 0.5f) * wide < 0.9f;
                double v = 0;
                for (int j = -2; j <= 2; j++) if (k + j >= 0 && k + j < BINS) v += hist[k + j] * (3 - abs(j));
                count[at] += hist[k];
                if (v > high[at]) { high[at] = v; best[at] = k; }
            }
            int take = count[0] * 25 >= (double)in_face && !(high[1] > 2 * high[0] && count[1] * 25 >= (double)in_face) ? 0
                : count[1] * 25 >= (double)in_face ? 1 : -1;
            if (take < 0 || best[take] < 0) continue;
            float peak = ((float)best[take] + 0.5f) * wide;
            for (long i = 0; i < n; i++) if (pick[i]) pick[i] = fabsf((pass == 0 ? lum[i] - fl : fl - lum[i]) - peak) < 0.25f;
            float other[3];
            if (medians(ls, pick, n, other) < 16) continue;
            if (pass == 0) { for (int ch = 0; ch < 3; ch++) T[ch] = other[ch]; brighter = 1; }
            else { for (int ch = 0; ch < 3; ch++) S[ch] = other[ch]; found = 1; }
            break;
        }
    }
    // (The point's own color stood for the sun's: then little in the face is much brighter and warm as skin is.
    // If a good deal is, the sun's side is there and wasn't known for skin, and what would be taken for the shade
    // is something darker than the shade.)
    if (found && !brighter) {
        float tl = LUM[0] * T[0] + LUM[1] * T[1] + LUM[2] * T[2];
        long over = 0;
        for (long i = 0; i < n; i++) over += e[i] < 1 && lum[i] - tl > 0.6f && ls[0][i] - ls[1][i] > 0.1f;
        if (over * 8 > in_face) { TRACE("  face: brighter skin than the point's, of another hue\n"); goto done; }
    }
    if (!found) { TRACE("  face: no skin of two levels\n"); goto done; }
    sv = fnew(n); conf = fnew(n); mean = fnew(n); den = fnew(n); wk = fnew(n); frac = fnew(n); support = fnew(n); thin_gap = fnew(n); loose = fnew(n);
    for (int ch = 0; ch < 3; ch++) { base[ch] = fnew(n); near[ch] = fnew(n); g[ch] = fnew(n); }
    float Sp[3], ax[3], Tl[3], aa = 0, SpL = 0, lumT = 0, lumS = 0, span = 0, split = 0;
    int parted = 0;
    // Twice: with the two colors as found, to tell the skin and to part it into the sun's and the shade's; then
    // with the middle color of the sun's side for the sun's. (The commonest brighter skin can be the dark end of
    // that side, and skin a stop brighter than it would be taken for something else.)
    for (int round = 0; round < 2; round++) {
        aa = 0; SpL = 0;
        for (int ch = 0; ch < 3; ch++) {
            Sp[ch] = expf(S[ch] - T[ch]); ax[ch] = 1 - Sp[ch]; Tl[ch] = expf(T[ch]);
            aa += ax[ch] * ax[ch]; SpL += LUM[ch] * Sp[ch];
        }
        TRACE("  face: shade %.2f %.2f %.2f, sun %.2f %.2f %.2f, step %.2f %.2f %.2f\n", S[0], S[1], S[2], T[0], T[1], T[2], T[0] - S[0], T[1] - S[1], T[2] - S[2]);
        if (aa < 1e-4f) goto done;
        // (A shadow's step: every channel a good deal darker, and none much more than another. Skin that's only
        // redder, a flushed cheek or a sunburnt nose beside paler skin, is darker in green and blue and hardly in
        // red: that's the skin, not the light. Judged on the two colors as first found, the commonest of each.
        // Painted over, it's a shadow on somebody's word, and less will do: the skin outside the paint may be
        // the darker of the face's sunlit skin, and the shadow a shallow one.)
        if (round == 0) {
            float least = T[0] - S[0], most = least;
            for (int ch = 1; ch < 3; ch++) { float d = T[ch] - S[ch]; if (d < least) least = d; if (d > most) most = d; }
            if (says ? least < 0.3f || least < 0.45f * most : least < 0.8f || least < 0.55f * most) { TRACE("  face: not a shadow's step\n"); goto done; }
        }
        // Each pixel: how much sun reaches it (0 the shade, 1 the sun), and how surely it's skin.
        for (long i = 0; i < n; i++) {
            float p[3], s = 0, lev = 0;
            for (int ch = 0; ch < 3; ch++) {
                p[ch] = (lin[ch][i] + 0.002f) / Tl[ch];
                s += (p[ch] - Sp[ch]) * ax[ch];
                lev += LUM[ch] * p[ch];
                lg[ch][i] = logf(p[ch]);
            }
            s /= aa; lev /= SpL;
            // Its hue: what skin that bright would have. That's somewhere between what the two lights mixed would
            // make of it and the shade's own hue: a camera clips sunlit skin paler than it is, so skin half in the
            // sun is nearer the shade's hue than the mix says.
            float sc = clampf(s, 0, 1.15f), E[3];
            for (int ch = 0; ch < 3; ch++) E[ch] = logf(Sp[ch] + sc * ax[ch]);
            float pr = lg[0][i] - lg[1][i], pb = lg[2][i] - lg[1][i];
            float ar = E[0] - E[1], ab = E[2] - E[1], br = logf(Sp[0] / Sp[1]) - ar, bb = logf(Sp[2] / Sp[1]) - ab;
            float len = br * br + bb * bb, t = len > 1e-6f ? clampf(((pr - ar) * br + (pb - ab) * bb) / len, 0, 1) : 0;
            float dr = pr - (ar + t * br), db = pb - (ab + t * bb);
            float off = sqrtf(dr * dr + db * db);
            // (Deeper shade than the face's commonest goes on changing hue the way the shade did from the sun: as
            // far again, at most.)
            if (s < 0) {
                float cr = logf(Sp[0] / Sp[1]), cb = logf(Sp[2] / Sp[1]), l2 = cr * cr + cb * cb;
                float u = l2 > 1e-6f ? clampf(((pr - cr) * cr + (pb - cb) * cb) / l2, 0, 1) : 0;
                float er = pr - (cr + u * cr), eb = pb - (cb + u * cb), far = sqrtf(er * er + eb * eb);
                if (far < off) off = far;
            }
            // (Not much darker than the face's commonest shade, for now; and not much brighter than the sun's side:
            // the first time round, by a good deal more.)
            float dark = clampf((lev - 0.15f) / 0.2f, 0, 1), deep = clampf((lev - 0.03f) / 0.05f, 0, 1);
            float bright = round == 0 ? clampf((3.6f - s) / 0.6f, 0, 1) : clampf((1.8f - s) / 0.3f, 0, 1);
            float in_reach = e[i] < 1.3f ? bright : 0;
            g[0][i] = clampf(1 - (off - 0.14f) / 0.12f, 0, 1);            // (its hue: skin's)
            g[1][i] = clampf(1 - (off - 0.3f) / 0.15f, 0, 1);             // (skin's by a looser measure)
            g[2][i] = (deep - dark) * in_reach;                           // (what its being very dark leaves out)
            mean[i] = lev;
            conf[i] = g[0][i] * dark * in_reach;
            wk[i] = g[1][i] * dark * in_reach;
        }
        // Where the shade ends and the sun begins, by level. Skin in the sun is of many levels itself (a cheek
        // turning from it is half as bright as a brow facing it), and all of that is the sun's side: so not a set
        // part of the way from the shade's level to the sun's, but the gap between the two, the least common level
        // of skin with commoner ones well to either side of it. A face whose skin has no such gap, every level
        // about as common as the next, can't be parted by level: then what's painted is the shade and the rest
        // the sun, and a point alone isn't enough.
        lumT = LUM[0] * T[0] + LUM[1] * T[1] + LUM[2] * T[2]; lumS = LUM[0] * S[0] + LUM[1] * S[1] + LUM[2] * S[2];
        span = lumT - lumS; split = -0.5f * span;
        {
            enum { LEVELS = 160, AWAY = 6 };
            const float wide = 0.04f, top = 1.2f;                     // (from a stop and more over the sun's level down)
            int levels = clampi((int)((span + top + 0.5f) / wide), 2 * AWAY + 2, LEVELS);
            double hist[LEVELS] = {0}, smooth[LEVELS], before[LEVELS], after[LEVELS];
            for (long i = 0; i < n; i++) {
                if (e[i] >= 1.1f || conf[i] <= 0) continue;
                float at = (top - (lum[i] - lumT)) / wide;
                if (at >= 0 && at < (float)levels) hist[(int)at] += conf[i];
            }
            for (int k = 0; k < levels; k++) {
                smooth[k] = 0;
                for (int j = -3; j <= 3; j++) if (k + j >= 0 && k + j < levels) smooth[k] += hist[k + j] * (4 - abs(j));
            }
            for (int k = 0; k < levels; k++) before[k] = k > 0 && before[k - 1] > smooth[k] ? before[k - 1] : smooth[k];
            for (int k = levels - 1; k >= 0; k--) after[k] = k < levels - 1 && after[k + 1] > smooth[k] ? after[k + 1] : smooth[k];
            int best = -1;
            double clear = 0;
            for (int k = AWAY; k < levels - AWAY; k++) {
                // (Between the two: 0.3 in log light, near half a stop, and more from either.)
                float at = top - ((float)k + 0.5f) * wide;
                if (at > -0.3f || at < -span + 0.3f) continue;
                double less = before[k - AWAY] < after[k + AWAY] ? before[k - AWAY] : after[k + AWAY];
                double by = less / (smooth[k] + 1e-3 * (before[levels - 1] + 1));
                if (by > clear) { clear = by; best = k; }
            }
            // (The gap well under half as common as the less common of the two sides. A softly lit face with a
            // bright middle and darker sides comes to about half.)
            parted = best >= 0 && clear >= 2.3;
            if (parted) split = top - ((float)best + 0.5f) * wide;
#ifdef IV_SHADOW_LAB
            if (getenv("IV_SHADOW_HIST")) { for (int k = 0; k < levels; k++) TRACE("%s%.0f", k ? " " : "  hist: ", hist[k]); TRACE("\n"); }
#endif
            TRACE("  face: the shade %.2f under the sun; %s %.2f under it (the gap %.2f times less common than the sides)\n", span,
                  parted ? "they part" : "no gap between them; their middle", -split, clear);
        }
        if (round == 0) {
            // (The sun's only. The shade's side has a long tail of darker things of skin's hue, and its commonest
            // level is the better mark. Whether or not the sides parted this time: the second time judges, from
            // a sun's color that depends less on where the point was.)
            float sun[3];
            for (long i = 0; i < n; i++) pick[i] = e[i] < 1 && conf[i] > 0.5f && lum[i] - lumT > split + 0.1f;
            if (medians(ls, pick, n, sun) >= 16) { for (int ch = 0; ch < 3; ch++) T[ch] = sun[ch]; }
        }
    }
    // Is an eye bare, or behind a dark lens? A bare eye has skin round it, lids and the hollow under the brow,
    // about as bright as the skin a little farther off under the same light (the darker of it, where a shadow's
    // edge runs near); a dark lens has next to none. A bare eye and what's round it go with the skin about them
    // further on, whatever their own color; a lens is left as it is.
    float bare[2] = {0, 0}, lens[2] = {0, 0};
    if (eyes) {
        for (int k = 0; k < 2; k++) {
            long in_zone = 0, skin_in = 0, ring = 0, in_band = 0, skin_band = 0;
            int x0 = clampi((int)(eyes[k * 2] - 1.8 * eye_apart), 0, w - 1), x1 = clampi((int)(eyes[k * 2] + 1.8 * eye_apart), 0, w - 1);
            int y0 = clampi((int)(eyes[k * 2 + 1] - 1.8 * eye_apart), 0, h - 1), y1 = clampi((int)(eyes[k * 2 + 1] + 1.8 * eye_apart), 0, h - 1);
            float about = 0;
            for (int pass = 0; pass < 2; pass++) {
                if (pass == 1) {
                    if (ring < 50) break;
                    about = quantile(den, ring, 0.25);
                }
                for (int y = y0; y <= y1; y++) {
                    for (int x = x0; x <= x1; x++) {
                        long i = (long)y * w + x;
                        float q[2];
                        double beside = 0, above = 0;
                        for (int j = 0; j < 2; j++) {
                            double qx = x + 0.5 - eyes[j * 2], qy = y + 0.5 - eyes[j * 2 + 1];
                            double along = (qx * ux + qy * uy) / 0.55, across = (qx * vx + qy * vy) / 0.38;
                            q[j] = (float)(sqrt(along * along + across * across) / eye_apart);
                            if (j == k) { beside = fabs(qx * ux + qy * uy) / eye_apart; above = fabs(qx * vx + qy * vy) / eye_apart; }
                        }
                        int skin_here = g[1][i] > 0.5f && mean[i] >= 0.4f * about;
                        if (pass == 0) {
                            // (The skin round about: past a lens's reach, not round the other eye, in the face.)
                            if (q[k] >= 1 && q[k] < 1.7f && q[1 - k] >= 1 && e[i] < 1.4f && g[0][i] > 0.5f && mean[i] > 0.08f) den[ring++] = mean[i];
                        } else {
                            if (q[k] < 0.75f) { in_zone++; skin_in += skin_here; }
                            // (And along the line of the eyes, out to where a lens's sides would be: a bare eye
                            // has skin at its corners, a lens, however narrow, has none till its rim.)
                            if (above < 0.05 && beside < 0.4) { in_band++; skin_band += skin_here; }
                        }
                    }
                }
                if (pass == 1) {
                    bare[k] = smoothstep(0.3f, 0.5f, in_zone > 0 ? (float)skin_in / (float)in_zone : 0)
                        * smoothstep(0.15f, 0.3f, in_band > 0 ? (float)skin_band / (float)in_band : 0);
                    // (And surely behind a lens: next to no skin round it at all. Between the two it isn't to be
                    // told: a bare eye deep in a shadow has little skin round it that's as bright as the skin
                    // farther off, and so has a narrow lens.)
                    lens[k] = 1 - smoothstep(0.2f, 0.32f, in_zone > 0 ? (float)skin_in / (float)in_zone : 0);
                    TRACE("  face: round an eye, %.2f skin; along the line through it, %.2f\n", in_zone > 0 ? (double)skin_in / (double)in_zone : 0,
                          in_band > 0 ? (double)skin_band / (double)in_band : 0);
                }
            }
            TRACE("  face: an eye %s (bare: %.2f)\n", bare[k] > 0.5f ? "bare" : "behind a lens, or not to be told", bare[k]);
        }
        // (Round an eye that's surely behind a lens, what's darker than half the shade's own level isn't taken for
        // skin, whatever its hue: under a bluish shade a dark lens in the sun has the hue deep shade would.)
        for (long i = 0; i < n; i++) {
            if (zone[i] >= 1) continue;
            double qx = (double)(i % w) + 0.5 - eyes[0], qy = (double)(i / w) + 0.5 - eyes[1];
            double rx2 = (double)(i % w) + 0.5 - eyes[2], ry2 = (double)(i / w) + 0.5 - eyes[3];
            float is_lens = qx * qx + qy * qy < rx2 * rx2 + ry2 * ry2 ? lens[0] : lens[1];
            float keep = zone[i] + (1 - zone[i]) * (1 - is_lens + is_lens * clampf((mean[i] - 0.45f) / 0.2f, 0, 1));
            conf[i] *= keep; wk[i] *= keep;
        }
    }
    // (Painted, and no shade on the face but under the paint: what's painted and could be skin has to be darker
    // than the face's sunlit skin as shade is, half a stop to three stops (0.35 to 2.1 in log light). Hair painted over on an evenly
    // lit face is darker than that, and sunlit skin painted over isn't darker at all. A face with shade outside
    // the paint as well has a shadow on its own account, and the levels say what's shade: the deep shade under a
    // hat's brim, painted over, may be darker than three stops. With no gap between the levels, the paint is
    // the shade.)
    if (says) {
        double all_skin = 0, shade_outside = 0;
        long in_paint = 0, out_of_it = 0;
        for (long i = 0; i < n; i++) {
            if (e[i] >= 1) continue;
            all_skin += conf[i];
            if (parted && !limit[i]) shade_outside += conf[i] * (lum[i] - lumT < split - 0.1f);
            if (limit[i] && zone[i] > 0.5f && ls[0][i] - ls[1][i] > 0.05f && (!parted || lum[i] - lumT < split)) tmp[in_paint++] = lum[i];
        }
        if (!parted || shade_outside < 0.05 * all_skin) {
            float dark = in_paint >= 16 ? quantile(tmp, in_paint, 0.5) : 0, lit = lumT;
            if (!parted) {
                for (long i = 0; i < n; i++) if (e[i] < 1 && conf[i] > 0.5f && !limit[i]) tmp[out_of_it++] = lum[i];
                lit = out_of_it >= 16 ? quantile(tmp, out_of_it, 0.65) : 0;
            }
            TRACE("  face: the painted skin %.2f under the sun's\n", lit - dark);
            if (in_paint < 16 || (!parted && out_of_it < 16) || lit - dark < 0.35f || lit - dark > 2.1f) goto done;
        }
    }
    if (!parted && !says) goto done;
    // How far each pixel is the sun's, and how far the shade's (`in_sun`, `in_shade`; between the two, neither).
    in_sun = fnew(n); in_shade = fnew(n);
    if (parted) {
        for (long i = 0; i < n; i++) {
            in_sun[i] = smoothstep(split, split + 0.25f, lum[i] - lumT);
            in_shade[i] = 1 - smoothstep(split - 0.25f, split, lum[i] - lumT);
        }
    } else {
        int soft = (int)lround(rx / 40);
        for (long i = 0; i < n; i++) in_shade[i] = limit[i] ? 1.0f : 0.0f;
        blur(in_shade, tmp, w, h, soft < 2 ? 2 : soft);
        for (long i = 0; i < n; i++) in_sun[i] = 1 - in_shade[i];
    }
    // What's much darker than the face's commonest shade and of skin's hue: skin in deeper shade (a forehead under
    // a hat's brim is the deepest shade a face has), or hair, or a dark lens, or the underside of the hat. It's
    // skin where the skin about it is in shade, inside the face (above its middle a little farther out: the box a
    // face is found by runs from the brow down), and not round an eye. Next to skin in the sun it's hair, and a
    // bare eye's own dark parts are small and go with the skin round them further on.
    // (Outward from the skin that's surely skin, a fifth of the face's half width at a time: deep shade may be a
    // broad band, a forehead under a brim, with the ordinary shade only along one side of it.)
    memcpy(sv, conf, sizeof(float) * (size_t)n);                      // (the skin by its level alone; `sv` is done with)
    memcpy(support, wk, sizeof(float) * (size_t)n);
    for (int step = 0; step < 4; step++) {
        for (long i = 0; i < n; i++) mean[i] = in_shade[i];
        weighted_blur(mean, conf, w, h, rx / 5, frac, den, tmp);
        for (long i = 0; i < n; i++) {
            float inner = clampf((1.05f - e[i] * (down[i] < 0 ? 0.8f : 1)) / 0.2f, 0, 1) * zone[i];
            float more = g[2][i] * inner * smoothstep(0.45f, 0.75f, frac[i]) * smoothstep(0.1f, 0.3f, den[i]);
            conf[i] = sv[i] + g[0][i] * more;
            wk[i] = support[i] + g[1][i] * more;
        }
    }
    // A thin line that isn't quite skin's hue, with skin either side of it, is skin too (the reddened edge of a
    // shadow on it, a fine line): what a few pixels' closing of the skin takes in, if it's skin by the looser
    // measure. Then not the skin's own rim, where it's mixed with what's beside it.
    int thin = (int)lround(rx / 60);
    if (thin < 2) thin = 2;
    memcpy(den, conf, sizeof(float) * (size_t)n);
    extreme(den, tmp, w, h, thin, 1);
    extreme(den, tmp, w, h, thin, -1);
    for (long i = 0; i < n; i++) {
        thin_gap[i] = den[i] > conf[i] ? den[i] - conf[i] : 0;       // (a thin gap in the skin, of any hue)
        float c = den[i] * wk[i];
        if (c > conf[i]) conf[i] = c;
    }
    memcpy(den, conf, sizeof(float) * (size_t)n);
    blur(den, tmp, w, h, rx / 80 < 2 ? 2 : rx / 80);
    for (long i = 0; i < n; i++) conf[i] *= smoothstep(0.6f, 0.9f, den[i]);
    memcpy(loose, wk, sizeof(float) * (size_t)n);                    // (skin by the looser measure, kept for the rim further on)

    DUMP("skin", conf, 1); DUMP("shade", in_shade, 1); DUMP("sun", in_sun, 1);
#define IN_SUN(i) in_sun[i]
#define IN_SHADE(i) in_shade[i]

    // A face with a shadow across it: a fair part of its skin well in shade, and a fair part in the sun. A face
    // evenly lit has neither (what's darker on it and of skin's hue is hair across the forehead, the hollows of
    // the eyes, a nostril), and is left as it is. Under paint it's the paint that has to hold shade, a quarter of
    // the skin in it at least: a shadow may be painted a piece at a time, and the last piece is a small one.
    double skin = 0, shaded = 0, sunlit = 0, painted = 0, painted_shade = 0;
    long inner = 0;
    for (long i = 0; i < n; i++) {
        if (says && limit[i] && e[i] < 1.3f) { painted += conf[i]; painted_shade += conf[i] * IN_SHADE(i); }
        if (e[i] >= 0.85f) continue;
        inner++;
        skin += conf[i];
        shaded += conf[i] * IN_SHADE(i); sunlit += conf[i] * IN_SUN(i);
    }
    TRACE("  face: skin %.2f of the face's middle; of that, %.2f in shade and %.2f in the sun\n",
          skin / (double)(inner > 0 ? inner : 1), shaded / (skin > 1 ? skin : 1), sunlit / (skin > 1 ? skin : 1));
#ifdef IV_SHADOW_LAB
    {
        // (Where the shade lies in the face: a face's own shading is round its edge, a shadow anywhere.)
        double se = 0, sn = 0, le = 0, ln = 0, mid = 0, mid_shade = 0;
        for (long i = 0; i < n; i++) {
            if (e[i] >= 1) continue;
            se += conf[i] * IN_SHADE(i) * e[i]; sn += conf[i] * IN_SHADE(i);
            le += conf[i] * IN_SUN(i) * e[i]; ln += conf[i] * IN_SUN(i);
            if (e[i] < 0.6f) { mid += conf[i]; mid_shade += conf[i] * IN_SHADE(i); }
        }
        TRACE("  face: the shade lies %.2f out from the middle on average, the sun %.2f; of the skin within 0.6, %.2f is in shade\n",
              se / (sn > 1 ? sn : 1), le / (ln > 1 ? ln : 1), mid_shade / (mid > 1 ? mid : 1));
    }
#endif
    if (says) TRACE("  face: under the paint, %.0f pixels of skin, %.2f of it in shade\n", painted, painted_shade / (painted > 1 ? painted : 1));
    if (skin < 0.25 * (double)inner || sunlit < 0.15 * skin) goto done;
    if (says ? painted < 30 || painted_shade < 0.25 * painted : shaded < 0.12 * skin) goto done;

    int R = (int)lround(rx / 40);
    if (R < 2) R = 2;
    double rho = rx / 12 < 3 ? 3 : rx / 12;
    // The skin's level and color at large, to be raised; what's finer than that, the face's own modelling and its
    // texture, rides on it and is kept. Smoothed over a quarter of the face's half width, among skin of about its
    // own level (within half a stop or so: levels a step of 0.5 apart, each smoothed by itself, and each pixel
    // weighed between its two), so a shadow's edge stays an edge and the side of a nose is the nose's.
    {
        const float step = 0.5f;
        int levels = (int)ceilf((span + 2.0f) / step) + 1;
        if (levels > 16) levels = 16;
        float top = 0.5f;                                             // (the brightest level, over the sun's)
        float *num[3] = {fnew(n), fnew(n), fnew(n)}, *all = fnew(n);
        for (int k = 0; k < levels; k++) {
            for (long i = 0; i < n; i++) {
                float t = 1 - fabsf(clampf((top - (lum[i] - lumT)) / step, 0, (float)(levels - 1)) - (float)k);
                wk[i] = conf[i] * (t > 0 ? t : 0);
            }
            memcpy(den, wk, sizeof(float) * (size_t)n);
            blur(den, tmp, w, h, rx / 4);
            for (long i = 0; i < n; i++) {
                float t = 1 - fabsf(clampf((top - (lum[i] - lumT)) / step, 0, (float)(levels - 1)) - (float)k);
                if (t > 0) all[i] += t * den[i];
            }
            for (int ch = 0; ch < 3; ch++) {
                for (long i = 0; i < n; i++) mean[i] = lg[ch][i] * wk[i];
                blur(mean, tmp, w, h, rx / 4);
                for (long i = 0; i < n; i++) {
                    float t = 1 - fabsf(clampf((top - (lum[i] - lumT)) / step, 0, (float)(levels - 1)) - (float)k);
                    if (t > 0) num[ch][i] += t * mean[i];
                }
            }
        }
        for (long i = 0; i < n; i++) {
            for (int ch = 0; ch < 3; ch++) base[ch][i] = all[i] > 1e-3f ? num[ch][i] / all[i] : lg[ch][i];
        }
        for (int ch = 0; ch < 3; ch++) free(num[ch]);
        free(all);
    }
    // The sunlit skin's level and color round about (near, then farther, then the face's). Skin well in the sun,
    // for this: nearer the sun's own level than the level the two sides part at (what's just on the sun's side of
    // that is half in shade, the soft edge of a shadow, and would bring the mark down). Under paint with no parting
    // by level, what isn't painted.
    for (long i = 0; i < n; i++) wk[i] = conf[i] * (parted ? smoothstep(0.75f * split, 0.45f * split, lum[i] - lumT) : IN_SUN(i));
    double lit_all = 0, lit_mean[3] = {0, 0, 0};
    for (long i = 0; i < n; i++) { lit_all += wk[i]; for (int ch = 0; ch < 3; ch++) lit_mean[ch] += wk[i] * lg[ch][i]; }
    if (lit_all < 16) goto done;
    for (int ch = 0; ch < 3; ch++) {
        weighted_blur(lg[ch], wk, w, h, 6 * R, near[ch], den, tmp);
        weighted_blur(lg[ch], wk, w, h, 16 * R, mean, frac, tmp);
        for (long i = 0; i < n; i++) {
            float ka = clampf(den[i] / 0.12f, 0, 1), kb = clampf(frac[i] / 0.04f, 0, 1);
            near[ch][i] = near[ch][i] * ka + (1 - ka) * (mean[i] * kb + (1 - kb) * (float)(lit_mean[ch] / lit_all));
        }
    }
    // How much of the skin nearby is in shade: a small dark mark among sunlit skin isn't a shadow (a wrinkle). And
    // how much nearby is skin at all: the dark between the hairs of a beard isn't one either.
    // (Counted over a fair way round, a fifth of the face's half width.)
    for (long i = 0; i < n; i++) mean[i] = IN_SHADE(i);
    weighted_blur(mean, conf, w, h, 2.4 * rho, frac, den, tmp);
    for (long i = 0; i < n; i++) frac[i] = smoothstep(0.3f, 0.5f, frac[i]) * smoothstep(0.1f, 0.3f, den[i]);
    // (Not under paint: what's painted is a shadow on somebody's word, however small or thin. `support` is free
    // for the paint, softened, till it's wanted.)
    if (says) {
        for (long i = 0; i < n; i++) support[i] = limit[i] ? 1.0f : 0.0f;
        blur(support, tmp, w, h, R);
        for (long i = 0; i < n; i++) {
            float told = support[i] * smoothstep(0.1f, 0.3f, den[i]);
            if (told > frac[i]) frac[i] = told;
        }
    }
    DUMP("protect", frac, 1);
    // The skin's hue at each level, from the skin that's in the sun: it's paler the brighter it is, so shade
    // raised to a level takes the hue the face's own skin has at that level, not the hue of the brightest skin
    // near it. (Steps of 0.15 down from a little above the sun's level; a step with no skin takes its neighbor's.)
    enum { HUES = 14 };
    double hue_sum[HUES][3] = {{0}}, hue_n[HUES] = {0};
    for (long i = 0; i < n; i++) {
        float c = conf[i] * (parted ? smoothstep(0.75f * split, 0.45f * split, lum[i] - lumT) : IN_SUN(i));
        if (c <= 0) continue;
        float l = LUM[0] * lg[0][i] + LUM[1] * lg[1][i] + LUM[2] * lg[2][i];
        int k = clampi((int)((0.3f - l) / 0.15f), 0, HUES - 1);
        hue_n[k] += c;
        for (int ch = 0; ch < 3; ch++) hue_sum[k][ch] += c * (lg[ch][i] - l);
    }
    float hues[HUES][3];
    for (int k = 0; k < HUES; k++) {
        int from = -1;
        for (int d = 0; d < HUES && from < 0; d++) {
            if (k - d >= 0 && hue_n[k - d] >= 30) from = k - d;
            else if (k + d < HUES && hue_n[k + d] >= 30) from = k + d;
        }
        for (int ch = 0; ch < 3; ch++) hues[k][ch] = from < 0 ? 0 : (float)(hue_sum[from][ch] / hue_n[from]);
    }
    // What each pixel of skin is raised by: to the level of the sunlit skin near it (less a little: `tau`), but
    // skin deeper in shade than the face's commonest keeps a part of the extra, and past a point all of it.
    float Dt = -logf(tau), DS = -logf(SpL);
    for (long i = 0; i < n; i++) {
        float cl = 0, bl = 0;
        for (int ch = 0; ch < 3; ch++) { cl += LUM[ch] * near[ch][i]; bl += LUM[ch] * base[ch][i]; }
        float D = cl - bl;
        float up = softplus(D - Dt, 0.1f) - kappa * softplus(D - DS, 0.1f) - (1 - kappa) * softplus(D - DS - 1.2f, 0.1f);
        up = clampf(up, 0, 3.5f) * frac[i];
        float at = (0.3f - (bl + up)) / 0.15f - 0.5f;
        int k0 = clampi((int)floorf(at), 0, HUES - 1), k1 = clampi(k0 + 1, 0, HUES - 1);
        float tk = clampf(at - (float)k0, 0, 1), hue = clampf(up / 0.3f, 0, 1);
        // (Its own hue, all but pixel by pixel, is what's brought to that: the edge of a hard shadow on skin is
        // redder than either side of it, and raised with the hue of the skin about it would show as a line.)
        for (int ch = 0; ch < 3; ch++) {
            float want = hues[k0][ch] * (1 - tk) + hues[k1][ch] * tk;
            g[ch][i] = up + hue * (want - ((ls[ch][i] - T[ch]) - (lum[i] - lumT)));
        }
    }
    // Carried to what isn't skin from the skin round it, and to nothing far from skin, or outside the face, or
    // (painted) outside the paint.
    //
    // What isn't surely skin is raised as the skin round it is, but not past the level that skin is raised to: so
    // a brow in the shade goes with the shade, and the half-lit edge of a shadow (redder than skin, and not
    // counted as skin) comes up to the sunlit side's level and not beyond it.
    memcpy(support, conf, sizeof(float) * (size_t)n);
    blur(support, tmp, w, h, 1);
    for (long i = 0; i < n; i++) support[i] = clampf((support[i] - 0.3f) / 0.4f, 0, 1);      // (how far its own)
    // What has skin all round it, an eye, lips, a brow, a mustache, the rim of a pair of glasses: what a closing
    // of the skin by a seventh of the face's half width takes in (worked out a quarter the size: it needn't be
    // fine). A dark lens is too big for that, and so is a beard. Into `sv`, which is done with.
    {
        const int q = 4;
        int w4 = (w + q - 1) / q, h4 = (h + q - 1) / q, r4 = (int)lround(rx * 0.14 / q);
        if (r4 < 1) r4 = 1;
        long n4 = (long)w4 * h4;
        float *small = fnew(n4), *count = fnew(n4);
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) { long j = (long)(y / q) * w4 + x / q; small[j] += conf[(long)y * w + x]; count[j] += 1; }
        }
        for (long j = 0; j < n4; j++) small[j] /= count[j] > 0 ? count[j] : 1;
        extreme(small, count, w4, h4, r4, 1);
        extreme(small, count, w4, h4, r4, -1);
        for (int y = 0; y < h; y++) {
            float fy = ((float)y + 0.5f) / q - 0.5f;
            int y0 = clampi((int)floorf(fy), 0, h4 - 1), y1 = clampi(y0 + 1, 0, h4 - 1);
            float ty = clampf(fy - (float)y0, 0, 1);
            for (int x = 0; x < w; x++) {
                float fx = ((float)x + 0.5f) / q - 0.5f;
                int x0 = clampi((int)floorf(fx), 0, w4 - 1), x1 = clampi(x0 + 1, 0, w4 - 1);
                float tx = clampf(fx - (float)x0, 0, 1);
                sv[(long)y * w + x] = (small[(long)y0 * w4 + x0] * (1 - tx) + small[(long)y0 * w4 + x1] * tx) * (1 - ty)
                    + (small[(long)y1 * w4 + x0] * (1 - tx) + small[(long)y1 * w4 + x1] * tx) * ty;
            }
        }
        free(small); free(count);
        blur(sv, tmp, w, h, rx / 25 < 2 ? 2 : rx / 25);               // (its corners rounded)
    }
    DUMP("within", sv, 1);
    for (int ch = 0; ch < 3; ch++) {
        // (The skin's round it: near, or a little farther, or, in the middle of a wide mouth or a large eye,
        // farther still.)
        weighted_blur(g[ch], conf, w, h, 16 * R, base[ch], den, tmp);
        weighted_blur(g[ch], conf, w, h, 6 * R, wk, frac, tmp);
        for (long i = 0; i < n; i++) {
            float k6 = clampf(frac[i] / 0.1f, 0, 1);
            base[ch][i] = wk[i] * k6 + (1 - k6) * (den[i] > 1e-4f ? base[ch][i] : 0);
        }
        weighted_blur(g[ch], conf, w, h, 2 * R, mean, den, tmp);
        for (long i = 0; i < n; i++) {
            float k2 = clampf(den[i] / 0.3f, 0, 1);
            base[ch][i] = mean[i] * k2 + (1 - k2) * base[ch][i];
        }
        // (Past the face's ellipse by a third above and to the sides, for a forehead and the cheeks' edges;
        // below, by little: under the chin is the neck, whose shade is the chin's and stays.)
        if (ch == 2) for (long i = 0; i < n; i++) {
            float below = down[i] / (e[i] > 1e-3f ? e[i] : 1e-3f);
            float reach = 1.3f - 0.2f * smoothstep(0.3f, 0.9f, below);
            // (The eye this is nearer to. Round one that's surely behind a lens only what's surely skin is raised:
            // the lens stays, and its rim with it. Round a bare one everything is, wherever it lies: in a face
            // seen from one side the far eye is at the face's edge, with no skin beyond it. Round one that isn't
            // to be told, what the skin encloses is: a bare eye's own parts are small, a lens isn't.)
            float is_bare = 0, is_lens = 0, away = zone[i];
            if (eyes) {
                double qx = (double)(i % w) + 0.5 - eyes[0], qy = (double)(i / w) + 0.5 - eyes[1];
                double rx2 = (double)(i % w) + 0.5 - eyes[2], ry2 = (double)(i / w) + 0.5 - eyes[3];
                int first = qx * qx + qy * qy < rx2 * rx2 + ry2 * ry2;
                is_bare = first ? bare[0] : bare[1]; is_lens = first ? lens[0] : lens[1];
            }
            float open = away + (1 - away) * (1 - is_lens);
            // (Skin's own rim, left out above, comes back with a quarter of what's round it skin; what isn't of
            // skin's hue, the wall beside a cheek, wants more.)
            float among = clampf((den[i] - (0.4f - 0.15f * loose[i])) / 0.3f, 0, 1) * open, within = smoothstep(0.5f, 0.8f, sv[i]) * open;
            if ((1 - away) * is_bare > within) within = (1 - away) * is_bare;
            if (support[i] > among) among = support[i];
            // (And the mouth, wherever it is: its far corner too may be at the face's edge.)
            if (mouth) {
                double qx = (double)(i % w) + 0.5 - mouth[0], qy = (double)(i / w) + 0.5 - mouth[1];
                double along = (qx * ux + qy * uy) / 0.62, across = (qx * vx + qy * vy) / 0.3;
                float lips = 1 - clampf((float)(sqrt(along * along + across * across) / eye_apart - 0.8) / 0.2f, 0, 1);
                if (lips > within) within = lips;
            }
            frac[i] = (among > within ? among : within) * clampf((reach - e[i]) / 0.25f, 0, 1);
        }
    }
    for (long i = 0; i < n; i++) {
        float round_it = LUM[0] * base[0][i] + LUM[1] * base[1][i] + LUM[2] * base[2][i];
        float cl = LUM[0] * near[0][i] + LUM[1] * near[1][i] + LUM[2] * near[2][i];
        // (Its own level, or the level about it if that's brighter: a bright thing beside a dark one, a wall next
        // to hair, mustn't be taken for dark.)
        float own = LUM[0] * lg[0][i] + LUM[1] * lg[1][i] + LUM[2] * lg[2][i], about = lum[i] - lumT;
        float need = cl - Dt - (own > about ? own : about);
        float part = round_it > 0.02f ? clampf(need / round_it, 0, 1) : 1;
        float up = 0;
        for (int ch = 0; ch < 3; ch++) {
            g[ch][i] = g[ch][i] * support[i] + (1 - support[i]) * base[ch][i] * part;
            up += LUM[ch] * g[ch][i];
        }
        // And nothing past the sunlit skin's own level, whatever it's taken for: the half-lit edge of a hard
        // shadow, raised as the shade beside it is, would stand out as a bright line.
        float most = need + 0.25f > 0 ? need + 0.25f : 0;
        if (up > most) { for (int ch = 0; ch < 3; ch++) g[ch][i] *= most / up; up = most; }
        // And what's raised much, and comes out near skin's hue, comes out at it: that edge is redder than the
        // skin either side, and isn't surely skin, so it was raised as the skin round it and kept its red.
        if (up > 0.02f) {
            float at = (0.3f - (lum[i] - lumT + up)) / 0.15f - 0.5f;
            int k0 = clampi((int)floorf(at), 0, HUES - 1), k1 = clampi(k0 + 1, 0, HUES - 1);
            float tk = clampf(at - (float)k0, 0, 1), dev[3];
            for (int ch = 0; ch < 3; ch++) {
                float want = hues[k0][ch] * (1 - tk) + hues[k1][ch] * tk;
                dev[ch] = (ls[ch][i] - T[ch]) - (lum[i] - lumT) + (g[ch][i] - up) - want;
            }
            float far = sqrtf((dev[0] - dev[1]) * (dev[0] - dev[1]) + (dev[2] - dev[1]) * (dev[2] - dev[1]));
            // (Near skin's hue; or a thin line in the skin, of whatever hue: that edge can be very red indeed.)
            // And however far from skin's hue it is, it comes out no farther than lips are: the band along a
            // shadow's edge on skin can be many pixels wide and very red, and raised as it is would glow.
            float near_hue = 1 - smoothstep(0.3f, 0.45f, far);
            float all = near_hue > thin_gap[i] ? near_hue : thin_gap[i];
            // (That's for what's redder than skin. An eye's blue or gray, and its white, keep their own.)
            float some = far > 0.25f ? (1 - 0.25f / far) * smoothstep(0, 0.1f, dev[0] - dev[1]) : 0;
            float wt = clampf(up / 0.3f, 0, 1) * (all + (1 - all) * some);
            for (int ch = 0; ch < 3; ch++) g[ch][i] -= wt * dev[ch];
        }
        support[i] = frac[i];
    }
    if (limit) {
        for (long i = 0; i < n; i++) mean[i] = limit[i] ? 1.0f : 0.0f;
        blur(mean, tmp, w, h, R);
        for (long i = 0; i < n; i++) support[i] *= smoothstep(0.25f, 0.75f, mean[i]);
    }
    plan->w = w; plan->h = h; plan->bright = 0;
    plan->alpha = fnew(n); plan->guard = fnew(n);
    long lifted = 0, could = 0;
    for (int ch = 0; ch < 3; ch++) { plan->off[ch] = fnew(n); plan->slope[ch] = fnew(n); }
    for (long i = 0; i < n; i++) {
        float most = 0, up = 0;
        for (int ch = 0; ch < 3; ch++) {
            float v = g[ch][i] * support[i];
            plan->off[ch][i] = v; plan->slope[ch][i] = 1;
            up += LUM[ch] * v;
            if (fabsf(v) > most) most = fabsf(v);
        }
        mean[i] = most;
        lifted += up > 0.22f;
        could += says && limit[i] && support[i] > 0.5f;
    }
    // (The lifted picture's wherever anything near is changed, however little: where a slight lift began would
    // show as a line otherwise. Skin that nothing near changes keeps the picture's own pixels.)
    blur(mean, tmp, w, h, R);
    for (long i = 0; i < n; i++) plan->alpha[i] = clampf(support[i] * 3, 0, 1) * clampf(mean[i] / 0.01f, 0, 1);
    DUMP("support", support, 1);
#ifdef IV_SHADOW_LAB
    for (long i = 0; i < n; i++) mean[i] = LUM[0] * plan->off[0][i] + LUM[1] * plan->off[1][i] + LUM[2] * plan->off[2][i];
    DUMP("up", mean, 0.5f);
#endif
    TRACE("  face: %ld pixels of %ld in the face raised by a quarter or more\n", lifted, in_face);
    // (Something to show for it: a twentieth of the face, at least; or, painted, a fifth of what the paint could
    // reach. Less is a face evenly lit with a strand of hair across it.)
    if (says ? lifted * 5 >= could && lifted >= 16 : lifted * 20 >= in_face) status = 0;
    else { plan_free(plan); memset(plan, 0, sizeof(*plan)); }
done:
    for (int ch = 0; ch < 3; ch++) { free(lg[ch]); free(ls[ch]); free(base[ch]); free(near[ch]); free(g[ch]); }
    free(tmp); free(e); free(lum); free(down); free(zone); free(pick); free(joined);
    free(sv); free(conf); free(mean); free(den); free(wk); free(frac); free(support); free(thin_gap); free(in_sun); free(in_shade); free(loose);
    return status;
}

typedef struct {
    float *rgba;
    uint8_t *cover;
    int W, H, X0, Y0, FW, FH;
    const Plan *plan;
} Apply;

static inline float sample(const float *a, int w, int x0, int x1, int y0, int y1, float tx, float ty) {
    float top = a[(long)y0 * w + x0] * (1 - tx) + a[(long)y0 * w + x1] * tx;
    float bot = a[(long)y1 * w + x0] * (1 - tx) + a[(long)y1 * w + x1] * tx;
    return top * (1 - ty) + bot * ty;
}

static void apply_row(void *context, size_t row) {
    Apply *a = (Apply *)context;
    const Plan *p = a->plan;
    int Y = (int)row, W = a->W, w = p->w, h = p->h;
    float fy = ((float)(a->Y0 + Y) + 0.5f) * (float)h / (float)a->FH - 0.5f;
    int y0 = clampi((int)floorf(fy), 0, h - 1), y1 = clampi(y0 + 1, 0, h - 1);
    float ty = clampf(fy - (float)y0, 0, 1);
    for (int X = 0; X < W; X++) {
        float fx = ((float)(a->X0 + X) + 0.5f) * (float)w / (float)a->FW - 0.5f;
        int x0 = clampi((int)floorf(fx), 0, w - 1), x1 = clampi(x0 + 1, 0, w - 1);
        float tx = clampf(fx - (float)x0, 0, 1);
        float alpha = sample(p->alpha, w, x0, x1, y0, y1, tx, ty);
        long i = (long)Y * W + X;
        if (alpha <= 0.004f) { a->cover[i] = 0; continue; }
        float *px = a->rgba + i * 4;
        float out[3], lum = 0;
        // (A file can hold any value, infinity too: see the small copy's.)
        float in[3];
        for (int ch = 0; ch < 3; ch++) in[ch] = !(px[ch] > 0) ? 0 : p->surface && px[ch] > 1000 ? 1000 : px[ch];
        for (int ch = 0; ch < 3; ch++) {
            float off = sample(p->off[ch], w, x0, x1, y0, y1, tx, ty), slope = sample(p->slope[ch], w, x0, x1, y0, y1, tx, ty);
            float v = expf(off + slope * logf(in[ch] + EPS)) - EPS;
            out[ch] = v > 0 ? v : 0;
            lum += LUM[ch] * out[ch];
        }
        // Too bright to be a matte thing in shade (a reflection, a lamp): left as it is. Too bright, that is, for
        // this picture: an HDR photo's sunlit ground is itself brighter than white, and shade is lifted to that.
        float guard = sample(p->guard, w, x0, x1, y0, y1, tx, ty);
        float top = p->bright > 0.75f ? p->bright / 0.75f : 1;
        if (p->surface) {
            // (On one surface it's known what that is in the sun. Its color is: the shade's speckle, a photo's blocks
            // of color that nobody sees in the dark, is taken down to what the sunlit side has, and what's of
            // another color for certain, a hair or a print, keeps its own, but not at another thing's edge, where
            // it's that thing's. And how bright it gets: a spot of light in an arm's shadow would come out far
            // brighter, and a beard's edge. It's lifted to that, and never made darker than it was.)
            float beside = sample(p->beside, w, x0, x1, y0, y1, tx, ty), level = sample(p->level, w, x0, x1, y0, y1, tx, ty);
            float hue[3], off[3], mean = 0, was = 0, far = 0;
            for (int ch = 0; ch < 3; ch++) {
                hue[ch] = sample(p->hue[ch], w, x0, x1, y0, y1, tx, ty);
                off[ch] = logf(out[ch] + EPS);
                mean += off[ch] / 3;
                was += logf(in[ch] + EPS) / 3;
            }
            float before = 0;
            for (int ch = 0; ch < 3; ch++) {
                off[ch] -= mean + hue[ch]; far += off[ch] * off[ch];
                float e = logf(in[ch] + EPS) - was - hue[ch];
                before += e * e;
            }
            // (In the soft edge what's lit already, the tip of a hair, isn't in the shade's blue, and with that taken
            // off it came out yellow: there no color ends further from the surface's than it was.)
            far = sqrtf(far); before = sqrtf(before);
            if (far > before && !p->by_edge) {
                float less = 1 + sample(p->edge, w, x0, x1, y0, y1, tx, ty) * (before / far - 1);
                for (int ch = 0; ch < 3; ch++) off[ch] *= less;
                far *= less;
            }
            float keep = p->speckle + (1 - p->speckle) * (1 - beside) * smoothstep(p->sure, 2 * p->sure, far);
            float most = logf(1.1f * p->bright + EPS);
            if (level + p->above < most) most += beside * (level + p->above - most);
            float to = mean > most ? most + 0.2f * (1 - expf(-(mean - most) / 0.2f)) : mean;
            if (to < was) to = was < mean ? was : mean;
            for (int ch = 0; ch < 3; ch++) {
                float v = expf(to + hue[ch] + keep * off[ch]) - EPS;
                out[ch] = v > 0 ? v : 0;
            }
        } else {
            alpha *= 1 - guard * smoothstep(0.85f * top, 1.8f * top, lum);
        }
        int c = (int)(alpha * 255 + 0.5f);
        if (c <= 0) { a->cover[i] = 0; continue; }
        a->cover[i] = (uint8_t)(c > 255 ? 255 : c);
        px[0] = out[0]; px[1] = out[1]; px[2] = out[2];
    }
}

struct iv_shadow_plan { Plan plan; };

/// What a plan changes: where any of the lifted picture shows, and a pixel around it (it's carried up smoothly).
/// Returns 0 if that's nowhere.
static int plan_bounds(const Plan *p, double bounds[4]) {
    int width = p->w, height = p->h, x0 = width, x1 = -1, y0 = height, y1 = -1;
    for (int yy = 0; yy < height; yy++) {
        for (int xx = 0; xx < width; xx++) {
            if (p->alpha[(long)yy * width + xx] <= 0.002f) continue;
            if (xx < x0) x0 = xx;
            if (xx > x1) x1 = xx;
            if (yy < y0) y0 = yy;
            if (yy > y1) y1 = yy;
        }
    }
    if (x1 < 0) return 0;
    x0 = clampi(x0 - 2, 0, width); y0 = clampi(y0 - 2, 0, height);
    x1 = clampi(x1 + 3, 0, width); y1 = clampi(y1 + 3, 0, height);
    bounds[0] = (double)x0 / width; bounds[1] = (double)y0 / height;
    bounds[2] = (double)(x1 - x0) / width; bounds[3] = (double)(y1 - y0) / height;
    return 1;
}

/// How far apart in hue two plans make what both of them lift: the middle difference, in log RGB.
static float hue_apart(float *const lin[3], const Plan *a, const Plan *b) {
    long n = (long)a->w * a->h, step = n / 100000 + 1, k = 0;
    float *v = (float *)malloc(sizeof(float) * (size_t)(n / step + 1));
    for (long i = 0; i < n; i += step) {
        if (a->alpha[i] < 0.9f || b->alpha[i] < 0.9f) continue;
        float e[3];
        for (int ch = 0; ch < 3; ch++) {
            float u = logf(lin[ch][i] + EPS);
            e[ch] = a->off[ch][i] + a->slope[ch][i] * u - b->off[ch][i] - b->slope[ch][i] * u;
        }
        v[k++] = sqrtf((e[0] - e[1]) * (e[0] - e[1]) + (e[2] - e[1]) * (e[2] - e[1]));
    }
    float apart = quantile(v, k, 0.5);
    TRACE("  on its surface: %ld points of it come out %.2f apart in hue from the first way's\n", k, apart);
    free(v);
    return apart;
}

/// `iv_shadow_plan_make`, or with `close` only by its edge, a close-up's way.
static int make_a_plan(const float *rgb, int width, int height, double x, double y, const uint8_t *limit, int close,
                       float *transfer, int have_transfer, iv_shadow_plan **made, double bounds[4]) {
    *made = NULL;
    bounds[0] = bounds[1] = bounds[2] = bounds[3] = 0;
    if (width < 32 || height < 32) return 1;
    long n = (long)width * height;
    float *lin[3] = {fnew(n), fnew(n), fnew(n)};
    for (long i = 0; i < n; i++) {
        for (int ch = 0; ch < 3; ch++) {
            float v = rgb[i * 3 + ch];
            // (No light less than none; more than white is fine, an HDR photo's highlights; but not without end,
            // which a file can hold and no sum survives. A value that isn't a number counts as none.)
            lin[ch][i] = v > 0 ? (v < 1000 ? v : 1000) : 0;
        }
    }
    uint8_t *lim = NULL;
    if (limit) {
        lim = bnew(n);
        for (long i = 0; i < n; i++) lim[i] = limit[i] > 127;
    }
    // A point is tried two ways: by how dark things are there, which is exact where it works (a shadow on paving,
    // on a wall); and, failing that, by the colors of the shade and of the sun, which a busy picture needs. The
    // first that comes to something is it.
    //
    // What's painted over is tried as it was painted; and if the edge that gives isn't the light's own for half
    // its length (a shadow circled, the paint running over the sunlit ground round it), trimmed to the shade in
    // it, which is taken if more of its edge is.
    //
    // A point that neither finds is tried a third way: by darkness again, taking the click at its word that it's
    // in shade (see `find_shadow`: a dark animal lying in the shadow, a wall behind it in its own shade). And one
    // that comes to nothing either, a fourth: the clicked surface alone (an arm's shadow on a shirt, among dark hair
    // and dark clothes). And a fifth: by its edge (a shadow on a bare arm, which is round and has no one level). What an
    // earlier way finds is found as it always was, but for the cases below.
    //
    // What's painted is tried a third time, by its edge, if the pairs of what came of it hardly agree. And a close-up
    // (`close`) is only tried by its edge, on two grids.
    int status = 1, first_way = 0, ways = lim ? 3 : 5;
    if (close) { first_way = 5; ways = 7; }
#ifdef IV_SHADOW_LAB
    if (getenv("IV_SHADOW_WAY")) { first_way = atoi(getenv("IV_SHADOW_WAY")); ways = first_way + 1; }
#endif
    // (A thing in a lifted shadow, painted over, is tried trimmed first: the paint round it runs over lifted ground,
    // and the first that comes to something is it. Its edge isn't the light's own either way.)
    int borrowed = lim && have_transfer == 2;
    iv_shadow_plan *chosen = NULL;
    float chosen_learned[IV_SHADOW_TRANSFER];
    for (int turn = first_way; turn < ways; turn++) {
        int way = lim && turn == 2 ? 4 : borrowed && ways - first_way == 3 ? 1 - turn : turn;
        // (Two finds aren't the last word: the clicked surface alone, or its edge, is tried as well. One with several things beside
        // it in the sun, a shirt and an arm: what the edge teaches is a mix of them, and the shirt can come out the
        // arm's color. The surface is it if by its own edge it comes out another color than the first made it. And
        // one that only just showed itself a shadow, dark hair and dark clothes in it with the shirt: the surface is
        // it if there's hardly a doubt about that.)
        int mixed = chosen && !lim && !chosen->plan.surface && chosen->plan.mixed;
        int weak = chosen && !lim && !chosen->plan.surface && chosen_learned[3 * LUT_N + 7] < 0.75f && chosen_learned[3 * LUT_N + 8] < 0.75f;
        int alone = mixed || weak;
        if (alone && way != 3 && !(mixed && way == 4)) continue;
        // (And what was painted, if its pairs hardly agree, is tried by its edge: paint that runs over a sleeve and a
        // shirt beside the arm it's meant for learns the arm's shadow from cloth.)
        int unsure = lim && way >= 4;
        if (unsure && (borrowed || (chosen && chosen_learned[3 * LUT_N + 7] >= 0.75f))) continue;
        if (chosen && !alone && !unsure && (!lim || borrowed || chosen_learned[3 * LUT_N + 8] >= 0.5f)) { if (lim) continue; break; }
        Found found = {0};
        TRACE("%s:\n", way >= 4 ? "by its edge" : lim ? (way ? "painted, trimmed" : "painted") : way == 3 ? "on its surface" : way == 2 ? "by darkness, the click at its word" : way ? "by color" : "by darkness");
        if (!find_shadow(lin, width, height, clampi((int)(x * width), 0, width - 1), clampi((int)(y * height), 0, height - 1), lim, way, &found)) continue;
#ifdef IV_SHADOW_LAB
        if (getenv("IV_SHADOW_DUMP")) {
            char name[1024];
            snprintf(name, sizeof(name), "%s-%d.pgm", getenv("IV_SHADOW_DUMP"), way);
            FILE *f = fopen(name, "wb");
            if (f) {
                fprintf(f, "P5\n%d %d\n255\n", found.gw, found.gh);
                for (long i = 0; i < (long)found.gw * found.gh; i++) fputc(found.shadow[i] ? 255 : 0, f);
                fclose(f);
            }
        }
#endif
        // (What an attempt learns is kept only if it comes to something: a failed one mustn't spoil what an earlier
        // shadow taught.)
        float learned[IV_SHADOW_TRANSFER];
        memcpy(learned, transfer, sizeof(learned));
        iv_shadow_plan *p = (iv_shadow_plan *)calloc(1, sizeof(iv_shadow_plan));
        int result = make_plan(lin, width, height, &found, learned, have_transfer, &p->plan);
        free(found.shadow);
        free(found.apart);
        free(found.deeper);
        if (result == 0) {
            int any = 0;
            for (long i = 0; i < n && !any; i++) any = p->plan.alpha[i] > 0.002f;
            if (!any) { plan_free(&p->plan); result = 1; }
        }
        if (result != 0) {
            free(p);
            if (!chosen) {
                status = result;
                for (int k = 7; k <= 9; k++) transfer[3 * LUT_N + k] = learned[3 * LUT_N + k];
            }
            continue;
        }
        // (And of what a mix of things beside it was learned from, the clicked patch by its edge is it, if there's no
        // doubt about that: an arm's shadow found with the watch on it and the shirt behind. Or if such a mix made it
        // more than twenty times as dark as in the sun, which no shadow is by day: an arm's, with black cloth in it.)
        const float *deep = chosen_learned + 3 * LUT_N + 3;
        int too_deep = chosen && deep[0] + deep[1] + deep[2] > 3 * 3.0f;
        if (alone && way == 4 ? !too_deep && (learned[3 * LUT_N + 7] < 0.95f || learned[3 * LUT_N + 8] < 0.85f) : alone && !(weak && learned[3 * LUT_N + 7] >= 0.95f && learned[3 * LUT_N + 8] >= 0.9f)
            && !(mixed && hue_apart(lin, &chosen->plan, &p->plan) >= 0.2f)) { plan_free(&p->plan); free(p); continue; }
        if (chosen) {
            if (!alone && !unsure && learned[3 * LUT_N + 8] <= chosen_learned[3 * LUT_N + 8]) { plan_free(&p->plan); free(p); continue; }
            plan_free(&chosen->plan);
            free(chosen);
        }
        chosen = p;
        memcpy(chosen_learned, learned, sizeof(learned));
        status = 0;
    }
    if (chosen) {
        plan_bounds(&chosen->plan, bounds);
        memcpy(transfer, chosen_learned, sizeof(chosen_learned));
        *made = chosen;
    }
    for (int ch = 0; ch < 3; ch++) free(lin[ch]);
    free(lim);
    return status;
}

int iv_shadow_plan_make(const float *rgb, int width, int height, double x, double y, const uint8_t *limit,
                        float *transfer, int have_transfer, iv_shadow_plan **made, double bounds[4]) {
    return make_a_plan(rgb, width, height, x, y, limit, 0, transfer, have_transfer, made, bounds);
}

int iv_shadow_plan_make_close(const float *rgb, int width, int height, double x, double y, const uint8_t *limit,
                              iv_shadow_plan **made, double bounds[4]) {
    float transfer[IV_SHADOW_TRANSFER] = {0};
    return make_a_plan(rgb, width, height, x, y, limit, 1, transfer, 0, made, bounds);
}

int iv_shadow_plan_make_face(const float *rgb, int width, int height, double x, double y, const uint8_t *limit,
                             const double face[10], iv_shadow_plan **made, double bounds[4]) {
    *made = NULL;
    bounds[0] = bounds[1] = bounds[2] = bounds[3] = 0;
    if (width < 32 || height < 32 || face[2] * width < 8 || face[3] * height < 8) return 2;
    long n = (long)width * height;
    float *lin[3] = {fnew(n), fnew(n), fnew(n)};
    for (long i = 0; i < n; i++) {
        for (int ch = 0; ch < 3; ch++) {
            float v = rgb[i * 3 + ch];
            lin[ch][i] = v > 0 ? (v < 1000 ? v : 1000) : 0;
        }
    }
    uint8_t *lim = NULL;
    if (limit) {
        lim = bnew(n);
        for (long i = 0; i < n; i++) lim[i] = limit[i] > 127;
    }
    TRACE("a face:\n");
    iv_shadow_plan *p = (iv_shadow_plan *)calloc(1, sizeof(iv_shadow_plan));
    double eyes[4] = {face[4] * width, face[5] * height, face[6] * width, face[7] * height}, mouth[2] = {face[8] * width, face[9] * height};
    int have_eyes = face[4] >= 0 && face[5] >= 0 && face[6] >= 0 && face[7] >= 0;
    int status = face_plan(lin, width, height, clampi((int)(x * width), 0, width - 1), clampi((int)(y * height), 0, height - 1), lim,
                           face[0] * width, face[1] * height, face[2] * width, face[3] * height, have_eyes ? eyes : NULL,
                           have_eyes && face[8] >= 0 && face[9] >= 0 ? mouth : NULL, &p->plan);
    if (status == 0 && !plan_bounds(&p->plan, bounds)) { plan_free(&p->plan); status = 2; }
    if (status == 0) *made = p;
    else free(p);
    for (int ch = 0; ch < 3; ch++) free(lin[ch]);
    free(lim);
    return status;
}

void iv_shadow_plan_apply(const iv_shadow_plan *plan, float *rgba, int width, int height, int x, int y, int full_width, int full_height,
                          uint8_t *cover) {
    Apply a = {rgba, cover, width, height, x, y, full_width, full_height, &plan->plan};
    dispatch_apply_f((size_t)height, DISPATCH_APPLY_AUTO, &a, apply_row);
}

void iv_shadow_plan_free(iv_shadow_plan *plan) {
    if (!plan) return;
    plan_free(&plan->plan);
    free(plan);
}
