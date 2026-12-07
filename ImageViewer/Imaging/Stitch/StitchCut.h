#ifndef IV_STITCH_CUT_H
#define IV_STITCH_CUT_H

#include <stdint.h>

/// Splits a grid's cells in two the cheapest way: each cell is given 0 or 1 so that what the cells cost on
/// their sides, plus what it costs wherever two neighbors end up on different sides, is as little as can be.
///
/// - in:       width * height bytes: the cells that take part (the others are no one's neighbors).
/// - costZero: what each cell costs when it's given 0; costOne, when it's given 1 (not negative).
/// - right:    what it costs for a cell and the one to its right to differ; down, the one below (not negative).
/// - labels:   width * height bytes, set for the cells that take part.
///
/// Returns 0 when there's no memory for it.
int iv_grid_cut(int width, int height, const uint8_t *in, const float *costZero, const float *costOne, const float *right, const float *down,
                uint8_t *labels);

#endif
