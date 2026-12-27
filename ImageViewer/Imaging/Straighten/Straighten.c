// How far a picture is turned from level, from its straight lines.
//
// A line in a picture tells little on its own: a railing, a roof or a counter seen from one side slants in a picture
// that's perfectly level. Together they tell a lot. For a camera turned by `roll` and looking down by `pitch`,
// every upright in the scene points at one point of the picture's plane (straight down), and every level line at a
// point on the horizon. So each camera is tried against all the lines at once, and the one that explains the most of
// them wins:
//
// 1. The picture's straight edges are found as pieces (`find_segments`), faint ones too.
// 2. A sea horizon (or a plain's) is looked for on its own (`find_horizons`): a clean step in brightness or color,
//    even on both sides, across much of the picture whatever stands in front of it.
// 3. Each camera's score (`explain`) is the length of the lines that point where uprights should, or where the best two
//    level directions at right angles should (a street, a room), and how clear a horizon lies where its own would be.
//
// How sure it is comes from the same scores: how far the best is ahead of the best answer that's really different.

#include "Straighten.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define RADIANS (M_PI / 180)

// MARK: - Straight pieces

typedef struct { float x0, y0, x1, y1, length; } Segment;

#define MOST_SEGMENTS 4000
#define KEPT_SEGMENTS 260       // the longest; more add noise and time
#define LEAST_LENGTH 0.022      // of the picture's long side
#define LEAST_GRADIENT 2.0f     // gray levels from one pixel to the next: a hazy horizon has little more
#define ALIKE (22.5 * RADIANS)  // how far an edge's pixels may run from its direction

static int longer_first(const void *a, const void *b) {
    const float x = ((const Segment *)a)->length, y = ((const Segment *)b)->length;
    return x < y ? 1 : x > y ? -1 : 0;
}

