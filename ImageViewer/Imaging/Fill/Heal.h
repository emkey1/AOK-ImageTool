#ifndef IV_HEAL_H
#define IV_HEAL_H

#include <stdint.h>

/// The healing brush: where `mask` covers (more than 2/255), `dst` gets `src`'s detail in its own color and
/// light. The difference between the two just outside the mask is carried smoothly across it (a membrane:
/// Laplace's equation, solved coarse to fine) and added to `src`, so the result meets `dst` without an edge. Pixels
/// outside the mask, and alpha, are left alone; blending by `mask` is left to the caller.
///
/// What's just outside the mask counts only where it's the kind of thing the stroke is on: another thing there
/// (beyond an edge from where the stroke is, and under 45 in 100 of the rim at most: a jacket beside the shirt being
/// mended) is left out, so its color isn't carried across; and where the mask lies over that thing at less than
/// half strength (a soft brush's edge) `dst` is left as it is, rising to fully painted where the mask is whole.
/// See `leaveOutStrangers` in Heal.c.
///
/// - dst, src: width * height * 4 bytes, rows top to bottom; `src` is what to copy, already lined up with `dst`.
/// - mask: width * height bytes.
/// Returns 0 when nothing around the mask is outside it (nothing to take the color from).
int iv_heal(uint8_t *dst, const uint8_t *src, const uint8_t *mask, int width, int height);

/// The same, for pixels that aren't in sRGB or something near it. What's another thing is told by its edge, an
/// amount of 255 as the eye sees it, and that's sRGB's scale: an HDR photo's own numbers (PQ) hold a dark jacket
/// and a lit shirt 30 of 255 apart that are 90 apart on screen. `seenDst` and `seenSrc` are the same pixels as
/// `dst` and `src` in sRGB; only what's left out is judged by them, and the healing is done in `dst`'s own
/// numbers. With either NULL it's `iv_heal`.
int iv_heal_as_seen(uint8_t *dst, const uint8_t *src, const uint8_t *mask, int width, int height, const uint8_t *seenDst, const uint8_t *seenSrc);

#endif
