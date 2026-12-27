// Draws a picture in pencil, one stroke at a time. See PencilDrawing.h, and "Pencil Sketch and Colored Pencil" in
// DEVELOPMENT.md for how it came to be this way.
//
// 1. The picture is simplified: texture that runs no particular way (cloth, skin) goes; strands and edges stay.
// 2. A tone plan says how dark each place should come out, with the same amount of pencil on the page whatever the
//    photo's exposure.
// 3. Strokes are laid at random places, along the way the picture runs there (hair, folds, water), or at the
//    hand's own slant where it runs no way at all, wherever the paper around is still lighter than the plan. So
//    tone comes from how closely the strokes lie, and paper shows between them.
// 4. Outlines go on last.
//
// Strokes are laid in square tiles, four rounds of tiles that don't touch each other, so many are drawn at once and
// the result is still the same every time.

#include "PencilDrawing.h"
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

typedef struct { float x, y; } Point;
typedef struct { uint32_t first; uint16_t count; uint8_t pencil; uint8_t line; float width, press, limit; } Stroke;
typedef struct { Stroke *strokes; Point *points; int count, room; uint32_t pointCount, pointRoom; int failed; } Pad;

struct IVDrawing {
    int width, height, colored;
    float unit, tooth;
    Stroke *strokes; Point *points; int count;
    float *grain;                       // the paper's height, 0…1, at the drawing's own size
    int bandCount; int *bandStart, *bandStrokes; // which strokes cross each band of rows, in order
};
enum { kBand = 32 };

#ifndef IV_TUNE
#define IV_TUNE(name, value) (value)
#endif

static inline float clampf(float v, float a, float b) { return v < a ? a : v > b ? b : v; }
static inline float smooth(float a, float b, float v) { v = clampf((v - a) / (b - a), 0, 1); return v * v * (3 - 2 * v); }
static inline float rnd(uint32_t *s) { *s ^= *s << 13; *s ^= *s >> 17; *s ^= *s << 5; return (float)(*s >> 8) / 16777216.f; }
static uint32_t seeded(uint32_t a, uint32_t b) {
    uint32_t h = a * 0x9E3779B1u ^ (b + 0x7F4A7C15u) * 0x85EBCA77u;
    h ^= h >> 15; h *= 0x2C1B3C6Du; h ^= h >> 12; h *= 0x297A2D39u; h ^= h >> 15;
    return h ? h : 1;
}
#define ROWS(n, y, ...) dispatch_apply((size_t)(n), DISPATCH_APPLY_AUTO, ^(size_t y##_) { int y = (int)y##_; __VA_ARGS__ })

// MARK: - The pencils

typedef struct { float r, g, b; } Pencil;
/// A set of colored pencils, each as the color it leaves pressed hard on white paper.
static const Pencil kPencils[] = {
    {0.98f, 0.86f, 0.20f}, {0.96f, 0.72f, 0.16f}, {0.95f, 0.52f, 0.14f}, {0.90f, 0.33f, 0.14f}, {0.84f, 0.16f, 0.16f}, {0.62f, 0.09f, 0.17f},
    {0.93f, 0.42f, 0.52f}, {0.96f, 0.70f, 0.66f}, {0.97f, 0.80f, 0.66f}, {0.86f, 0.60f, 0.44f}, {0.76f, 0.50f, 0.27f}, {0.60f, 0.35f, 0.20f},
    {0.42f, 0.25f, 0.17f}, {0.26f, 0.17f, 0.14f}, {0.72f, 0.64f, 0.42f}, {0.48f, 0.47f, 0.24f}, {0.66f, 0.80f, 0.28f}, {0.33f, 0.62f, 0.26f},
    {0.13f, 0.42f, 0.25f}, {0.10f, 0.26f, 0.20f}, {0.30f, 0.68f, 0.60f}, {0.12f, 0.50f, 0.56f}, {0.62f, 0.83f, 0.93f}, {0.34f, 0.65f, 0.88f},
    {0.14f, 0.42f, 0.76f}, {0.11f, 0.24f, 0.55f}, {0.11f, 0.14f, 0.30f}, {0.56f, 0.50f, 0.78f}, {0.38f, 0.24f, 0.56f}, {0.66f, 0.30f, 0.56f},
    {0.80f, 0.80f, 0.80f}, {0.58f, 0.59f, 0.61f}, {0.36f, 0.37f, 0.40f}, {0.14f, 0.14f, 0.16f},
};
enum { kPencilCount = sizeof kPencils / sizeof kPencils[0] };
static const float kPaper[3] = {0.985f, 0.977f, 0.955f}, kLead[3] = {0.13f, 0.13f, 0.15f};

// MARK: - Fields: one float per pixel

typedef struct { int W, H; size_t N; float unit; int failed; } Page;
static float *field(Page *p) { float *f = calloc(p->N, sizeof(float)); if (!f) p->failed = 1; return f; }

/// A Gaussian blur (three box blurs from a few pixels up), the edge drawn out. `from` may be `to`.
static void blur(Page *p, const float *from, float *to, float sigma) {
    int W = p->W, H = p->H;
    if (sigma < 0.25f) { if (from != to) memcpy(to, from, p->N * 4); return; }
    float *mid = field(p); if (!mid) return;
    if (sigma < 3) {
        int r = (int)ceilf(sigma * 3); float kernel[16], sum = 0; if (r > 15) r = 15;
        for (int i = 0; i <= r; i++) { kernel[i] = expf(-(float)(i * i) / (2 * sigma * sigma)); sum += i ? 2 * kernel[i] : kernel[i]; }
        for (int i = 0; i <= r; i++) kernel[i] /= sum;
        const float *k = kernel;
        ROWS(H, y,
            const float *s = from + (size_t)y * W; float *d = mid + (size_t)y * W;
            for (int x = 0; x < W; x++) {
                float v = s[x] * k[0];
                if (x >= r && x < W - r) for (int i = 1; i <= r; i++) v += k[i] * (s[x - i] + s[x + i]);
                else for (int i = 1; i <= r; i++) v += k[i] * (s[x - i < 0 ? 0 : x - i] + s[x + i >= W ? W - 1 : x + i]);
                d[x] = v;
            });
        ROWS(H, y,
            float *d = to + (size_t)y * W; const float *c = mid + (size_t)y * W;
            for (int x = 0; x < W; x++) d[x] = c[x] * k[0];
            for (int i = 1; i <= r; i++) {
                const float *a = mid + (size_t)(y - i < 0 ? 0 : y - i) * W; const float *b = mid + (size_t)(y + i >= H ? H - 1 : y + i) * W;
                for (int x = 0; x < W; x++) d[x] += k[i] * (a[x] + b[x]);
            });
    } else {
        float *src = field(p); if (!src) { free(mid); return; }
        memcpy(src, from, p->N * 4);
        // Three boxes whose widths together have the Gaussian's spread.
        int lo = (int)floorf(sqrtf(4 * sigma * sigma + 1)); if (lo % 2 == 0) lo--;
        int m = (int)roundf((12 * sigma * sigma - 3 * lo * lo - 12 * lo - 9) / (-4.f * lo - 4));
        for (int pass = 0; pass < 3; pass++) {
            int r = ((pass < m ? lo : lo + 2) - 1) / 2; float inv = 1.f / (2 * r + 1);
            ROWS(H, y,
                const float *s = src + (size_t)y * W; float *d = mid + (size_t)y * W;
                double v = 0; for (int i = -r; i <= r; i++) v += s[i < 0 ? 0 : i >= W ? W - 1 : i];
                for (int x = 0; x < W; x++) { d[x] = (float)(v * inv); v += s[x + r + 1 >= W ? W - 1 : x + r + 1] - s[x - r < 0 ? 0 : x - r]; });
            int strips = (W + 63) / 64;
            ROWS(strips, t,
                int x0 = t * 64; int x1 = x0 + 64 > W ? W : x0 + 64; double v[64];
                for (int x = x0; x < x1; x++) v[x - x0] = 0;
                for (int i = -r; i <= r; i++) { const float *s = mid + (size_t)(i < 0 ? 0 : i >= H ? H - 1 : i) * W; for (int x = x0; x < x1; x++) v[x - x0] += s[x]; }
                for (int y = 0; y < H; y++) {
                    float *d = src + (size_t)y * W;
                    const float *in = mid + (size_t)(y + r + 1 >= H ? H - 1 : y + r + 1) * W; const float *out = mid + (size_t)(y - r < 0 ? 0 : y - r) * W;
                    for (int x = x0; x < x1; x++) { d[x] = (float)(v[x - x0] * inv); v[x - x0] += in[x] - out[x]; }
                });
        }
        memcpy(to, src, p->N * 4); free(src);
    }
    free(mid);
}

