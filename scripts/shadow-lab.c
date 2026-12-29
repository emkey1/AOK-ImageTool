// Remove Shadows' engine (ImageViewer/Imaging/Fill/Shadow.c) on its own, for trying it on a picture and seeing why
// it did what it did. Build and run from the repository:
//
//   cc -O2 -DIV_SHADOW_LAB -IImageViewer/Imaging/Fill scripts/shadow-lab.c ImageViewer/Imaging/Fill/Shadow.c \
//      ImageViewer/Imaging/Stitch/StitchCut.c -o shadow-lab
//   ./shadow-lab in.bmp out.bmp <x> <y> [painted.bmp | -] [cover.bmp]
//
// x, y: the point clicked, 0...1 from the top left. painted.bmp: white where the shadow was painted over (the point
// is then not used). cover.bmp: how much of each pixel was changed.
//
// `in` is a 24- or 32-bit BMP taken as sRGB (`sips -s format bmp -Z 1024 photo.heic --out in.bmp`), or a `.f32`
// file: the small copy the app itself plans on (linear Display P3 floats), which the Debug app writes with
// `-extendTest -liftShadow <image> <out.png> <x> <y> [hdr] work=<file.f32>`. Use the second to see what the app saw:
// on a picture near one of the engine's thresholds the two can go different ways. A painted.bmp for it is 1024 on
// its long side too.
//
// It prints the status (0 lifted; 1 no shadow there; 2 not sure it's a shadow, or nothing sunlit beside it), what
// changed, the shadow's depth per channel, and how sure it was: the pairs across the edge that agreed on the
// shadow's color, how much of the edge was the light's own, and the spread of the sunlit side's levels to the
// shade's. In the environment:
//
//   IV_SHADOW_TRACE=1      what it found on the way
//   IV_SHADOW_WAY=0|1|2|3|4|5  try a point only by darkness (0), only by color (1), or only by darkness taking the
//                          click at its word (2), or only on the surface clicked (3), or only by its edge (4; 5 and 6 on a close-up,
//                          on one grid and the next); what's painted, only as painted (0), only trimmed (1) or by its edge (4)
//   IV_SHADOW_DUMP=<path>  what each way found, a cell to a pixel: <path>-0.pgm, <path>-1.pgm, <path>-2.pgm; and
//                          what the third way left out as running on: <path>-runs-on.pgm; and the fourth way's
//                          surface (gray) with the shadow on it (white): <path>-surface.pgm; and the fifth way's
//                          patch, with what's lifted along with it: <path>-patch.pgm
//   IV_SHADOW_LABELS=<path>  by its edge: which patch each cell is in (int32, a cell each), a file for each
//                          threshold tried: <path>-0.i32, -1, -2
//   IV_SHADOW_NODRIFT=1    the shade's light taken to be as the edge has it all the way across the shadow
//   IV_SHADOW_FACE=cx,cy,rx,ry[,x,y,x,y[,x,y]]  the picture is the part round a face, and this the face in it
//                          (an ellipse: center and radii, 0...1 of the picture; then its two eyes and its mouth,
//                          if known): planned as a shadow across a face. With IV_SHADOW_DUMP=<path> the planner's
//                          maps are written too: <path>-skin.pgm, -shade, -sun, -protect, -within, -support, -up
//   IV_SHADOW_CLOSE=1      the picture is the part round a face, and a shadow on it is looked for by its edge, on two
//                          grids, as the app does where the face's own way declines (or first, for paint)
//   IV_SHADOW_HIST=1       with a face: how common each level of its skin is, from over the sun's level down (with TRACE)
//   IV_SHADOW_EXPOSURE=<x> what's written made that much brighter or darker (0.45, to look at an HDR photo's copy,
//                          whose sunlit side is brighter than white)

#include "Shadow.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// (A BMP header's numbers sit at odd offsets: read and written a byte at a time.)
static int get32(const unsigned char *p) { return (int)((unsigned)p[0] | (unsigned)p[1] << 8 | (unsigned)p[2] << 16 | (unsigned)p[3] << 24); }
static int get16(const unsigned char *p) { return p[0] | p[1] << 8; }
static void put32(unsigned char *p, int v) { p[0] = (unsigned char)v; p[1] = (unsigned char)(v >> 8); p[2] = (unsigned char)(v >> 16); p[3] = (unsigned char)(v >> 24); }
static void put16(unsigned char *p, int v) { p[0] = (unsigned char)v; p[1] = (unsigned char)(v >> 8); }

