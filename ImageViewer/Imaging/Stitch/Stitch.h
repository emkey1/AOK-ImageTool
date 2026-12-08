#ifndef IV_STITCH_H
#define IV_STITCH_H

#include <stdint.h>
#include "../Fill/ContentAwareFill.h"

/// A corner found in a picture, with what's around it described in 256 bits.
typedef struct {
    /// Where it is: pixels from the top left (a pixel's middle is at +0.5).
    float x, y;
    /// How bright the picture is around it (0...1).
    float level;
    uint64_t bits[4];
} iv_feature;

/// Finds corners in a picture, the strongest few in each cell of a grid so that they're spread over it, each
/// described so the same corner can be recognized in another picture taken beside this one (turned a little,
/// lighter or darker; not at another zoom).
///
/// - gray: width * height bytes, rows top to bottom.
///
/// Returns how many were written to `out` (at most `capacity`).
int iv_stitch_features(const uint8_t *gray, int width, int height, iv_feature *out, int capacity);

/// How picture b lies on picture a: the homography most of their matched corners agree on.
///
/// - tolerance: how far (pixels) a corner may land from its match and still agree.
/// - h:         set to the homography taking b's pixels onto a's (row-major, scaled so its determinant is 1).
/// - matched:   set to how many corners were paired at all, looking through the whole of both pictures.
/// - first:     set to how many of those pairs agree.
/// - chance:    set to how many pairs agree by chance alone: what the same second look finds with the homography
///              pushed aside, where no true pair can agree (the mean of two such looks).
/// - gain:      set to how much brighter b is than a where they show the same thing (1 = the same).
///
/// Returns how many pairs agree once corners have been paired again where the homography says to look (many
/// more than `first` when the pictures do show the same thing; about `chance` when they don't): 0 when fewer
/// than eight agree, to begin with or after looking again, or there's no memory.
int iv_stitch_align(const iv_feature *a, int countA, const iv_feature *b, int countB, double tolerance, uint64_t seed,
                    double h[9], int *matched, int *first, int *chance, double *gain);

/// A picture's broad light and color: it averaged down to lowWidth × lowHeight and blurred a little, as
/// lowWidth * lowHeight * 3 floats (0...255).
void iv_stitch_low(const uint8_t *rgba, int width, int height, float *low, int lowWidth, int lowHeight);

/// One of the pictures being stitched.
typedef struct {
    /// width * height * 4 bytes, rows top to bottom (alpha is ignored).
    const uint8_t *rgba;
    int width, height;
    /// From `iv_stitch_low`.
    const float *low;
    int lowWidth, lowHeight;
    /// The same again, far smaller: only how light and what color each part of the picture is.
    const float *base;
    int baseWidth, baseHeight;
    /// Takes a direction seen from the view (x right, y down, z ahead) to this picture's pixels (row-major;
    /// the direction is behind this picture's camera where the third coordinate isn't positive).
    double toSource[9];
    /// Its pixels are multiplied by this (to even out the pictures' exposures).
    float gain;
} iv_stitch_source;

enum {
    /// A flat view: straight lines stay straight (wide views stretch toward the sides).
    IV_STITCH_FLAT = 0,
    /// The view wrapped on an upright cylinder: for wide views side to side.
    IV_STITCH_CYLINDER = 1,
    /// On a sphere: for views that reach far up and down as well.
    IV_STITCH_SPHERE = 2,
};

/// Which picture shows where they overlap: a grid laid over everything the pictures take in (a sphere's
/// worth of directions around the view they were lined up in), each cell given to one picture, so that the
/// lines between them (the seams) run where the pictures on either side look alike.
typedef struct {
    int width, height, count;
    /// Cells to a radian, and the grid's top left corner on the sphere, in cells (the view's middle is 0, 0).
    double scale, left, top;
    /// For each picture in turn, width * height bytes: 255 in its own cells, 0 in the others'.
    uint8_t *own;
    /// The same, blurred: where it gives way to its neighbors gradually.
    uint8_t *soft;
} iv_stitch_seams;

