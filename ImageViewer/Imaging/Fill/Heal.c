#include "Heal.h"

#include <math.h>
#include <stdlib.h>
#ifdef IV_HEAL_TRACE
#include <stdio.h>
#endif

// The difference between destination and source (3 channels), and which of it is known (outside the mask).
typedef struct {
    int w, h;
    float *d;
    uint8_t *known;
} Level;

// Gauss-Seidel with over-relaxation: each unknown value moves toward the average of its neighbors.
static void relax(Level *l, int iterations, float omega) {
    int w = l->w, h = l->h;
    for (int it = 0; it < iterations; it++) {
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                long i = (long)y * w + x;
                if (l->known[i]) continue;
                float s0 = 0, s1 = 0, s2 = 0;
                int n = 0;
                long nb[4];
                if (x > 0) nb[n++] = i - 1;
                if (x < w - 1) nb[n++] = i + 1;
                if (y > 0) nb[n++] = i - w;
                if (y < h - 1) nb[n++] = i + w;
                for (int k = 0; k < n; k++) {
                    s0 += l->d[nb[k] * 3];
                    s1 += l->d[nb[k] * 3 + 1];
                    s2 += l->d[nb[k] * 3 + 2];
                }
                if (n == 0) continue;
                float *v = l->d + i * 3;
                v[0] += omega * (s0 / n - v[0]);
                v[1] += omega * (s1 / n - v[1]);
                v[2] += omega * (s2 / n - v[2]);
            }
        }
    }
}

// Half the size: a cell is known if any of its four is, with their average.
static int halve(const Level *f, Level *c) {
    c->w = (f->w + 1) / 2;
    c->h = (f->h + 1) / 2;
    long n = (long)c->w * c->h;
    c->d = calloc(n * 3, sizeof(float));
    c->known = calloc(n, 1);
    if (!c->d || !c->known) return 0;
    for (int y = 0; y < c->h; y++) {
        for (int x = 0; x < c->w; x++) {
            float s[3] = { 0, 0, 0 };
            int count = 0;
            for (int dy = 0; dy < 2; dy++) {
                for (int dx = 0; dx < 2; dx++) {
                    int fx = 2 * x + dx, fy = 2 * y + dy;
                    if (fx >= f->w || fy >= f->h) continue;
                    long fi = (long)fy * f->w + fx;
                    if (!f->known[fi]) continue;
                    for (int ch = 0; ch < 3; ch++) s[ch] += f->d[fi * 3 + ch];
                    count++;
                }
            }
            if (count) {
                long ci = (long)y * c->w + x;
                c->known[ci] = 1;
                for (int ch = 0; ch < 3; ch++) c->d[ci * 3 + ch] = s[ch] / count;
            }
        }
    }
    return 1;
}