static unsigned char *read_bmp(const char *path, int *w, int *h) {
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "can't open %s\n", path); exit(2); }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *b = malloc((size_t)size);
    if (fread(b, 1, (size_t)size, f) != (size_t)size) { fprintf(stderr, "can't read %s\n", path); exit(2); }
    fclose(f);
    int off = get32(b + 10), W = get32(b + 18), H = get32(b + 22), bpp = get16(b + 28) / 8;
    int row = (W * bpp + 3) / 4 * 4, HH = abs(H);
    unsigned char *rgba = malloc((size_t)W * HH * 4);
    for (int y = 0; y < HH; y++) {
        const unsigned char *src = b + off + (long)(H > 0 ? HH - 1 - y : y) * row;
        for (int x = 0; x < W; x++) {
            unsigned char *px = rgba + ((long)y * W + x) * 4;
            px[0] = src[x * bpp + 2]; px[1] = src[x * bpp + 1]; px[2] = src[x * bpp]; px[3] = 255;
        }
    }
    free(b);
    *w = W; *h = HH;
    return rgba;
}

static void write_bmp(const char *path, const unsigned char *rgba, int w, int h) {
    int row = (w * 3 + 3) / 4 * 4;
    unsigned char header[54] = {'B', 'M'};
    put32(header + 2, 54 + row * h); put32(header + 10, 54); put32(header + 14, 40);
    put32(header + 18, w); put32(header + 22, h);
    put16(header + 26, 1); put16(header + 28, 24); put32(header + 34, row * h);
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fwrite(header, 1, 54, f);
    unsigned char *line = calloc((size_t)row, 1);
    for (int y = h - 1; y >= 0; y--) {
        for (int x = 0; x < w; x++) {
            const unsigned char *px = rgba + ((long)y * w + x) * 4;
            line[x * 3] = px[2]; line[x * 3 + 1] = px[1]; line[x * 3 + 2] = px[0];
        }
        fwrite(line, 1, (size_t)row, f);
    }
    free(line);
    fclose(f);
}

static float decode(unsigned char v) {
    double x = v / 255.0;
    return (float)(x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4));
}

static double exposure = 1;      // (IV_SHADOW_EXPOSURE: what's written is this much brighter or darker)