/// Neighboring pixels whose gradients point the same way, grown from the strongest and kept when they make a thin,
/// straight line. Returns how many, longest first; -1 when out of memory.
static int find_segments(const uint8_t *gray, int w, int h, Segment *out) {
    const int n = w * h;
    float *soft = malloc(sizeof(float) * n), *row = malloc(sizeof(float) * n), *strength = calloc((size_t)n, sizeof(float)), *angle = malloc(sizeof(float) * n);
    uint8_t *used = malloc((size_t)n);
    int *order = malloc(sizeof(int) * n), *region = malloc(sizeof(int) * n), found = -1;
    if (!soft || !row || !strength || !angle || !used || !order || !region) goto done;
    memset(used, 1, (size_t)n);     // (nothing outside the pixels looked at below is ever picked up)

    static const float blur[3] = { 0.4f, 0.24f, 0.06f };
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        float s = 0;
        for (int i = -2; i <= 2; i++) { const int q = x + i < 0 ? 0 : x + i >= w ? w - 1 : x + i; s += blur[abs(i)] * gray[y * w + q]; }
        row[y * w + x] = s;
    }
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        float s = 0;
        for (int i = -2; i <= 2; i++) { const int q = y + i < 0 ? 0 : y + i >= h ? h - 1 : y + i; s += blur[abs(i)] * row[q * w + x]; }
        soft[y * w + x] = s;
    }

    // The gradients, and their pixels strongest first. (The picture's own border isn't a line in the scene.)
    enum { LEVELS = 1024 };
    int count[LEVELS] = {0}, place[LEVELS], total = 0;
    for (int y = 3; y < h - 4; y++) for (int x = 3; x < w - 4; x++) {
        const int p = y * w + x;
        const float a = soft[p + w + 1] - soft[p], b = soft[p + 1] - soft[p + w], gx = (a + b) / 2, gy = (a - b) / 2, m = sqrtf(gx * gx + gy * gy);
        if (m < LEAST_GRADIENT) continue;
        used[p] = 0;
        strength[p] = m;
        angle[p] = atan2f(gy, gx);
        count[(int)fminf(m * 8, LEVELS - 1)]++;
    }
    for (int i = LEVELS - 1; i >= 0; i--) { place[i] = total; total += count[i]; }
    for (int p = 0; p < n; p++) if (strength[p] > 0) order[place[(int)fminf(strength[p] * 8, LEVELS - 1)]++] = p;

    const double least = LEAST_LENGTH * (w > h ? w : h);
    found = 0;
    for (int o = 0; o < total && found < MOST_SEGMENTS; o++) {
        const int seed = order[o];
        if (used[seed]) continue;
        double sx = cos(angle[seed]), sy = sin(angle[seed]), facing = angle[seed];
        int m = 0;
        region[m++] = seed;
        used[seed] = 1;
        for (int i = 0; i < m; i++) {
            for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
                const int q = region[i] + dy * w + dx;
                if (used[q]) continue;
                double off = fabs(angle[q] - facing);
                if (off > M_PI) off = 2 * M_PI - off;
                if (off > ALIKE) continue;
                used[q] = 1;
                region[m++] = q;
                sx += cos(angle[q]);
                sy += sin(angle[q]);
                facing = atan2(sy, sx);
            }
        }
        if (m < least) continue;
        // The line through them, each pixel counting as much as its gradient.
        double sum = 0, cx = 0, cy = 0, xx = 0, yy = 0, xy = 0, from = 1e9, to = -1e9, across = 0;
        for (int i = 0; i < m; i++) { const double k = strength[region[i]]; sum += k; cx += k * (region[i] % w); cy += k * (region[i] / w); }
        cx /= sum;
        cy /= sum;
        for (int i = 0; i < m; i++) {
            const double k = strength[region[i]], x = region[i] % w - cx, y = region[i] / w - cy;
            xx += k * x * x;
            yy += k * y * y;
            xy += k * x * y;
        }
        const double a = 0.5 * atan2(2 * xy, xx - yy), ux = cos(a), uy = sin(a);
        for (int i = 0; i < m; i++) {
            const double x = region[i] % w - cx, y = region[i] / w - cy, along = x * ux + y * uy, off = y * ux - x * uy;
            if (along < from) from = along;
            if (along > to) to = along;
            across += strength[region[i]] * off * off;
        }
        const double length = to - from;
        // (Thin, without gaps, and running along the edge, not across it.)
        if (length < least || sqrt(across / sum) > 1.6 + length * 0.004 || fabs(cos(facing - a)) > 0.35 || m < length * 0.8) continue;
        out[found++] = (Segment){ (float)(cx + from * ux + 0.5), (float)(cy + from * uy + 0.5), (float)(cx + to * ux + 0.5), (float)(cy + to * uy + 0.5), (float)length };
    }
    qsort(out, (size_t)found, sizeof(Segment), longer_first);
done:
    free(soft); free(row); free(strength); free(angle); free(used); free(order); free(region);
    return found;
}

// MARK: - The horizon

/// A line like a sea's horizon: how far to turn the picture clockwise to level it (radians), where it crosses the
/// picture's middle column, and how clear it is (0…0.8).
typedef struct { double roll, y, clear; } Horizon;

#define HORIZONS_EACH 6
#define HORIZON_TILT 15.0       // degrees, the most one is looked for at
#define TILT_STEP 0.1
#define SMOOTH 4                // pixels to each side a row is averaged over
#define FAR 11                  // how far above and below it the sky and the sea are to be even