static inline float at(const Page *p, const float *f, float x, float y) {
    x = clampf(x, 0, p->W - 1); y = clampf(y, 0, p->H - 1);
    int i = (int)x, j = (int)y, i1 = i + 1 < p->W ? i + 1 : i, j1 = j + 1 < p->H ? j + 1 : j; float u = x - i, v = y - j;
    const float *a = f + (size_t)j * p->W, *b = f + (size_t)j1 * p->W;
    return (1 - v) * ((1 - u) * a[i] + u * a[i1]) + v * ((1 - u) * b[i] + u * b[i1]);
}

/// Which way the picture runs at each pixel (along edges and strands, not across them), and how surely.
typedef struct { float *x, *y, *sure; } Flow;
static void freeFlow(Flow f) { free(f.x); free(f.y); free(f.sure); }

/// From doubled angles (so that a direction and its opposite are the same) to directions, in place.
static void settle(Page *p, Flow f) {
    int W = p->W;
    ROWS(p->H, j, for (size_t i = (size_t)j * W; i < (size_t)(j + 1) * W; i++) {
        // Half the angle, without an arctangent for every pixel.
        float c = f.x[i]; float s = f.y[i]; float l = sqrtf(c * c + s * s);
        if (l < 1e-9f) { f.x[i] = 1; f.y[i] = 0; continue; }
        c /= l; float hx = sqrtf(fmaxf(0, (1 + c) * 0.5f)); float hy = sqrtf(fmaxf(0, (1 - c) * 0.5f));
        f.x[i] = hx; f.y[i] = s < 0 ? -hy : hy;
    });
}

/// `weak`: how faint a difference in tone is still taken for a direction. `doubled`: leaves the angles doubled, to be blended with others before `settle`.
static Flow flowOf(Page *p, const float *g, float before, float spread, float weak, int doubled) {
    int W = p->W, H = p->H;
    Flow f = {field(p), field(p), field(p)}; float *b = field(p);
    if (p->failed) { free(b); return f; }
    blur(p, g, b, before);
    float *xx = f.x, *xy = f.y, *yy = f.sure;
    ROWS(H, y,
        if (y == 0 || y == H - 1) return;
        const float *u = b + (size_t)(y - 1) * W; const float *c = u + W; const float *d = c + W; size_t o = (size_t)y * W;
        for (int x = 1; x < W - 1; x++) {
            float gx = (u[x + 1] + 2 * c[x + 1] + d[x + 1] - u[x - 1] - 2 * c[x - 1] - d[x - 1]) / 8;
            float gy = (d[x - 1] + 2 * d[x] + d[x + 1] - u[x - 1] - 2 * u[x] - u[x + 1]) / 8;
            float m = 1 / sqrtf(gx * gx + gy * gy + 4e-4f);   // so that one hard edge doesn't outvote what's around it
            xx[o + x] = gx * gx * m; xy[o + x] = gx * gy * m; yy[o + x] = gy * gy * m;
        });
    free(b);
    blur(p, xx, xx, spread); blur(p, xy, xy, spread); blur(p, yy, yy, spread);
    ROWS(H, j, for (size_t i = (size_t)j * W; i < (size_t)(j + 1) * W; i++) {
        float d = yy[i] - xx[i]; float o = -2 * xy[i]; float l = sqrtf(d * d + o * o); float t = xx[i] + yy[i];
        f.sure[i] = l / (t + 1e-6f) * smooth(weak, weak * 7.5f, t);
        if (l < 1e-9f) { f.x[i] = 1; f.y[i] = 0; } else { f.x[i] = d / l; f.y[i] = o / l; }
    });
    if (!doubled) settle(p, f);
    return f;
}

static inline void heading(const Page *p, const Flow *f, float x, float y, float *dx, float *dy) {
    size_t i = (size_t)(int)clampf(y, 0, p->H - 1) * p->W + (int)clampf(x, 0, p->W - 1);
    float a = f->x[i], b = f->y[i];
    if (a * *dx + b * *dy < 0) { a = -a; b = -b; }
    *dx = a; *dy = b;
}

/// Averaged along the flow: strands and edges stay as they are, and what lies across them goes.
static float *along(Page *p, const float *g, const Flow *flow, float sigma) {
    int W = p->W, H = p->H, r = (int)ceilf(sigma * 2); float *o = field(p); if (!o) return NULL;
    float weights[64]; if (r > 63) r = 63;
    for (int i = 0; i <= r; i++) weights[i] = expf(-(float)(i * i) / (2 * sigma * sigma));
    const float *k = weights; const Flow f = *flow;
    ROWS(H, y, for (int x = 0; x < W; x++) {
        float t = g[(size_t)y * W + x]; float w = 1;
        for (int s = -1; s <= 1; s += 2) {
            float qx = x; float qy = y; float dx = 1; float dy = 0; heading(p, &f, x, y, &dx, &dy); dx *= s; dy *= s;
            for (int i = 1; i <= r; i++) {
                heading(p, &f, qx, qy, &dx, &dy); qx += dx; qy += dy;
                if (qx < 0 || qy < 0 || qx > W - 1 || qy > H - 1) break;
                t += k[i] * at(p, g, qx, qy); w += k[i];
            }
        }
        o[(size_t)y * W + x] = t / w;
    });
    return o;
}

