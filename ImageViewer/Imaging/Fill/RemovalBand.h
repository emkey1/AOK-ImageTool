#ifndef RemovalBand_h
#define RemovalBand_h

#include <stdint.h>

/// Remove Objects: what to fill around an object found under a click. `hole` (width × height bytes, 1 = fill)
/// comes in as `core` (nonzero = the object) grown about `reach` pixels, to take in its soft outline and shadow;
/// in that band a pixel is taken out of `hole` when the photo just beyond the band, near it, has its color
/// (within `match` of 255, the most of red, green and blue) and the object near it is clearly another color (at
/// least `apart` further); so a sign or a post the object stood behind isn't painted over, while a part of the
/// object the mask missed (its blurred edge) still is. What's left to
/// fill but cut off from the object by what's kept (lettering on the sign) is put back too. The object and
/// the first `always` pixels of the band are always filled; they and what's filled of the band's inner half
/// are marked 2 in `hole` (to cover fully, with no fade). `rgba` is width × height RGBA. Returns how many pixels of the band were kept, or -1.
int64_t iv_removal_band(const uint8_t *rgba, const uint8_t *core, uint8_t *hole, int width, int height,
                        int always, int reach, int match, int apart);

#endif