/// The lines across `plane` (brightness, or yellow against blue) with an even area above and below: every pixel at
/// such a step votes for the lines through it. A step up from the line (a bright sky) counts in full; a step down, or
/// one as strong as a roof's against the sky, a quarter. Returns how many; 0 when out of memory.
static int find_horizons(const uint8_t *plane, int w, int h, Horizon *out) {
    const int n = w * h, margin = FAR + 1, tilts = (int)lround(2 * HORIZON_TILT / TILT_STEP) + 1;
    const double shift = w / 2.0 * tan(HORIZON_TILT * RADIANS);
    const int offsets = h + 2 * (int)ceil(shift) + 4;
    int found = 0;
    if (h <= 2 * margin || w < 32) return 0;
    float *row = malloc(sizeof(float) * n), *soft = malloc(sizeof(float) * n), *step = calloc((size_t)n, sizeof(float));
    int *steps = malloc(sizeof(int) * n);
    double *slope = malloc(sizeof(double) * tilts);
    uint16_t *votes = malloc(sizeof(uint16_t) * tilts * offsets);
    if (!row || !soft || !step || !steps || !slope || !votes) goto done;
    for (int k = 0; k < tilts; k++) slope[k] = tan((-HORIZON_TILT + k * TILT_STEP) * RADIANS);

    for (int y = 0; y < h; y++) {
        const uint8_t *p = plane + y * w;
        int sum = 0;
        for (int x = -SMOOTH; x <= SMOOTH; x++) sum += p[x < 0 ? 0 : x];
        for (int x = 0; x < w; x++) {
            row[y * w + x] = sum / (2.0f * SMOOTH + 1);
            sum += p[x + SMOOTH + 1 >= w ? w - 1 : x + SMOOTH + 1] - p[x - SMOOTH < 0 ? 0 : x - SMOOTH];
        }
    }
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++)
        soft[y * w + x] = 0.25f * row[(y ? y - 1 : 0) * w + x] + 0.5f * row[y * w + x] + 0.25f * row[(y < h - 1 ? y + 1 : y) * w + x];
    for (int y = 2; y < h - 2; y++) for (int x = 0; x < w; x++) step[y * w + x] = soft[(y - 2) * w + x] - soft[(y + 2) * w + x];

    for (int sign = 1; sign >= -1; sign -= 2) {
        int m = 0;
        for (int y = margin; y < h - margin; y++) for (int x = 6; x < w - 6; x++) {
            const int p = y * w + x;
            const float v = sign * step[p], *q = soft + p;
            if (v < 1.5f || sign * step[p - w] > v || sign * step[p + w] >= v || sign * step[p - 2 * w] > v || sign * step[p + 2 * w] > v) continue;
            // (The sea may be livelier than the sky.)
            const float above = fmaxf(fabsf(q[-3 * w] - q[-7 * w]), fabsf(q[-3 * w] - q[-FAR * w])), below = fmaxf(fabsf(q[3 * w] - q[7 * w]), fabsf(q[3 * w] - q[FAR * w]));
            if (above <= 0.5f * v + 0.5f && below <= 0.8f * v + 0.5f) steps[m++] = p;
        }
        if (!m) continue;
        memset(votes, 0, sizeof(uint16_t) * tilts * offsets);
        for (int i = 0; i < m; i++) {
            const double x = steps[i] % w - w / 2.0;
            const int y = steps[i] / w;
            for (int k = 0; k < tilts; k++) votes[k * offsets + (int)lround(y - x * slope[k] + shift) + 1]++;
        }
        for (int round = 0; round < HORIZONS_EACH / 2; round++) {
            int most = 0, tilt = 0, offset = 0;
            for (int k = 0; k < tilts; k++) for (int o = 1; o < offsets - 1; o++) {
                const uint16_t *v = votes + k * offsets + o;
                const int c = 2 * v[0] + v[-1] + v[1];
                if (c > most) { most = c; tilt = k; offset = o; }
            }
            if (!most) break;
            // The line through the steps on it, how much of the picture's width they cover, and how far apart they reach.
            enum { PARTS = 16 };
            const double at = offset - 1 - shift;
            int on[PARTS] = {0}, covered = 0, first = PARTS, last = -1;
            double k = 0, sx = 0, sy = 0, sxx = 0, sxy = 0, height = 0;
            for (int i = 0; i < m; i++) {
                const double x = steps[i] % w - w / 2.0, y = steps[i] / w;
                if (fabs(y - x * slope[tilt] - at) > 1.6) continue;
                on[(steps[i] % w) * PARTS / w]++;
                k++; sx += x; sy += y; sxx += x * x; sxy += x * y;
                height += sign * step[steps[i]];
            }
            for (int i = 0; i < PARTS; i++) if (on[i] > 0.3 * w / PARTS) {
                covered++;
                if (i < first) first = i;
                last = i;
            }
            const double cover = fmin(k / w, (double)covered / PARTS) - 0.2, reach = last < first ? 0 : (last - first + 1.0) / PARTS, spread = k * sxx - sx * sx;
            if (cover > 0 && reach > 0 && spread > 0) {
                const double s = (k * sxy - sx * sy) / spread;
                out[found++] = (Horizon){ -atan(s), sy / k - s * sx / k, cover * reach * (sign > 0 && height / k < 85 ? 1 : 0.25) };
            }
            for (int a = tilt - 15; a <= tilt + 15; a++) for (int o = offset - 8; o <= offset + 8; o++)
                if (a >= 0 && a < tilts && o >= 0 && o < offsets) votes[a * offsets + o] = 0;
        }
    }