/// Flat where it's nearly flat, with its edges kept (a guided filter, by itself).
static float *flattened(Page *p, const float *g, float sigma, float eps) {
    float *m = field(p), *v = field(p), *a = field(p), *b = field(p);
    if (p->failed) { free(m); free(v); free(a); free(b); return NULL; }
    size_t N = p->N;
    for (size_t i = 0; i < N; i++) v[i] = g[i] * g[i];
    blur(p, g, m, sigma); blur(p, v, v, sigma);
    for (size_t i = 0; i < N; i++) { float q = fmaxf(0, v[i] - m[i] * m[i]); a[i] = q / (q + eps); b[i] = m[i] * (1 - a[i]); }
    blur(p, a, a, sigma); blur(p, b, b, sigma);
    for (size_t i = 0; i < N; i++) m[i] = a[i] * g[i] + b[i];
    free(v); free(a); free(b);
    return m;
}

// MARK: - Laying strokes

/// What's on the paper so far. `wax`: how covered each pixel is (for graphite, how dark). `cells`: the average
/// over small squares, which is what a stroke goes by: at two sizes, the larger for broad tone.
typedef struct {
    int size, across, down; float *wax; float *color;
} Cells;
typedef struct {
    Page *page; const float *grain; float tooth; float *wax; float *color; Cells cells[2]; int colored;
} Paper;

/// Scratch for one stroke: how hard each pixel is pressed on.
typedef struct { float *press; int *stamp; int *list; int turn, x0, y0, w, h; } Hand;
static int openHand(Hand *h, int w, int hgt) {
    h->w = w; h->h = hgt; h->turn = 0; size_t n = (size_t)w * hgt;
    h->press = malloc(n * 4); h->stamp = calloc(n, 4); h->list = malloc(n * 4);
    return h->press && h->stamp && h->list;
}
static void closeHand(Hand *h) { free(h->press); free(h->stamp); free(h->list); }

/// Presses the stroke into `h` (whose corner is at `x0`, `y0`), at `scale`; returns how many pixels it touches.
static int press(Hand *h, const Stroke *s, const Point *q, float scale) {
    int touched = 0, n = s->count; h->turn++;
    float half = s->width * 0.5f * scale;
    // (Below a pixel, a stroke gets fainter instead of thinner.)
    float faint = half < 0.5f ? half * 2 : 1; if (half < 0.5f) half = 0.5f;
    // Seen closer than it was drawn, a stroke's edge is soft, and the paper's grain breaks it up.
    float close = smooth(1.2f, 2.5f, scale), soft = 1 + close * half * IV_TUNE("SOFT", 0.7f); half += (soft - 1) * IV_TUNE("WIDEN", 0.7f);
    float in = s->line ? 0.2f : 0.15f, out = s->line ? 0.3f : 0.4f;
    for (int i = 0; i + 1 < n; i++) {
        float t0 = (float)i / (n - 1), t1 = (float)(i + 1) / (n - 1);
        float ax = q[i].x * scale - h->x0, ay = q[i].y * scale - h->y0, bx = q[i + 1].x * scale - h->x0 - ax, by = q[i + 1].y * scale - h->y0 - ay;
        float inv = 1 / (bx * bx + by * by + 1e-6f), r = half + 0.5f;
        int xa = (int)clampf(floorf(fminf(ax, ax + bx) - r), 0, h->w), xb = (int)clampf(ceilf(fmaxf(ax, ax + bx) + r), -1, h->w - 1);
        int ya = (int)clampf(floorf(fminf(ay, ay + by) - r), 0, h->h), yb = (int)clampf(ceilf(fmaxf(ay, ay + by) + r), -1, h->h - 1);
        if (xa > xb || ya > yb) continue;
        float p0 = smooth(0, in, t0 + 0.03f) * smooth(0, out, 1 - t0 + 0.03f), p1 = smooth(0, in, t1 + 0.03f) * smooth(0, out, 1 - t1 + 0.03f);
        for (int y = ya; y <= yb; y++) for (int x = xa; x <= xb; x++) {
            float u = clampf(((x - ax) * bx + (y - ay) * by) * inv, 0, 1), ex = x - ax - u * bx, ey = y - ay - u * by;
            float d2 = ex * ex + ey * ey; if (d2 >= r * r) continue;
            float taper = p0 + (p1 - p0) * u, edge = half * (0.65f + 0.35f * taper) + 0.5f - sqrtf(d2);
            if (edge <= 0) continue;
            float a = s->press * taper * faint * (edge < soft ? edge / soft : 1);
            int k = y * h->w + x;
            if (h->stamp[k] != h->turn) { h->stamp[k] = h->turn; h->press[k] = a; h->list[touched++] = k; }
            else if (a > h->press[k]) h->press[k] = a;
        }
    }
    return touched;
}

/// How much pencil a pixel takes, pressed on at `a`, on paper `g` high there and already `wax` covered.
static inline float taken(float a, float g, float wax, float limit, float tooth) {
    float reach = clampf(0.5f + (g - 0.5f) * 2.2f + (a - 0.5f) * 0.9f, 0, 1);   // a light hand only touches the paper's peaks
    return a * (1 - tooth + tooth * reach) * clampf((limit - wax) / limit, 0, 1);
}

/// Smooth noise, 0…1, one bump to a unit of `x` and `y`: the same place, the same value.
static inline float bump(int x, int y) { uint32_t h = (uint32_t)x * 0x9E3779B1u ^ (uint32_t)y * 0x85EBCA77u; h ^= h >> 15; h *= 0x2C1B3C6Du; h ^= h >> 13; return (float)(h >> 16) / 65535.f; }
static inline float noise(float x, float y) {
    int i = (int)x, j = (int)y; float u = x - i, v = y - j; u = u * u * (3 - 2 * u); v = v * v * (3 - 2 * v);
    return (1 - v) * ((1 - u) * bump(i, j) + u * bump(i + 1, j)) + v * ((1 - u) * bump(i, j + 1) + u * bump(i + 1, j + 1));
}

static float around(const Cells *c, const float *v, int k, int K, float x, float y) {
    float fx = clampf(x / c->size - 0.5f, 0, c->across - 1.001f), fy = clampf(y / c->size - 0.5f, 0, c->down - 1.001f);
    int i = (int)fx, j = (int)fy; float a = fx - i, b = fy - j; const float *q = v + ((size_t)j * c->across + i) * K + k; size_t d = (size_t)c->across * K;
    return (1 - b) * ((1 - a) * q[0] + a * q[K]) + b * ((1 - a) * q[d] + a * q[d + K]);
}