static unsigned char encode(float l) {
    double x = l * exposure;
    x = x > 0 ? (x > 1 ? 1 : x) : 0;      // (and what isn't a number is black)
    x = x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055;
    return (unsigned char)(x * 255 + 0.5);
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: shadow-lab in.bmp|in.f32 out.bmp x y [painted.bmp | -] [cover.bmp]\n");
        return 2;
    }
    if (getenv("IV_SHADOW_EXPOSURE")) exposure = atof(getenv("IV_SHADOW_EXPOSURE"));
    int w, h;
    unsigned char *rgba = NULL;
    float *work = NULL;
    if (strstr(argv[1], ".f32")) {
        FILE *f = fopen(argv[1], "rb");
        int size[2];
        if (!f || fread(size, 4, 2, f) != 2) { fprintf(stderr, "can't read %s\n", argv[1]); return 2; }
        w = size[0]; h = size[1];
        work = malloc(sizeof(float) * (size_t)w * h * 3);
        if (fread(work, sizeof(float), (size_t)w * h * 3, f) != (size_t)w * h * 3) { fprintf(stderr, "%s is short\n", argv[1]); return 2; }
        fclose(f);
        rgba = malloc((size_t)w * h * 4);
        for (long i = 0; i < (long)w * h; i++) {
            for (int c = 0; c < 3; c++) rgba[i * 4 + c] = encode(work[i * 3 + c]);
            rgba[i * 4 + 3] = 255;
        }
    } else {
        rgba = read_bmp(argv[1], &w, &h);
    }
    long n = (long)w * h;
    unsigned char *painted = NULL;
    if (argc > 5 && strcmp(argv[5], "-") != 0) {
        int pw, ph;
        unsigned char *p = read_bmp(argv[5], &pw, &ph);
        if (pw != w || ph != h) { fprintf(stderr, "%s isn't the picture's size\n", argv[5]); return 2; }
        painted = malloc((size_t)n);
        for (long i = 0; i < n; i++) painted[i] = p[i * 4];
        free(p);
    }
    // The small copy, as the app makes one: at most IV_SHADOW_WORK on the long side (here the mean of each block).
    int longer = w > h ? w : h;
    double f = longer > IV_SHADOW_WORK ? (double)longer / IV_SHADOW_WORK : 1;
    int sw = (int)lround(w / f), sh = (int)lround(h / f);
    long sn = (long)sw * sh;
    float *small = calloc((size_t)sn * 3, sizeof(float)), *count = calloc((size_t)sn, sizeof(float)), *marked = calloc((size_t)sn, sizeof(float));
    float *full = malloc(sizeof(float) * (size_t)n * 4);
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            long i = (long)y * w + x;
            int xs = (int)((double)x * sw / w), ys = (int)((double)y * sh / h);
            if (xs >= sw) xs = sw - 1;
            if (ys >= sh) ys = sh - 1;
            long j = (long)ys * sw + xs;
            for (int c = 0; c < 3; c++) {
                full[i * 4 + c] = work ? work[i * 3 + c] : decode(rgba[i * 4 + c]);
                small[j * 3 + c] += full[i * 4 + c];
            }
            full[i * 4 + 3] = 1;
            count[j] += 1;
            if (painted) marked[j] += painted[i] > 127;
        }
    }
    unsigned char *limit = painted ? malloc((size_t)sn) : NULL;
    for (long j = 0; j < sn; j++) {
        for (int c = 0; c < 3; c++) small[j * 3 + c] /= count[j] > 0 ? count[j] : 1;
        if (limit) limit[j] = marked[j] * 2 > count[j] ? 255 : 0;
    }
    unsigned char *cover = calloc((size_t)n, 1);
    float transfer[IV_SHADOW_TRANSFER] = {0};
    double bounds[4];
    iv_shadow_plan *plan = NULL;
    clock_t began = clock();
    int status;
    if (getenv("IV_SHADOW_FACE")) {
        double face[10] = {0.5, 0.5, 0.25, 0.25, -1, -1, -1, -1, -1, -1};
        sscanf(getenv("IV_SHADOW_FACE"), "%lf,%lf,%lf,%lf,%lf,%lf,%lf,%lf,%lf,%lf", &face[0], &face[1], &face[2], &face[3], &face[4], &face[5],
               &face[6], &face[7], &face[8], &face[9]);
        status = iv_shadow_plan_make_face(small, sw, sh, atof(argv[3]), atof(argv[4]), limit, face, &plan, bounds);
    } else if (getenv("IV_SHADOW_CLOSE")) {
        status = iv_shadow_plan_make_close(small, sw, sh, atof(argv[3]), atof(argv[4]), limit, &plan, bounds);
    } else {
        status = iv_shadow_plan_make(small, sw, sh, atof(argv[3]), atof(argv[4]), limit, transfer, 0, &plan, bounds);
    }
    if (status == 0) {
        iv_shadow_plan_apply(plan, full, w, h, 0, 0, w, h, cover);
        iv_shadow_plan_free(plan);
    }
    printf("status %d bounds %.2f %.2f %.2f %.2f  cpu %.2f s  texture slope %.2f %.2f %.2f  depth x%.1f x%.1f x%.1f learned %.0f\n",
           status, bounds[0], bounds[1], bounds[2], bounds[3], (double)(clock() - began) / CLOCKS_PER_SEC,
           transfer[768], transfer[769], transfer[770], exp(transfer[771]), exp(transfer[772]), exp(transfer[773]), transfer[774]);
    printf("pairs agreeing %.2f  edge the light's own %.2f  spread %.2f\n", transfer[775], transfer[776], transfer[777]);
    long covered = 0;
    for (long i = 0; i < n; i++) {
        int c = cover[i];
        covered += c > 127;
        // (Mixed in the picture's encoding here, for the look; the app mixes in linear light.)
        for (int ch = 0; ch < 3; ch++) rgba[i * 4 + ch] = (unsigned char)((encode(full[i * 4 + ch]) * c + rgba[i * 4 + ch] * (255 - c) + 127) / 255);
    }
    printf("covered %.3f\n", (double)covered / (double)n);
    write_bmp(argv[2], rgba, w, h);
    if (argc > 6) {
        for (long i = 0; i < n; i++) rgba[i * 4] = rgba[i * 4 + 1] = rgba[i * 4 + 2] = cover[i];
        write_bmp(argv[6], rgba, w, h);
    }
    return status;
}