done:
    free(row); free(soft); free(step); free(steps); free(slope); free(votes);
    return found;
}

// MARK: - The camera

/// The lines on the plane one focal length out from the lens: their middles, directions, how much each counts, and
/// one over the square of how far (as a sine) it may point past where it should.
typedef struct {
    int count, horizons;
    float mx[KEPT_SEGMENTS], my[KEPT_SEGMENTS], ux[KEPT_SEGMENTS], uy[KEPT_SEGMENTS], weight[KEPT_SEGMENTS], inverse[KEPT_SEGMENTS];
    struct { double roll, pitch, clear; } horizon[2 * HORIZONS_EACH];
    /// How far (radians) the camera's roll may be from a horizon's for it to count.
    double horizonReach;
} Scene;

/// How well each line points at `v` (1: exactly; 0: past what it's allowed), times what it counts.
static void toward(const Scene *s, const float v[3], float share, float *restrict out) {
    const int n = s->count;
    const float vx = v[0], vy = v[1], vz = v[2];
    for (int i = 0; i < n; i++) {
        const float dx = vx - s->mx[i] * vz, dy = vy - s->my[i] * vz, c = s->ux[i] * dy - s->uy[i] * dx;
        float fit = 1 - c * c / (dx * dx + dy * dy + 1e-12f) * s->inverse[i];
        fit = fit > 0 ? fit : 0;
        out[i] = share * s->weight[i] * fit * fit;
    }
}

/// How much of the picture's lines a camera turned by `roll` and looking down by `pitch` (radians) explains.
static double explain(const Scene *s, double roll, double pitch) {
#pragma clang fp reassociate(on)
    enum { DIRECTIONS = 45 };       // every 2° of the quarter turn two level directions at right angles can take
    float up[KEPT_SEGMENTS], one[KEPT_SEGMENTS], two[KEPT_SEGMENTS];
    const int n = s->count;
    const float cr = (float)cos(roll), sr = (float)sin(roll), cp = (float)cos(pitch), sp = (float)sin(pitch);
    // Down, level along the picture, and level into it, in the picture's own directions (right, down, away).
    const float down[3] = { sr * cp, cr * cp, sp }, side[3] = { cr, -sr, 0 }, ahead[3] = { -sr * sp, -cr * sp, cp };
    toward(s, down, 1, up);
    float uprights = 0, level = 0;
    for (int i = 0; i < n; i++) uprights += up[i];
    for (int j = 0; j < DIRECTIONS; j++) {
        const float c = (float)cos(j * M_PI_2 / DIRECTIONS), q = (float)sin(j * M_PI_2 / DIRECTIONS);
        const float a[3] = { c * side[0] + q * ahead[0], c * side[1] + q * ahead[1], c * side[2] + q * ahead[2] };
        const float b[3] = { c * ahead[0] - q * side[0], c * ahead[1] - q * side[1], c * ahead[2] - q * side[2] };
        toward(s, a, 0.6f, one);
        toward(s, b, 0.6f, two);
        // (A line counts once, as whichever it fits best.)
        float sum = 0;
        for (int i = 0; i < n; i++) { const float more = (one[i] > two[i] ? one[i] : two[i]) - up[i]; sum += more > 0 ? more : 0; }
        if (sum > level) level = sum;
    }
    double horizon = 0;
    for (int i = 0; i < s->horizons; i++) {
        const double r = (roll - s->horizon[i].roll) / s->horizonReach, p = (pitch - s->horizon[i].pitch) / (3 * RADIANS);
        horizon = fmax(horizon, s->horizon[i].clear * (1 - r * r - p * p));
    }
    // Pictures are mostly held about level, and looked along: what little that tells decides between equals.
    return uprights + level + 4 * horizon - 0.05 * fabs(roll) / RADIANS - 0.02 * fabs(pitch) / RADIANS;
}