static int byValue(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

// The middle value of `v` (which it sorts).
static float middle(float *v, long n) {
    qsort(v, (size_t)n, sizeof(float), byValue);
    return n % 2 ? v[n / 2] : 0.5f * (v[n / 2 - 1] + v[n / 2]);
}

// How far apart two cells' differences are: the most of the three channels, each as a multiple of `unit`.
static float apart(const float *a, const float *b, const float *unit) {
    float most = 0;
    for (int k = 0; k < 3; k++) {
        float d = (a[k] - b[k]) / unit[k];
        if (d < 0) d = -d;
        if (d > most) most = d;
    }
    return most;
}

enum { cellSide = 4 };

// How much the difference changes across a cell, over a dozen pixels: between the two cells' width on one side of
// it and on the other (three cells along), left to right, top to bottom or along either diagonal, whichever is
// most; the most of the three channels. Grain averages out of it (some hundred pixels a side); a thing's edge is in it whole; light that
// changes by degrees is in it only for a dozen pixels' worth. It goes by what's known; where less than a quarter
// of either side is (right beside the mask, where it matters most), by what's under the mask as well: an edge
// that runs on under the stroke is still an edge.
static float changeAcross(const float *sums, const int *known, const float *under, const int *masked, int cw, int ch, int cx, int cy) {
    float most = 0;
    // (Across, and along, for each of the four ways.)
    static const int ways[4][4] = { { 1, 0, 0, 1 }, { 0, 1, 1, 0 }, { 1, 1, 1, -1 }, { 1, -1, 1, 1 } };
    for (int way = 0; way < 4; way++) {
        double a[3] = { 0, 0, 0 }, b[3] = { 0, 0, 0 }, au[3] = { 0, 0, 0 }, bu[3] = { 0, 0, 0 };
        long na = 0, nb = 0, nau = 0, nbu = 0;
        for (int along = -1; along <= 1; along++) {
            for (int out = 1; out <= 2; out++) {
                for (int far = 0; far < 2; far++) {
                    int side = far ? out : -out;
                    int x = cx + side * ways[way][0] + along * ways[way][2], y = cy + side * ways[way][1] + along * ways[way][3];
                    if (x < 0 || x >= cw || y < 0 || y >= ch) continue;
                    long c = (long)y * cw + x;
                    for (int k = 0; k < 3; k++) {
                        (far ? b : a)[k] += sums[c * 3 + k];
                        (far ? bu : au)[k] += under[c * 3 + k];
                    }
                    if (far) { nb += known[c]; nbu += masked[c]; } else { na += known[c]; nau += masked[c]; }
                }
            }
        }
        long enough = 3 * cellSide * cellSide / 2;
        if (na < enough || nb < enough) {
            for (int k = 0; k < 3; k++) { a[k] += au[k]; b[k] += bu[k]; }
            na += nau;
            nb += nbu;
            if (na < enough || nb < enough) continue;
        }
        for (int k = 0; k < 3; k++) {
            float d = (float)(a[k] / na - b[k] / nb);
            if (d < 0) d = -d;
            if (d > most) most = d;
        }
    }
    return most;
}

// The most of that in a cell and the eight round it (`change` keeps what's been worked out, -1 where nothing has):
// an edge counts a cell to either side of where it's found, so that there's no slipping through it where it runs
// aslant or is faint for a cell's length.
static float changeNear(float *change, const float *sums, const int *known, const float *under, const int *masked, int cw, int ch, int cx, int cy) {
    float most = 0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int y = cy + dy, x = cx + dx;
            if (y < 0 || y >= ch || x < 0 || x >= cw) continue;
            long o = (long)y * cw + x;
            if (change[o] < 0) change[o] = changeAcross(sums, known, under, masked, cw, ch, x, y);
            if (change[o] > most) most = change[o];
        }
    }
    return most;
}