/// Works out the seams.
///
/// - order:  the pictures' indices, the first laid down first: each later one takes what nothing covers yet,
///           and of what it shares with the ones before, the side of the cheapest line through it.
/// - fine:   how finely each picture shows things, as the base-2 logarithm of its pixels to a radian, or NULL
///           when that isn't known (then no picture is preferred for it).
/// - scale:  cells to a radian (made coarser if the grid would have more than about `maxCells` cells).
/// - bias:   how much a cell prefers the picture it's nearer the middle of (as levels of 255 across a seam).
/// - prefer: how much a cell prefers the picture that shows it more finely, for each doubling (the same units).
/// - soften: how far `soft` is blurred, in cells.
///
/// Returns NULL when nothing of the pictures shows, or there's no memory. Free it with `iv_stitch_seams_free`.
iv_stitch_seams *iv_stitch_seams_make(const iv_stitch_source *sources, int count, const int *order, const float *fine, double scale, int maxCells,
                                      float bias, float prefer, float soften);
void iv_stitch_seams_free(iv_stitch_seams *seams);

/// What of the view a stitched picture shows.
typedef struct {
    int projection;
    /// Pixels to one unit of the view: a radian around a cylinder or sphere, the focal length of a flat view.
    double scale;
    /// The picture's top left corner in the view, in its pixels (the view's middle is 0, 0).
    double left, top;
    /// The seams between the pictures (NULL: each gives way to the next over all they share), and what takes
    /// a direction of this view to the view the seams were worked out in (row-major).
    const iv_stitch_seams *seams;
    double toSeams[9];
} iv_stitch_view;

/// Where the pictures fall in a view of this projection and scale: the pixel rectangle around all of them
/// (left, top, right, bottom; the view's middle is 0, 0). Parts of a picture too far round to show (more than
/// about 70° off the middle of a flat view, or behind it) are left out; `trimmed` is set to 1 when there are
/// any. Returns 0 when nothing of the pictures shows at all.
int iv_stitch_bounds(const iv_stitch_source *sources, int count, int projection, double scale, double bounds[4], int *trimmed);

/// The pictures laid over each other in the view. Where they overlap, how light and what color they are (each
/// picture's `base`) cross-fades over all they share, which hides what's left of their different exposures;
/// everything finer comes from one picture, the one the seams give that place to, and gives way to the next
/// over a short stretch (shorter for fine detail than for broad shapes): so nothing shows twice, even when the
/// pictures don't quite agree. Without seams, the picture with more of itself around a point gives the detail.
///
/// - out:     width * height * 4 bytes, rows top to bottom; alpha is 255 where a picture covers, 0 elsewhere.
/// - quality: 0 samples the pictures quickly (for a preview), 1 sharply.
///
/// Returns IV_FILL_OK, IV_FILL_CANCELLED or IV_FILL_BAD_INPUT.
int iv_stitch_render(const iv_stitch_source *sources, int count, const iv_stitch_view *view, uint8_t *out, int width, int height,
                     int quality, iv_fill_progress progress, void *context);

/// The largest upright rectangle of `rgba` (width * height * 4 bytes) that's covered everywhere (alpha 255),
/// as x, y, width, height from the top left. Returns 0 when nothing is covered.
int iv_stitch_covered_rect(const uint8_t *rgba, int width, int height, int rect[4]);

/// Gives each pixel of `rgba` (in place) that isn't covered (alpha under 255) the color of the covered pixels
/// nearest it, and makes it covered: for a picture that's covered but for stray pixels at its edges. Returns
/// how many pixels that was, or -1 when none is covered to take a color from (or memory ran out; `rgba` is
/// then as it was but for the alpha of what's uncovered).
int64_t iv_stitch_spread(uint8_t *rgba, int width, int height);

#endif
