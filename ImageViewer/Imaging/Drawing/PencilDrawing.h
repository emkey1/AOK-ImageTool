#ifndef PencilDrawing_h
#define PencilDrawing_h

#include <stdint.h>

/// A picture drawn in pencil, stroke by stroke: the strokes, and the paper they're on. Made once at one size
/// (`iv_drawing_make`), then put on paper at any (`iv_drawing_render`): the same strokes, as sharp as asked for.
typedef struct IVDrawing IVDrawing;

/// Draws `rgba` (sRGB, 8 bits, opaque; `width`×`height`). `unit` sizes the pencils: 1 suits a picture about 2,000
/// pixels long. `faces`: `faceCount` faces as center x, y, width, height in pixels, y down, drawn with a finer
/// pencil. `colored`: with colored pencils rather than graphite. NULL if there's no memory for it.
IVDrawing *iv_drawing_make(const uint8_t *rgba, int width, int height, int bytesPerRow, float unit,
                           const float *faces, int faceCount, int colored);

/// The part of the drawing at `x`, `y`, `width`×`height` (y down), the whole of it being `fullWidth`×`fullHeight`
/// there, as sRGB, 8 bits, opaque. Any number at once. 0 if there's no memory for it.
int iv_drawing_render(const IVDrawing *drawing, int fullWidth, int fullHeight, int x, int y, int width, int height,
                      uint8_t *rgba, int bytesPerRow);

int iv_drawing_stroke_count(const IVDrawing *drawing);
void iv_drawing_free(IVDrawing *drawing);

#endif