// What's known next to the mask isn't always what the mask is on: the edge of a stroke along a shirt can lie on
// the dark jacket beside it, and a membrane held to the jacket there carries its dark across the stroke (the
// shirt comes out looking shaded: "the shadow is back", December 2026). So what's known is looked at in cells of
// four pixels, by how the picture differs there from what's copied:
// - Home is the kind of place the stroke belongs to: the cells near the mask that agree with each other. Most
//   of them, when most agree; else, of the kinds that are a quarter of them or more, the one where the picture is
//   most like what's copied (it was chosen to suit: on a shirt between a jacket and a bright patch, the shirt).
// - Cells that differ from home, and hang together, are home in other light, or another thing, or some of
//   each. What tells them apart is whether there's an edge on the way from home: light changes by degrees (a
//   sky, a fold, a soft shadow), and a thing has an edge, 36 of 255 or more within a dozen pixels (`hard`). So
//   what of such a lot is reached from home, near the mask, with no edge on the way is kept (a shadow fading
//   toward the jacket, as far as the jacket's edge); the rest is beyond an edge, and if it's under at most
//   45 in 100 of the cells near the mask (at half and half there's no telling which side the stroke is for) it's
//   another thing. That's left out, all of it (made unknown: the membrane passes under it as under the mask),
//   with the cells of home its edge lies across. The stroke takes its color and light from the rest.
// - Where that thing goes on under the mask (cells there more like it than like home, hanging together with
//   it), `spared` is set: the caller paints less there, so the brush's soft edge doesn't spill over it.
// So nothing is left out but what an edge sets apart from home all the way, near the mask: cut anywhere else
// and the cut would show (a first try left a pale blob in the smooth green beside a bird's beak). Where the
// edge has a gap, or there's no home to go by, or too little of it would be left, it heals exactly as it did
// before any of this. A shadow with an edge that sharp all round is taken for a thing. Returns how many pixels
// were left out.
static long leaveOutStrangers(Level *top, const uint8_t *dst, const uint8_t *src, uint8_t *spared) {
    enum { bandReach = 3, zoneReach = 6 };
    // (An edge: this much across a cell, over a dozen pixels; or from one cell to the next. Both go up in grain
    // so heavy that it alone would come to as much.)
    float hard = 36, step = 36;
    int w = top->w, h = top->h, side = cellSide;
    int cw = (w + side - 1) / side, ch = (h + side - 1) / side;
    long cells = (long)cw * ch, left = 0;
    // (sums, under: of the difference over each cell's known pixels, and over those under the mask.)
    float *sums = calloc((size_t)cells * 3, sizeof(float)), *under = calloc((size_t)cells * 3, sizeof(float)), *v = calloc((size_t)cells * 3, sizeof(float));
    int *nk = calloc((size_t)cells, sizeof(int)), *nu = calloc((size_t)cells, sizeof(int));
    // dist: cells from the mask (up to zoneReach, else 255). state: 1 home, 2 another thing (left out), 3 home
    // under its edge (left out), 4 not home, looked at and kept (5 and 6 while a lot is being looked at).
    uint8_t *dist = malloc((size_t)cells), *band = calloc((size_t)cells, 1), *state = calloc((size_t)cells, 1), *claimed = calloc((size_t)cells, 1);
    float *change = malloc((size_t)cells * sizeof(float)), *sorted = malloc((size_t)(cells > 3 ? cells : 3) * 2 * sizeof(float));
    long *near = malloc((size_t)cells * sizeof(long)), *queue = malloc((size_t)cells * 2 * sizeof(long)), *other = malloc((size_t)cells * sizeof(long));
    if (sums && under && v && nk && nu && dist && band && state && claimed && change && sorted && near && queue && other) {
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                long i = (long)y * w + x, c = (long)(y / side) * cw + x / side;
                if (top->known[i]) {
                    nk[c]++;
                    for (int k = 0; k < 3; k++) sums[c * 3 + k] += (float)dst[i * 4 + k] - (float)src[i * 4 + k];
                } else {
                    nu[c]++;
                    for (int k = 0; k < 3; k++) under[c * 3 + k] += (float)dst[i * 4 + k] - (float)src[i * 4 + k];
                }
            }
        }
        long head = 0, tail = 0;
        for (long c = 0; c < cells; c++) {
            change[c] = -1;
            dist[c] = 255;
            if (nk[c] > 0) for (int k = 0; k < 3; k++) v[c * 3 + k] = sums[c * 3 + k] / (float)nk[c];
            if (nu[c] > 0) { dist[c] = 0; queue[tail++] = c; }
        }
        while (head < tail) {
            long c = queue[head++];
            if (dist[c] >= zoneReach) continue;
            int cx = (int)(c % cw), cy = (int)(c / cw);
            for (int dy = -1; dy <= 1; dy++) {
                for (int dx = -1; dx <= 1; dx++) {
                    int yy = cy + dy, xx = cx + dx;
                    if (yy < 0 || yy >= ch || xx < 0 || xx >= cw) continue;
                    long o = (long)yy * cw + xx;
                    if (dist[o] == 255) { dist[o] = (uint8_t)(dist[c] + 1); queue[tail++] = o; }
                }
            }
        }
        // Near the mask: within three cells of it, and at least a quarter known.
        long n = 0;
        for (long c = 0; c < cells; c++) {
            if (nk[c] > 0 && dist[c] <= bandReach && nk[c] * 4 >= nk[c] + nu[c]) { band[c] = 1; near[n++] = c; }
        }
        const float one[3] = { 1, 1, 1 }, none[3] = { 0, 0, 0 };
        // (`within`: how far from home's middle is still home.)
        float home[3] = { 0, 0, 0 }, within[3] = { 12, 12, 12 };
        int found = 0;
        if (n >= 12) {
            // Cells agree when they're within a few of the steps there usually are from one cell to the next
            // (which is within one kind of thing, for most pairs), 12 of 255 at least.
            long pairs = 0;
            for (long j = 0; j < n; j++) {
                long c = near[j];
                if (c % cw < cw - 1 && band[c + 1]) sorted[pairs++] = apart(v + c * 3, v + (c + 1) * 3, one);
                if (c / cw < ch - 1 && band[c + cw]) sorted[pairs++] = apart(v + c * 3, v + (c + cw) * 3, one);
            }
            float usual = pairs > 0 ? middle(sorted, pairs) : 4;
            float reach = 3 * usual > 12 ? 3 * usual : 12;
            if (2 * usual > hard) hard = 2 * usual;
            if (3 * usual > step) step = 3 * usual;
            // Of up to 400 of them, the one most others agree with; and of those a quarter or more agree with,
            // the one where the picture is most like what's copied.
            long every = n / 400 + 1, most = -1, mostCount = 0, like = -1;
            float likeness = 0;
            for (long j = 0; j < n; j += every) {
                long c = near[j], count = 0;
                for (long i = 0; i < n; i++) if (apart(v + c * 3, v + near[i] * 3, one) <= reach) count++;
                if (count > mostCount) { mostCount = count; most = c; }
                float off = apart(v + c * 3, none, one);
                if (count * 4 >= n && (like < 0 || off < likeness)) { like = c; likeness = off; }
            }
            long center = mostCount * 100 >= n * 55 ? most : like;
            if (center >= 0) {
                // Home's middle and spread, from the cells that agree with that one (and once more from its middle).
                for (int k = 0; k < 3; k++) home[k] = v[center * 3 + k];
                for (int pass = 0; pass < 2; pass++) {
                    float from[3] = { home[0], home[1], home[2] };
                    for (int k = 0; k < 3; k++) {
                        long m = 0;
                        for (long i = 0; i < n; i++) if (apart(from, v + near[i] * 3, one) <= reach) sorted[m++] = v[near[i] * 3 + k];
                        if (m == 0) break;
                        home[k] = middle(sorted, m);
                        for (long i = 0; i < m; i++) { float a = sorted[i] - home[k]; sorted[i] = a < 0 ? -a : a; }
                        float spread = 1.4826f * middle(sorted, m);
                        within[k] = 3 * spread > reach ? 3 * spread : reach;
                    }
                }
                long m = 0;
                for (long i = 0; i < n; i++) if (apart(home, v + near[i] * 3, within) <= 1) m++;
                found = m * 4 >= n;
            }
        }
        long strangers = 0;
        if (found) {
            for (long c = 0; c < cells; c++) if (nk[c] > 0 && apart(home, v + c * 3, within) <= 1) state[c] = 1;
            // Each lot of cells near the mask that aren't home, with all that hangs together with it.
            for (long j = 0; j < n; j++) {
                if (state[near[j]]) continue;
                head = tail = 0;
                state[near[j]] = 6;
                queue[tail++] = near[j];
                long kept = 0;
                while (head < tail) {
                    long c = queue[head++];
                    int cx = (int)(c % cw), cy = (int)(c / cw), soft = 0;
                    for (int dy = -1; dy <= 1; dy++) {
                        for (int dx = -1; dx <= 1; dx++) {
                            int yy = cy + dy, xx = cx + dx;
                            if (yy < 0 || yy >= ch || xx < 0 || xx >= cw) continue;
                            long o = (long)yy * cw + xx;
                            // (Is home right beside it, with no edge between?)
                            if (state[o] == 1 && apart(v + c * 3, v + o * 3, one) < step) soft = 1;
                            if (state[o] || nk[o] == 0) continue;
                            state[o] = 6;
                            queue[tail++] = o;
                        }
                    }
                    if (!soft || dist[c] > zoneReach) continue;
                    if (changeNear(change, sums, nk, under, nu, cw, ch, cx, cy) < hard) { state[c] = 5; other[kept++] = c; }
                }
                long count = tail;
                // Home in other light: what of the lot, near the mask, is reached from home with no edge on the
                // way (no step across a cell, and none from one cell to the next: a thin thing has only that).
                for (long i = 0; i < kept; i++) {
                    long c = other[i];
                    int cx = (int)(c % cw), cy = (int)(c / cw);
                    for (int dy = -1; dy <= 1; dy++) {
                        for (int dx = -1; dx <= 1; dx++) {
                            int yy = cy + dy, xx = cx + dx;
                            if (yy < 0 || yy >= ch || xx < 0 || xx >= cw) continue;
                            long o = (long)yy * cw + xx;
                            if (state[o] != 6 || dist[o] > zoneReach || apart(v + c * 3, v + o * 3, one) >= step) continue;
                            if (changeNear(change, sums, nk, under, nu, cw, ch, xx, yy) >= hard) continue;
                            state[o] = 5;
                            other[kept++] = o;
                        }
                    }
                }
                // The rest of it is beyond an edge: another thing, if it's under more than a stray cell or two
                // near the mask and 45 in 100 of them at most (at half and half there's no telling which side the
                // stroke is for).
                long out = 0;
                double its[3] = { 0, 0, 0 };
                for (long i = 0; i < count; i++) {
                    long c = queue[i];
                    if (state[c] != 6 || !band[c]) continue;
                    out++;
                    for (int k = 0; k < 3; k++) its[k] += v[c * 3 + k];
                }
                float way[3], length = 0;
                for (int k = 0; k < 3; k++) { way[k] = (float)(its[k] / (out > 0 ? out : 1)) - home[k]; length += way[k] * way[k]; }
#ifdef IV_HEAL_TRACE
                if (count >= 3) fprintf(stderr, "heal: a lot of %ld cells, %ld of them home in other light; beyond an edge, %ld of the %ld cells near the mask\n", count, kept, out, n);
#endif
                if (!(out >= 3 && out * 50 >= n && out * 100 <= n * 45 && length >= 1)) {
                    for (long i = 0; i < count; i++) state[queue[i]] = 4;
                    continue;
                }
                for (long i = 0; i < count; i++) state[queue[i]] = state[queue[i]] == 5 ? 4 : 2;
                strangers += out;
                // Where it goes on under the mask: cells there nearer to it than to home, from its own cells
                // on, each beside the last.
                for (long i = 0; i < tail; i++) {
                    long c = queue[i];
                    if (i < count && state[c] != 2) continue;
                    int cx = (int)(c % cw), cy = (int)(c / cw);
                    for (int dy = -1; dy <= 1; dy++) {
                        for (int dx = -1; dx <= 1; dx++) {
                            int yy = cy + dy, xx = cx + dx;
                            if (yy < 0 || yy >= ch || xx < 0 || xx >= cw) continue;
                            long o = (long)yy * cw + xx;
                            if (claimed[o] || nu[o] == 0) continue;
                            float along = 0;
                            for (int k = 0; k < 3; k++) along += ((sums[o * 3 + k] + under[o * 3 + k]) / (float)(nk[o] + nu[o]) - home[k]) * way[k];
                            if (along < 0.5f * length) continue;
                            claimed[o] = 1;
                            if (state[o] != 2 || nk[o] == 0) queue[tail++] = o;
                        }
                    }
                }
            }
        }
        if (strangers > 0) {
            // The cells of home its edge lies across.
            for (long c = 0; c < cells; c++) {
                if (state[c] != 1 && state[c] != 4) continue;
                int cx = (int)(c % cw), cy = (int)(c / cw), beside = 0;
                for (int dy = -1; dy <= 1 && !beside; dy++) {
                    for (int dx = -1; dx <= 1; dx++) {
                        int yy = cy + dy, xx = cx + dx;
                        if (yy >= 0 && yy < ch && xx >= 0 && xx < cw && state[(long)yy * cw + xx] == 2) { beside = 1; break; }
                    }
                }
                if (!beside) continue;
                if (change[c] < 0) change[c] = changeAcross(sums, nk, under, nu, cw, ch, cx, cy);
                if (change[c] >= hard / 2) state[c] = 3;
            }
            long kept = 0;
            for (long j = 0; j < n; j++) if (state[near[j]] == 1 || state[near[j]] == 4) kept++;
#ifdef IV_HEAL_TRACE
            fprintf(stderr, "heal: %dx%d cells, %ld near the mask, home %.0f %.0f %.0f, within %.0f %.0f %.0f, %ld of them another thing, %ld home\n",
                    cw, ch, n, home[0], home[1], home[2], within[0], within[1], within[2], strangers, kept);
            if (getenv("IV_HEAL_MAP")) {
                // (Every other cell: . the mask, # the mask over another thing, space home, x another thing, e home under
                // its edge, o not home and kept.)
                for (int cy = 0; cy < ch; cy += 2) {
                    for (int cx = 0; cx < cw; cx += 2) {
                        long c = (long)cy * cw + cx;
                        fputc(claimed[c] ? '#' : nk[c] == 0 ? '.' : state[c] == 2 ? 'x' : state[c] == 3 ? 'e' : state[c] == 1 ? ' ' : 'o', stderr);
                    }
                    fputc('\n', stderr);
                }
            }
#endif
            // (Enough of home left to go by.)
            if (kept * 4 >= n) {
                for (int y = 0; y < h; y++) {
                    for (int x = 0; x < w; x++) {
                        long i = (long)y * w + x;
                        uint8_t what = state[(long)(y / side) * cw + x / side];
                        if (!top->known[i]) {
                            if (spared && claimed[(long)(y / side) * cw + x / side]) spared[i] = 1;
                        } else if (what == 2 || what == 3) {
                            top->known[i] = 0;
                            top->d[i * 3] = top->d[i * 3 + 1] = top->d[i * 3 + 2] = 0;
                            left++;
                        }
                    }
                }
            }
        }
    }
    free(sums); free(under); free(v); free(nk); free(nu); free(dist); free(band); free(state); free(claimed); free(change); free(sorted); free(near); free(queue); free(other);
    return left;
}