static void lay(Paper *p, Hand *h, const Stroke *s, const Point *q) {
    float x0 = 1e9f, y0 = 1e9f;
    for (int i = 0; i < s->count; i++) { x0 = fminf(x0, q[i].x); y0 = fminf(y0, q[i].y); }
    h->x0 = (int)floorf(x0 - s->width - 2); h->y0 = (int)floorf(y0 - s->width - 2);
    int n = press(h, s, q, 1), W = p->page->W, H = p->page->H; const Pencil *c = &kPencils[s->pencil];
    for (int i = 0; i < n; i++) {
        int k = h->list[i], x = k % h->w + h->x0, y = k / h->w + h->y0;
        if (x < 0 || y < 0 || x >= W || y >= H) continue;
        size_t o = (size_t)y * W + x; float a = taken(h->press[k], p->grain[o], p->wax[o], s->limit, p->tooth), was = p->wax[o];
        p->wax[o] = was + a * (1 - was);
        for (int g = 0; g < 2; g++) { Cells *e = &p->cells[g]; e->wax[(size_t)(y / e->size) * e->across + x / e->size] += (p->wax[o] - was) / (e->size * e->size); }
        if (!p->colored) continue;
        const float ink[3] = {c->r, c->g, c->b};
        for (int m = 0; m < 3; m++) {
            float v = p->color[o * 3 + m], to = v * (1 - a * (1 - ink[m])); p->color[o * 3 + m] = to;
            for (int g = 0; g < 2; g++) { Cells *e = &p->cells[g]; e->color[((size_t)(y / e->size) * e->across + x / e->size) * 3 + m] += (to - v) / (e->size * e->size); }
        }
    }
}

static void keep(Pad *d, Stroke s, const Point *q) {
    if (d->failed) return;
    if (d->count == d->room) { int r = d->room ? d->room * 2 : 256; Stroke *n = realloc(d->strokes, r * sizeof(Stroke)); if (!n) { d->failed = 1; return; } d->strokes = n; d->room = r; }
    if (d->pointCount + s.count > d->pointRoom) { uint32_t r = (d->pointRoom ? d->pointRoom * 2 : 4096) + s.count; Point *n = realloc(d->points, r * sizeof(Point)); if (!n) { d->failed = 1; return; } d->points = n; d->pointRoom = r; }
    s.first = d->pointCount; memcpy(d->points + d->pointCount, q, s.count * sizeof(Point)); d->pointCount += s.count; d->strokes[d->count++] = s;
}

/// One kind of stroke over the whole page.
typedef struct {
    int fine;                    // goes by the smaller squares
    const Flow *flow;
    const float *plan;           // how dark (graphite), or how covered, each place should come to be
    float share;                 // how much of the plan this pass goes for
    float gap, width, length, press, least, limit, wobble;
    int line;                    // outlines: goes by the pixel, and stops where the line does
} Pass;
enum { kMaxPoints = 96 };

typedef struct { const Pass *a; Paper *paper; const float *pencilSize; float finest; const float *want; const uint8_t *dark; } Job;

/// The pencil that brings the paper here (`r`) nearest the color wanted (`t`); -1 if none brings it nearer.
static int choose(const float r[3], const float t[3], float amount, float luck, float least) {
    static const float w[3] = {0.9f, 1.3f, 0.8f}; float e0 = 0, best = 0; int pick = -1;
    for (int m = 0; m < 3; m++) e0 += w[m] * (t[m] - r[m]) * (t[m] - r[m]);
    for (int k = 0; k < kPencilCount; k++) {
        const float ink[3] = {kPencils[k].r, kPencils[k].g, kPencils[k].b}; float e = 0;
        for (int m = 0; m < 3; m++) { float d = t[m] - r[m] * (1 - amount * (1 - ink[m])); e += w[m] * d * d; }
        float gain = (e0 - e) * (1 + luck * ((float)((k * 7919 + 13) % 97) / 97 - 0.5f));
        if (gain > best) { best = gain; pick = k; }
    }
    return best > least * least ? pick : -1;
}

static void tile(const Job *job, Pad *pad, Hand *hand, uint32_t seed, int tx0, int ty0, int tx1, int ty1) {
    const Pass *a = job->a; Paper *paper = job->paper; const Page *p = paper->page; int W = p->W, H = p->H; float u = p->unit;
    uint32_t rs = seeded(seed, 77); float gap = a->gap * u * job->finest;
    int n = (int)((tx1 - tx0) * (float)(ty1 - ty0) / (gap * gap)); float step = 1.5f * u; if (step < 0.75f) step = 0.75f;
    for (int i = 0; i < n; i++) {
        float x = tx0 + rnd(&rs) * (tx1 - tx0), y = ty0 + rnd(&rs) * (ty1 - ty0); if (x >= W || y >= H) continue;
        size_t o = (size_t)(int)y * W + (int)x; float z = job->pencilSize[o], odds = job->finest / z; if (rnd(&rs) > odds * odds) continue;
        const Cells *cells = &paper->cells[a->fine || z < 0.8f]; float plan = a->plan[o] * a->share;
        float need = plan - (a->line ? paper->wax[o] : around(cells, cells->wax, 0, 1, x, y));
        Stroke s = {0}; s.line = a->line; s.limit = a->limit;
        if (a->line) { if (plan < 0.22f || need < 0.15f) continue; if (paper->colored) s.pencil = job->dark[o]; }
        else if (paper->colored) {
            float r[3], t[3]; for (int m = 0; m < 3; m++) { r[m] = around(cells, cells->color, m, 3, x, y); t[m] = 1 - (1 - job->want[o * 3 + m]) * a->share; }
            int k = choose(r, t, 0.30f, 0.5f, a->least); if (k < 0) continue; s.pencil = (uint8_t)k;
        } else if (need < a->least) continue;
        // Traced both ways from here, for as long as the way is smooth and there's still something to darken.
        float length = a->length * u * z * (a->line ? 1 : 0.55f + 0.9f * rnd(&rs)); int half = (int)(length / 2 / step); if (half > 120) half = 120;
        Point back[128], fore[128]; int nb = 0, nf = 0; float hx = 1, hy = 0; heading(p, a->flow, x, y, &hx, &hy);
        float stop = a->line ? 0.02f : a->least * 0.25f, bend = a->line ? 0.6f : 0.75f;
        for (int way = 0; way < 2; way++) {
            float dx = way ? -hx : hx, dy = way ? -hy : hy, qx = x, qy = y; Point *to = way ? back : fore; int *c = way ? &nb : &nf;
            for (int k = 0; k < half; k++) {
                float ex = dx, ey = dy; heading(p, a->flow, qx, qy, &ex, &ey); if (ex * dx + ey * dy < bend) break;
                dx = (dx + ex) / 2; dy = (dy + ey) / 2; float l = 1 / sqrtf(dx * dx + dy * dy); dx *= l; dy *= l; qx += dx * step; qy += dy * step;
                if (qx < 0 || qy < 0 || qx > W - 1 || qy > H - 1) break;
                size_t e = (size_t)(int)qy * W + (int)qx; float left = a->plan[e] * a->share - (a->line ? paper->wax[e] : around(cells, cells->wax, 0, 1, qx, qy));
                if (paper->colored && !a->line) {
                    float d = 0; for (int m = 0; m < 3; m++) d += around(cells, cells->color, m, 3, qx, qy) - (1 - (1 - job->want[e * 3 + m]) * a->share);
                    left = d / 3;
                }
                if (left < stop) break;
                to[*c].x = qx; to[*c].y = qy; (*c)++;
            }
        }
        if (nb + nf + 1 < 4) continue;
        // Every third point is enough to draw it by.
        Point q[kMaxPoints]; int m = 0, total = nb + nf + 1;
        for (int k = 0; k < total && m < kMaxPoints; k += 3) { q[m++] = k < nb ? back[nb - 1 - k] : k == nb ? (Point){x, y} : fore[k - nb - 1]; }
        if ((total - 1) % 3 && m < kMaxPoints) { int k = total - 1; q[m++] = k < nb ? back[nb - 1 - k] : k == nb ? (Point){x, y} : fore[k - nb - 1]; }
        if (m < 2) continue;
        float wx = (rnd(&rs) - 0.5f) * a->wobble * u * z, wy = (rnd(&rs) - 0.5f) * a->wobble * u * z;
        for (int k = 0; k < m; k++) { float t = (float)k / (m - 1) - 0.5f; q[k].x += wx * t; q[k].y += wy * t; }
        s.count = (uint16_t)m;
        if (a->line) { s.width = (1.2f + 0.9f * plan) * u * (0.5f + 0.5f * z); s.press = clampf(0.25f + 0.6f * need, 0, 0.95f); }
        else { s.width = a->width * u * (0.35f + 0.65f * z) * (0.8f + 0.4f * rnd(&rs)); s.press = clampf(a->press * (0.3f + 0.8f * a->plan[o]), 0.08f, 0.95f) * (0.8f + 0.4f * rnd(&rs)); }
        lay(paper, hand, &s, q); keep(pad, s, q);
    }
}

