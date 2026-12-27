#ifndef IV_STRAIGHTEN_H
#define IV_STRAIGHTEN_H

#include <stdint.h>

/// How a picture was taken, as its straight lines tell it.
typedef struct {
    /// How far to turn the picture clockwise to level it, in degrees.
    double degrees;
    /// How far down the camera looked, in degrees (up: below zero). A by-product, rougher than `degrees`.
    double pitch;
    /// How much better this explains the lines than the best answer more than 1.5° away does. About 0.2 for a turn
    /// that can be believed; over 1 where there are walls, or a clear horizon.
    double margin;
} IVLevel;

/// How far a picture is turned from level: the camera's turn and pitch that best explain its straight lines
/// together, with uprights meeting at one point above or below, receding level lines meeting on the horizon, and
/// the horizon itself where the sea or a plain shows it.
///
/// - gray:  width * height bytes, rows top to bottom.
/// - warm:  the same for how yellow each pixel is against blue (128: neither), for a horizon at sunset that's as
///          bright as the sky above it. May be NULL.
/// - focal: the lens's focal length in pixels; 0 when it isn't known (a phone's main camera is taken).
///
/// Returns 1, or 0 when there are no lines (or it's too small, or out of memory).
int iv_level(const uint8_t *gray, const uint8_t *warm, int width, int height, double focal, IVLevel *level);

#endif