int iv_level(const uint8_t *gray, const uint8_t *warm, int width, int height, double focal, IVLevel *level) {
    if (!gray || !level || width < 48 || height < 48) return 0;
    const int w = width, h = height;
    const double side = w > h ? w : h;
    if (!(focal > 0)) focal = 0.75 * side;
    Segment *lines = malloc(sizeof(Segment) * MOST_SEGMENTS);
    Scene *s = calloc(1, sizeof(Scene));
    int answer = 0;
    if (!lines || !s) goto done;
    const int found = find_segments(gray, w, h, lines);
    if (found < 0) goto done;
    s->count = found < KEPT_SEGMENTS ? found : KEPT_SEGMENTS;
    for (int i = 0; i < s->count; i++) {
        const Segment *l = lines + i;
        s->mx[i] = (float)(((l->x0 + l->x1) / 2 - w / 2.0) / focal);
        s->my[i] = (float)(((l->y0 + l->y1) / 2 - h / 2.0) / focal);
        const double dx = l->x1 - l->x0, dy = l->y1 - l->y0, d = hypot(dx, dy);
        s->ux[i] = (float)(dx / d);
        s->uy[i] = (float)(dy / d);
        s->weight[i] = (float)(l->length / side);
        const double reach = hypot(1.6 * RADIANS, 1.2 / l->length);
        s->inverse[i] = (float)(1 / (reach * reach));
    }
    for (int plane = 0; plane < (warm ? 2 : 1); plane++) {
        Horizon seen[HORIZONS_EACH];
        const int m = find_horizons(plane ? warm : gray, w, h, seen);
        for (int i = 0; i < m; i++) {
            s->horizon[s->horizons].roll = seen[i].roll;
            s->horizon[s->horizons].pitch = -atan((seen[i].y - h / 2.0) * cos(seen[i].roll) / focal);
            s->horizon[s->horizons++].clear = seen[i].clear;
        }
    }
    if (!s->count && !s->horizons) goto done;

    // Every half degree of turn, each with the pitch that suits it best.
    enum { ROLLS = 81, PITCHES = 31 };
    double best[ROLLS], top = -1e9, roll = 0, pitch = 0, other = -1e9;
    s->horizonReach = 0.9 * RADIANS;
    for (int i = 0; i < ROLLS; i++) {
        best[i] = -1e9;
        for (int j = 0; j < PITCHES; j++) {
            const double e = explain(s, (-20 + i * 0.5) * RADIANS, (-45 + j * 3) * RADIANS);
            if (e > best[i]) best[i] = e;
            if (e > top) { top = e; roll = -20 + i * 0.5; pitch = -45 + j * 3; }
        }
    }
    for (int i = 0; i < ROLLS; i++) if (fabs(-20 + i * 0.5 - roll) > 1.6) other = fmax(other, best[i]);

    // Then to a tenth around the best, by the lines that fit it closely; a clear horizon has the last word.
    s->horizonReach = 0.4 * RADIANS;
    for (int i = 0; i < s->count; i++) {
        const double reach = hypot(0.8 * RADIANS, 1.0 / lines[i].length);
        s->inverse[i] = (float)(1 / (reach * reach));
    }
    double close = -1e9;
    for (int i = -10; i <= 10; i++) for (int j = -6; j <= 6; j++) {
        const double e = explain(s, (roll + i * 0.1) * RADIANS, (pitch + j * 0.5) * RADIANS);
        if (e > close) { close = e; level->degrees = roll + i * 0.1; level->pitch = pitch + j * 0.5; }
    }
    level->margin = top - other;
    answer = 1;
done:
    free(lines); free(s);
    return answer;
}