int iv_heal(uint8_t *dst, const uint8_t *src, const uint8_t *mask, int width, int height) {
    return iv_heal_as_seen(dst, src, mask, width, height, NULL, NULL);
}

int iv_heal_as_seen(uint8_t *dst, const uint8_t *src, const uint8_t *mask, int width, int height, const uint8_t *seenDst, const uint8_t *seenSrc) {
    enum { maxLevels = 16 };
    if (!seenDst || !seenSrc) { seenDst = dst; seenSrc = src; }
    Level levels[maxLevels];
    int count = 0;
    long n = (long)width * height;
    Level *top = &levels[count++];
    top->w = width;
    top->h = height;
    top->d = calloc(n * 3, sizeof(float));
    top->known = calloc(n, 1);
    if (!top->d || !top->known) { free(top->d); free(top->known); return 0; }
    long outside = 0;
    for (long i = 0; i < n; i++) {
        if (mask[i] > 2) continue;   // (a soft brush's faintest edge counts as outside)
        top->known[i] = 1;
        for (int c = 0; c < 3; c++) top->d[i * 3 + c] = (float)dst[i * 4 + c] - (float)src[i * 4 + c];
        outside++;
    }
    int ok = outside > 0 && outside < n;
#ifdef IV_HEAL_TRACE
    // (What was handed over, for the lab to run again: `heal-lab raw <file> <out.png>`.)
    if (getenv("IV_HEAL_DUMP")) {
        FILE *f = fopen(getenv("IV_HEAL_DUMP"), "wb");
        if (f) {
            int32_t size[3] = { width, height, seenDst != dst };
            fwrite(size, sizeof(int32_t), 3, f);
            fwrite(dst, 4, (size_t)n, f);
            fwrite(src, 4, (size_t)n, f);
            fwrite(mask, 1, (size_t)n, f);
            if (seenDst != dst) {
                fwrite(seenDst, 4, (size_t)n, f);
                fwrite(seenSrc, 4, (size_t)n, f);
            }
            fclose(f);
        }
    }
#endif
    // (Where the mask lies over another thing than the one the stroke is for. Without it, nothing is spared.)
    uint8_t *spared = calloc(n, 1);
    if (ok) leaveOutStrangers(top, seenDst, seenSrc, spared);
    double mean[3] = { 0, 0, 0 };
    long knownCount = 0;
    for (long i = 0; i < n; i++) {
        if (!top->known[i]) continue;
        for (int c = 0; c < 3; c++) mean[c] += top->d[i * 3 + c];
        knownCount++;
    }
    ok = ok && knownCount > 0;
    // Coarser and coarser, down to a few cells across.
    while (ok && count < maxLevels && (levels[count - 1].w > 16 || levels[count - 1].h > 16)) {
        if (!halve(&levels[count - 1], &levels[count])) { count++; ok = 0; break; }
        count++;
    }
    if (ok) {
        // The coarsest, from the average difference; then each finer one from the one below it.
        Level *c = &levels[count - 1];
        for (long i = 0; i < (long)c->w * c->h; i++) {
            if (c->known[i]) continue;
            for (int ch = 0; ch < 3; ch++) c->d[i * 3 + ch] = (float)(mean[ch] / knownCount);
        }
        relax(c, 400, 1.6f);
        for (int k = count - 2; k >= 0; k--) {
            Level *f = &levels[k], *below = &levels[k + 1];
            for (int y = 0; y < f->h; y++) {
                for (int x = 0; x < f->w; x++) {
                    long i = (long)y * f->w + x;
                    if (f->known[i]) continue;
                    long j = (long)(y / 2) * below->w + x / 2;
                    for (int ch = 0; ch < 3; ch++) f->d[i * 3 + ch] = below->d[j * 3 + ch];
                }
            }
            relax(f, k == 0 ? 40 : 60, 1.8f);
        }
        for (long i = 0; i < n; i++) {
            if (mask[i] <= 2) continue;
            // Over another thing the brush counts from half its strength up: nothing where it's fainter than
            // that (its soft edge, outside the ring the user sees), all where it's whole. The caller blends by
            // `mask`, so what's written is the picture moved that much less toward the healed.
            float share = 1;
            if (spared && spared[i]) {
                float a = (float)mask[i] / 255;
                if (a <= 0.5f) continue;
                share = (2 * a - 1) / a;
            }
            for (int c = 0; c < 3; c++) {
                float v = (float)src[i * 4 + c] + top->d[i * 3 + c];
                if (share < 1) v = (float)dst[i * 4 + c] + share * (v - (float)dst[i * 4 + c]);
                dst[i * 4 + c] = (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v + 0.5f);
            }
        }
    }
    free(spared);
    for (int k = 0; k < count; k++) {
        free(levels[k].d);
        free(levels[k].known);
    }
    return ok;
}