static int draw(IVDrawing *d, Paper *paper, const Pass *a, int number, const float *pencilSize, float finest, const float *want, const uint8_t *dark,
                uint32_t *points) {
    Page *p = paper->page; int W = p->W, H = p->H;
    // Tiles large enough that strokes from two that aren't neighbors never meet.
    float reach = (a->length * 1.45f / 2 + a->wobble + a->width * 2) * p->unit + 14 + paper->cells[0].size * 2;
    int size = (int)ceilf(fmaxf(reach * 2, 96)), across = (W + size - 1) / size, down = (H + size - 1) / size, count = across * down;
    Pad *pads = calloc((size_t)count * 2, sizeof(Pad)); if (!pads) return 0;
    Job job = {a, paper, pencilSize, finest, want, dark}; const Job *j = &job; __block int bad = 0; int box = size + (int)(reach * 2) + 16;
    for (int round = 0; round < 8; round++) {
        int first = round % 4, half = round / 4, cols = (across - first % 2 + 1) / 2, rows = (down - first / 2 + 1) / 2;
        if (cols < 1 || rows < 1) continue;
        dispatch_apply((size_t)cols * rows, DISPATCH_APPLY_AUTO, ^(size_t t) {
            int cx = (int)(t % cols) * 2 + first % 2, cy = (int)(t / cols) * 2 + first / 2, id = cy * across + cx;
            Hand hand = {0}; if (!openHand(&hand, box, box)) { bad = 1; closeHand(&hand); return; }
            // (Half of each tile's strokes, then the other half once its neighbors have some, so no tile's edge shows.)
            Pass part = *j->a; part.gap *= 1.41421f; Job mine = *j; mine.a = &part;
            tile(&mine, &pads[half * count + id], &hand, (uint32_t)(number * 1000003 + half * 500009 + id), cx * size, cy * size, (cx + 1) * size < W ? (cx + 1) * size : W, (cy + 1) * size < H ? (cy + 1) * size : H);
            closeHand(&hand);
        });
    }
    int more = 0; uint32_t morePoints = 0;
    for (int i = 0; i < count * 2; i++) { more += pads[i].count; morePoints += pads[i].pointCount; bad |= pads[i].failed; }
    Stroke *s = bad ? NULL : realloc(d->strokes, ((size_t)d->count + more + 1) * sizeof(Stroke)); if (s) d->strokes = s; else bad = 1;
    Point *q = bad ? NULL : realloc(d->points, ((size_t)*points + morePoints + 1) * sizeof(Point)); if (q) d->points = q; else bad = 1;
    // (In the order they were laid: round by round.)
    for (int round = 0; round < 8 && !bad; round++) for (int id = round / 4 * count; id < (round / 4 + 1) * count; id++) {
        int cx = (id % count) % across, cy = (id % count) / across; if (cy % 2 * 2 + cx % 2 != round % 4) continue;
        for (int i = 0; i < pads[id].count; i++) { Stroke t = pads[id].strokes[i]; t.first += *points; d->strokes[d->count++] = t; }
        if (pads[id].pointCount) memcpy(d->points + *points, pads[id].points, pads[id].pointCount * sizeof(Point));
        *points += pads[id].pointCount;
    }
    for (int i = 0; i < count * 2; i++) { free(pads[i].strokes); free(pads[i].points); }
    free(pads);
    return !bad;
}

static void normalize(float *f, size_t N, float to) { double v = 0; for (size_t i = 0; i < N; i++) v += f[i] * f[i]; float k = v > 0 ? to / (float)sqrt(v / N) : 0; for (size_t i = 0; i < N; i++) f[i] *= k; }

static int openCells(Page *p, Cells *c, float size, int colored) {
    c->size = (int)fmaxf(2, roundf(size * p->unit)); c->across = p->W / c->size + 2; c->down = p->H / c->size + 2;
    size_t n = (size_t)c->across * c->down; c->wax = calloc(n, 4); c->color = colored ? malloc(n * 12) : NULL;
    if (!c->wax || (colored && !c->color)) return 0;
    if (colored) for (size_t i = 0; i < n * 3; i++) c->color[i] = 1;
    return 1;
}

static int bands(IVDrawing *d) {
    d->bandCount = (d->height + kBand - 1) / kBand; int n = d->bandCount; d->bandStart = calloc((size_t)n + 2, sizeof(int)); if (!d->bandStart) return 0;
    for (int pass = 0; pass < 2; pass++) {
        for (int i = 0; i < d->count; i++) {
            const Stroke *s = &d->strokes[i]; float a = 1e9f, b = -1e9f;
            for (int k = 0; k < s->count; k++) { float y = d->points[s->first + k].y; a = fminf(a, y); b = fmaxf(b, y); }
            int j0 = (int)clampf(floorf((a - s->width - 2) / kBand), 0, n - 1), j1 = (int)clampf(floorf((b + s->width + 2) / kBand), 0, n - 1);
            for (int j = j0; j <= j1; j++) { if (pass) d->bandStrokes[d->bandStart[j + 1]++] = i; else d->bandStart[j + 2]++; }
        }
        if (!pass) { for (int j = 0; j < n; j++) d->bandStart[j + 2] += d->bandStart[j + 1]; d->bandStrokes = malloc(((size_t)d->bandStart[n + 1] + 1) * sizeof(int)); if (!d->bandStrokes) return 0; }
    }
    return 1;
}

IVDrawing *iv_drawing_make(const uint8_t *rgba, int width, int height, int bytesPerRow, float unit, const float *faces, int faceCount, int colored) {
    if (width < 8 || height < 8 || unit <= 0) return NULL;
    Page page = {width, height, (size_t)width * height, unit, 0}, *p = &page; int W = width, H = height; size_t N = p->N; float u = unit;
    IVDrawing *d = calloc(1, sizeof *d); if (!d) return NULL;
    d->width = W; d->height = H; d->unit = u; d->colored = colored; d->tooth = colored ? IV_TUNE("CTOOTH", 0.5f) : IV_TUNE("TOOTH", 0.42f);
    float *L = field(p), *want = NULL; uint8_t *dark = NULL; if (!L) { free(d); return NULL; }
    ROWS(H, y, const uint8_t *s = rgba + (size_t)y * bytesPerRow; float *o = L + (size_t)y * W; for (int x = 0; x < W; x++) o[x] = (0.2126f * s[x * 4] + 0.7152f * s[x * 4 + 1] + 0.0722f * s[x * 4 + 2]) / 255;);

    // 1. Simplified.
    Flow fine = flowOf(p, L, 0.8f * u, 2.2f * u, IV_TUNE("WEAK", 0.0008f), 1);
    float *kx = field(p), *ky = field(p); if (!p->failed) { memcpy(kx, fine.x, N * 4); memcpy(ky, fine.y, N * 4); settle(p, fine); }
    float *A = p->failed ? NULL : along(p, L, &fine, 5 * u), *S = A ? flattened(p, A, 5 * u, IV_TUNE("EPS", 0.0012f)) : NULL;
    if (p->failed) { free(L); free(kx); free(ky); free(A); free(S); freeFlow(fine); free(d); return NULL; }
    float *B = S; for (size_t i = 0; i < N; i++) B[i] += (A[i] - B[i]) * smooth(0.35f, 0.75f, fine.sure[i]);

    // 2. The tone plan.
    int hist[1024] = {0}; float cdf[1024], lo = 0, hi = 1; for (size_t i = 0; i < N; i++) hist[(int)(clampf(B[i], 0, 1) * 1023)]++;
    double sum = 0; for (int i = 0; i < 1024; i++) { sum += hist[i]; cdf[i] = (float)(sum / N); }
    for (int i = 0; i < 1024; i++) if (cdf[i] > 0.01f) { lo = i / 1023.f; break; }
    for (int i = 1023; i >= 0; i--) if (cdf[i] < 0.97f) { hi = i / 1023.f; break; }
    if (hi - lo < 0.15f) { float m = (hi + lo) / 2; lo = m - 0.075f; hi = m + 0.075f; }
    float *wide = field(p), *D = field(p), *b1 = field(p), *b2 = field(p);
    if (!p->failed) {
        blur(p, B, wide, 45 * u);
        float even = colored ? IV_TUNE("CEQ", 0.2f) : IV_TUNE("EQ", 0.35f), local = IV_TUNE("LOC", 0.55f), dig = IV_TUNE("DIG", 2.5f), deep = colored ? IV_TUNE("CDEEP", 0.82f) : IV_TUNE("DEEP", 0.82f), ink = colored ? IV_TUNE("CINK", 0.26f) : IV_TUNE("INK", 0.275f);
        for (size_t i = 0; i < N; i++) { float l = clampf((B[i] - lo) / (hi - lo), 0, 1); l += even * (cdf[(int)(clampf(B[i], 0, 1) * 1023)] - l) + local * (B[i] - wide[i]) * clampf(0.45f / (wide[i] + 0.12f), 0.7f, dig); D[i] = 1 - clampf(l, 0, 1); }
        float g0 = 0.7f, g1 = IV_TUNE("GMAX", 3.2f), g = 1;
        for (int k = 0; k < 14; k++) { g = (g0 + g1) / 2; double m = 0; size_t c = 0; for (size_t i = 0; i < N; i += 37) { m += deep * powf(D[i], g); c++; } if (m / c > ink) g0 = g; else g1 = g; }
        ROWS(H, y, for (size_t i = (size_t)y * W; i < (size_t)(y + 1) * W; i++) D[i] = deep * powf(D[i], g););
    }

    // 3. Outlines: darker than what's either side, gathered along the edge.
    float *E = NULL;
    if (!p->failed) {
        blur(p, A, b1, 0.8f * u); blur(p, A, b2, 1.28f * u); for (size_t i = 0; i < N; i++) b2[i] -= b1[i]; E = along(p, b2, &fine, 6 * u);
        blur(p, B, b1, 2.6f * u); blur(p, B, b2, 4.16f * u); for (size_t i = 0; i < N; i++) b2[i] -= b1[i]; float *E2 = along(p, b2, &fine, 9 * u);
        float ln = IV_TUNE("LN", 0.75f);
        if (E && E2) for (size_t i = 0; i < N; i++) E[i] = fmaxf(smooth(0.006f, 0.035f, E[i]), 0.9f * smooth(0.008f, 0.05f, E2[i])) * smooth(0.2f, 0.5f, fine.sure[i]) * 0.95f * (1 - ln + ln * smooth(0.08f, 0.55f, D[i]));
        free(E2);
    }

    // 4. Which way strokes go: with the form, or at the hand's slant where there's none; detail, with what's there.
    Flow form = p->failed ? (Flow){0} : flowOf(p, B, 2 * u, 9 * u, IV_TUNE("FWEAK", 0.0025f), 1), mix = {kx, ky, NULL};
    if (!p->failed) {
        float slant = -50 * (float)M_PI / 180, sx = cosf(2 * slant), sy = sinf(2 * slant);
        for (size_t i = 0; i < N; i++) { float k = smooth(0.3f, 0.75f, form.sure[i]); form.x[i] = form.x[i] * k + sx * (1 - k) * 0.6f; form.y[i] = form.y[i] * k + sy * (1 - k) * 0.6f; }
        blur(p, form.x, form.x, 7 * u); blur(p, form.y, form.y, 7 * u);
        // (A soft gradient, as in a background out of focus, has a direction but nothing to follow: strokes along it
        // draw rings, like the lines on a map.) `crisp`: how much changes here within a few pixels.
        float *crisp = b1, *soft = b2; blur(p, L, soft, 3 * u); for (size_t i = 0; i < N; i++) crisp[i] = fabsf(L[i] - soft[i]); blur(p, crisp, crisp, 4 * u);
        for (size_t i = 0; i < N; i++) crisp[i] = smooth(IV_TUNE("CR0", 0.004f), IV_TUNE("CR1", 0.014f), crisp[i]);
        for (size_t i = 0; i < N; i++) { float k = smooth(0.3f, 0.65f, fine.sure[i]) * (0.15f + 0.85f * crisp[i]); mix.x[i] = mix.x[i] * k + form.x[i] * (1 - k); mix.y[i] = mix.y[i] * k + form.y[i] * (1 - k); }
        blur(p, mix.x, mix.x, 1.2f * u); blur(p, mix.y, mix.y, 1.2f * u); settle(p, form); settle(p, mix);
    }

    // 5. A finer pencil for faces.
    float *Z = field(p), finest = 1;
    if (Z) {
        for (size_t i = 0; i < N; i++) Z[i] = 1;
        for (int f = 0; f < faceCount; f++) {
            float cx = faces[f * 4], cy = faces[f * 4 + 1], rx = faces[f * 4 + 2] * 0.62f, ry = faces[f * 4 + 3] * 0.68f; if (!(rx > 4 && ry > 4)) continue;
            // The smaller the face, the finer, as far as a pencil goes.
            float size = clampf(IV_TUNE("ZF", 0.48f) * clampf(rx / (230 * u), 0.85f, 1.25f), 0.42f, 0.8f); finest = fminf(finest, size);
            int y0 = (int)clampf(cy - ry * 1.3f, 0, H), y1 = (int)clampf(cy + ry * 1.3f, 0, H), x0 = (int)clampf(cx - rx * 1.3f, 0, W), x1 = (int)clampf(cx + rx * 1.3f, 0, W);
            for (int y = y0; y < y1; y++) for (int x = x0; x < x1; x++) { float dx = (x - cx) / rx, dy = (y - cy) / ry, z = 1 - (1 - size) * smooth(1.25f, 0.85f, sqrtf(dx * dx + dy * dy)); float *t = &Z[(size_t)y * W + x]; if (z < *t) *t = z; }
        }
    }

    // 6. The paper's tooth.
    Paper paper = {0}; paper.page = p; paper.tooth = d->tooth; paper.colored = colored; paper.wax = field(p); d->grain = field(p);
    if (!p->failed) {
        ROWS(H, y, uint32_t s = seeded(4242, (uint32_t)y); for (size_t i = (size_t)y * W; i < (size_t)(y + 1) * W; i++) { b1[i] = rnd(&s) - 0.5f; b2[i] = rnd(&s) - 0.5f; });
        blur(p, b1, b1, 0.8f * u); blur(p, b2, b2, 2 * u); normalize(b1, N, 0.19f); normalize(b2, N, 0.12f);
        for (size_t i = 0; i < N; i++) d->grain[i] = clampf(0.5f + b1[i] + b2[i], 0, 1);
        paper.grain = d->grain;
        if (!openCells(p, &paper.cells[0], colored ? IV_TUNE("CCELL", 12) : IV_TUNE("CELL", 11), colored) || !openCells(p, &paper.cells[1], colored ? IV_TUNE("CFCELL", 6) : IV_TUNE("FCELL", 5), colored)) p->failed = 1;
    }

    // 7. The colors wanted, and which dark pencil outlines each place.
    if (colored && !p->failed) {
        want = malloc(N * 12); dark = malloc(N); paper.color = malloc(N * 12); if (!want || !dark || !paper.color) p->failed = 1;
        else {
            for (size_t i = 0; i < N * 3; i++) paper.color[i] = 1;
            float *w = want; uint8_t *dk = dark; float vivid = IV_TUNE("VIVID", 1.1f); const float *plan = D; const float *base = B;
            float *chan[3] = {wide, b1, b2}; float *const *hue = chan;
            for (int m = 0; m < 3; m++) { float *c = chan[m]; ROWS(H, y, const uint8_t *s = rgba + (size_t)y * bytesPerRow; for (int x = 0; x < W; x++) c[(size_t)y * W + x] = s[x * 4 + m] / 255.f - L[(size_t)y * W + x];); blur(p, c, c, 2 * u); }
            ROWS(H, y, for (size_t i = (size_t)y * W; i < (size_t)(y + 1) * W; i++) {
                // The photo's hue and strength of color, at the plan's tone.
                float light = 1 - plan[i]; float k = vivid * clampf(light / (base[i] + 0.08f), 0.6f, 2.2f); float c[3];
                float strong = sqrtf(hue[0][i] * hue[0][i] + hue[1][i] * hue[1][i] + hue[2][i] * hue[2][i]);
                k *= 0.55f + 0.45f * smooth(0.03f, 0.16f, strong);   // (a gray stays about gray)
                for (int m = 0; m < 3; m++) c[m] = clampf(light + hue[m][i] * k, 0.04f, 1);
                float best = 1e9f; int pick = 33; for (int m = 0; m < 3; m++) w[i * 3 + m] = c[m];
                static const uint8_t set[] = {5, 12, 13, 19, 25, 26, 28, 33};
                for (int q = 0; q < 8; q++) { const Pencil *t = &kPencils[set[q]]; float e0 = t->r - c[0] * 0.42f; float e1 = t->g - c[1] * 0.42f; float e2 = t->b - c[2] * 0.42f; float e = e0 * e0 + e1 * e1 + e2 * e2; if (e < best) { best = e; pick = set[q]; } }
                dk[i] = (uint8_t)pick;
            });
        }
    }

    // 8. Drawing.
    uint32_t points = 0; int ok = !p->failed;
    if (ok) {
        // (Broad strokes go for a plan a little softer than the photo.)
        blur(p, D, b1, 3 * u); for (size_t i = 0; i < N; i++) b1[i] = fminf(b1[i], D[i] * 1.1f + 0.01f);
        blur(p, D, b2, u);
        float P = IV_TUNE("P", 1.35f), Q = IV_TUNE("CP", 1.3f), least = IV_TUNE("CLEAST", 3), gl = IV_TUNE("LEAST", 1.6f), broad = IV_TUNE("CWIDE", 1);
        const Pass graphite[] = {
            {0, &form, b1, 0.55f, 4.5f, 2.0f, 95, P * 0.75f, 0.02f * gl, 0.60f, 3, 0}, {0, &form, b1, 0.80f, 3.6f, 1.7f, 55, P * 0.9f, 0.03f * gl, 0.80f, 9, 0},
            {1, &mix, b2, 1, 2.8f, 1.4f, 34, P, 0.04f * gl, 0.92f, 1.5f, 0}, {1, &mix, D, 1, 2.0f, 1.15f, 18, P * 1.1f, 0.05f * gl, 0.96f, 1, 0},
            {1, &fine, E, 1, 2.0f, 1.2f, 52, 1, 0, 0.97f, 0, 1}, {1, &fine, E, 1, 2.0f, 1.2f, 52, 1, 0, 0.97f, 0, 1},
        };
        const Pass color[] = {
            {0, &form, b1, 0.55f, 4.2f, 2.8f * broad, 80, Q * 0.8f, 0.030f * least, 0.75f, 3, 0}, {0, &form, b1, 0.80f, 3.2f, 2.3f * broad, 50, Q * 0.9f, 0.035f * least, 0.88f, 9, 0},
            {1, &mix, b2, 1, 2.4f, 1.8f * broad, 32, Q, 0.040f * least, 0.95f, 1.5f, 0}, {1, &mix, D, 1, 1.8f, 1.4f * broad, 18, Q * 1.1f, 0.045f * least, 0.98f, 1, 0},
            {1, &fine, E, IV_TUNE("CLINE", 0.7f), 2.0f, 1.2f, 52, 1, 0, 0.98f, 0, 1},
        };
        const Pass *passes = colored ? color : graphite; int count = colored ? 5 : 6;
        for (int i = 0; i < count && ok; i++) ok = draw(d, &paper, &passes[i], i + 1, Z, finest, want, dark, &points);
        if (ok) ok = bands(d);
    }
    free(L); free(A); free(B); free(wide); free(D); free(b1); free(b2); free(E); free(Z); free(want); free(dark); free(paper.wax); free(paper.color);
    for (int g = 0; g < 2; g++) { free(paper.cells[g].wax); free(paper.cells[g].color); }
    freeFlow(fine); freeFlow(form); freeFlow(mix);
    if (!ok) { iv_drawing_free(d); return NULL; }
    return d;
}

int iv_drawing_render(const IVDrawing *d, int fullWidth, int fullHeight, int x0, int y0, int width, int height, uint8_t *rgba, int bytesPerRow) {
    float sx = (float)fullWidth / d->width, sy = (float)fullHeight / d->height, scale = (sx + sy) / 2;
    // Smaller than it was drawn, strokes get thinner than a pixel: it's put down larger, and averaged.
    if (scale < 0.9f) {
        int k = (int)clampf(ceilf(1 / scale), 2, 4); size_t row = (size_t)width * k * 4; uint8_t *big = malloc(row * height * k); if (!big) return 0;
        int done = iv_drawing_render(d, fullWidth * k, fullHeight * k, x0 * k, y0 * k, width * k, height * k, big, (int)row);
        if (done) ROWS(height, y, for (int x = 0; x < width; x++) for (int m = 0; m < 4; m++) {
            int t = 0; for (int j = 0; j < k; j++) for (int i = 0; i < k; i++) t += big[((size_t)y * k + j) * row + ((size_t)x * k + i) * 4 + m];
            rgba[(size_t)y * bytesPerRow + x * 4 + m] = (uint8_t)((t + k * k / 2) / (k * k));
        });
        free(big); return done;
    }
    enum { kTall = 48 }; int slices = (height + kTall - 1) / kTall; __block int ok = 1; Page paperPage = {d->width, d->height, (size_t)d->width * d->height, d->unit, 0}; const Page *pp = &paperPage;
    // (The paper's grain was made at the drawing's size; closer than that, there's finer grain in it.)
    float close = smooth(1.2f, 2.5f, scale), tooth = d->tooth + (IV_TUNE("NEAR", 0.85f) - d->tooth) * close * 0.8f, rough = IV_TUNE("ROUGH", 0.55f) * close,
        firm = 1 + close * IV_TUNE("FIRM", 0.15f);   // (and pressed harder, so that its tones stay as they were)
    dispatch_apply((size_t)slices, DISPATCH_APPLY_AUTO, ^(size_t t) {
        int top = (int)t * kTall, tall = top + kTall > height ? height - top : kTall; size_t n = (size_t)width * tall;
        Hand hand = {0}; float *wax = calloc(n, 4), *color = d->colored ? malloc(n * 12) : NULL;
        if (!openHand(&hand, width, tall) || !wax || (d->colored && !color)) { ok = 0; closeHand(&hand); free(wax); free(color); return; }
        if (color) for (size_t i = 0; i < n * 3; i++) color[i] = 1;
        hand.x0 = x0; hand.y0 = y0 + top; float a = (y0 + top) / scale, b = (y0 + top + tall) / scale;
        int j0 = (int)clampf(a / kBand, 0, d->bandCount - 1), j1 = (int)clampf(b / kBand, 0, d->bandCount - 1);
        // The strokes of these bands, in the order they were drawn.
        int spots[64], many = j1 - j0 + 1 > 64 ? 64 : j1 - j0 + 1; for (int j = 0; j < many; j++) spots[j] = d->bandStart[j0 + j];
        for (;;) {
            int next = 0x7fffffff; for (int j = 0; j < many; j++) if (spots[j] < d->bandStart[j0 + j + 1] && d->bandStrokes[spots[j]] < next) next = d->bandStrokes[spots[j]];
            if (next == 0x7fffffff) break;
            for (int j = 0; j < many; j++) if (spots[j] < d->bandStart[j0 + j + 1] && d->bandStrokes[spots[j]] == next) spots[j]++;
            const Stroke *s = &d->strokes[next]; int c = press(&hand, s, d->points + s->first, scale); const Pencil *k = &kPencils[s->pencil];
            for (int i = 0; i < c; i++) {
                int o = hand.list[i]; float gx = (o % width + x0) / scale, gy = (o / width + y0 + top) / scale, g = at(pp, d->grain, gx, gy);
                if (close > 0) g += rough * (0.8f * noise(gx * 0.9f, gy * 0.9f) + 1.2f * noise(gx * 1.9f + 31, gy * 1.9f + 17) - 1.0f);
                float m = fminf(taken(hand.press[o], g, wax[o], s->limit, tooth) * firm, 0.97f);
                wax[o] += m * (1 - wax[o]); if (!color) continue;
                color[o * 3] *= 1 - m * (1 - k->r); color[o * 3 + 1] *= 1 - m * (1 - k->g); color[o * 3 + 2] *= 1 - m * (1 - k->b);
            }
        }
        for (int y = 0; y < tall; y++) {
            uint8_t *out = rgba + (size_t)(top + y) * bytesPerRow;
            for (int x = 0; x < width; x++) {
                size_t i = (size_t)y * width + x;
                for (int m = 0; m < 3; m++) out[x * 4 + m] = (uint8_t)(clampf(color ? kPaper[m] * color[i * 3 + m] : kPaper[m] + (kLead[m] - kPaper[m]) * wax[i], 0, 1) * 255 + 0.5f);
                out[x * 4 + 3] = 255;
            }
        }
        closeHand(&hand); free(wax); free(color);
    });
    return ok;
}

int iv_drawing_stroke_count(const IVDrawing *d) { return d->count; }
void iv_drawing_free(IVDrawing *d) { if (!d) return; free(d->strokes); free(d->points); free(d->grain); free(d->bandStart); free(d->bandStrokes); free(d); }
