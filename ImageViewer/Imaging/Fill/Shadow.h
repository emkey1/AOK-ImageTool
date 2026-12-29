#ifndef IV_SHADOW_H
#define IV_SHADOW_H

#include <stdint.h>

/// How many floats a plan keeps of what it learned of a picture's shadows (what shade becomes in sun, per
/// channel), to use again where a later shadow in the same picture has nothing sunlit beside it.
#define IV_SHADOW_TRANSFER 780

/// The long side of the small copy of the picture a plan is made from.
#define IV_SHADOW_WORK 1024

typedef struct iv_shadow_plan iv_shadow_plan;

/// Remove Shadows, first half: the shadow at a point found, and what lifting it takes worked out, on a small copy
/// of the picture.
///
/// The shadow is found from the point, one of two ways (and by three more, where neither finds one, or for a
/// better lift: see Shadow.c): what's as dark as it there and joined to it, less (in a
/// deep shadow) the dark things its own edge shows to be sunlit (exact, where a shadow lies on paving or a wall); or, in a picture too
/// busy for that (a field of flowers: a white one in shade is brighter than a dark one in sun), what's in shade
/// there by the colors of the shade and of the sun, each thing in shade having its twin in the sun. Or the shadow
/// is what `limit` marks (what was painted over). Either way its edge is found again by where the light steps.
/// Along that edge, where the same surface lies in shade on one side and in sun on the other, the
/// two are sampled in pairs (straight across the edge); from the pairs come what each level of shade becomes in
/// sun (a curve per channel) and how much flatter the sunlit side's texture is, and the shaded side is redrawn by
/// them. The shadow's soft edge is brought to the sunlit side's level distance by distance, so no line is left
/// where it was. What's too bright to be a matte thing in shade (a reflection, a lamp) is left alone.
///
/// - rgb:    width * height * 3 floats: the small copy (IV_SHADOW_WORK on its long side, or the picture itself if
///           smaller), linear light, rows top to bottom.
/// - x, y:   the point clicked, 0...1 from the top left. (Not used with `limit`.)
/// - limit:  width * height bytes, or NULL: what was painted over (more than half), which is then the shadow.
/// - transfer: IV_SHADOW_TRANSFER floats. With `have_transfer` nonzero, what an earlier plan for this picture
///           learned, used if this shadow's edge has no pairs to learn from. With `have_transfer` 2 it's used
///           whatever the edge shows: for a thing standing in a shadow that's already been lifted round it,
///           whose edge is the thing against the lifted ground. Filled with what this one learned (as it was, if
///           this one learned nothing), and with how sure the engine was, for looking at, even when it declines.
/// - plan:   out: the plan, to lay on with `iv_shadow_plan_apply` and free with `iv_shadow_plan_free`.
/// - bounds: out: x, y, width, height (0...1 of the picture, from the top left) of what the plan changes.
///
/// A shadow found from a point has to show itself to be one (its step every channel darker and blue least, the
/// same things either side of its edge, most of that edge the light's own); what's painted over is taken at its
/// word.
///
/// Returns 0 with a plan; 1 when there's no shadow at the point (nothing darker than its surroundings and joined
/// to it, or no step a shadow could make across its edge), when nothing was painted, when the picture is under 32
/// pixels a side, or when the plan would change nothing; 2 when what was found there doesn't show itself to be a
/// shadow, or what was painted has nothing sunlit beside it to go by. (From a point, 1 and 2 come to the same
/// thing for whoever clicked: paint over it instead.)
int iv_shadow_plan_make(const float *rgb, int width, int height, double x, double y, const uint8_t *limit,
                        float *transfer, int have_transfer, iv_shadow_plan **plan, double bounds[4]);

/// The same for a shadow across a face, which is found another way: skin is one surface, so every pixel of it
/// lies between the shade's color and the sun's (the two commonest colors of skin in the face, a good step apart),
/// by how much sun reaches it, and no edge is needed to learn from. Shaded skin is raised to three quarters of the
/// level of the sunlit skin near it, with the hue the face's sunlit skin has at that level, keeping its own
/// modelling and texture; what lies
/// among the skin (eyes, lips, brows, the rims of glasses) goes with it, and what isn't skin (hair, dark lenses,
/// the background) is left. `rgb` is a small copy of the part of the picture round the face, and `face` the face
/// in it: an ellipse (its center x, y and its radii across the face and down it), then its two eyes (x, y, x, y)
/// and its mouth (x, y), 0...1 of the copy; eyes or mouth below zero if they aren't known. The eyes and mouth
/// give the face's own way up, whichever way the head or the picture is turned. What's very dark round an eye is
/// taken for a lens, not for skin in deep shade (so give the eyes: without them a dark lens in the shade is raised
/// as skin). The point is a point on the face's skin, in the shade or in the sun; `limit` as above: what was
/// painted over, and then only that changes, and (unless it's the whole face) the paint is taken to be on the
/// shade and the sun to be outside it.
///
/// Returns 0 with a plan (`bounds` as above, of the copy); 2 when the face shows no shade and sun to tell apart,
/// or nothing would change, or the copy is under 32 pixels or the face's radii under 8.
int iv_shadow_plan_make_face(const float *rgb, int width, int height, double x, double y, const uint8_t *limit,
                             const double face[10], iv_shadow_plan **made, double bounds[4]);

/// The same for one with a sharp edge across a part of a face, a cheek or a beard or a chin: found by that edge alone,
/// in a copy as for a face (the face itself isn't needed). `limit` as above, but what's painted over must show itself
/// a shadow too. Returns 0 with a plan; 1 or 2 when there's none that does.
int iv_shadow_plan_make_close(const float *rgb, int width, int height, double x, double y, const uint8_t *limit,
                              iv_shadow_plan **made, double bounds[4]);

/// Second half: the plan laid on the picture at full size, or on a part of it.
///
/// - rgba:   width * height * 4 floats, linear light: the part of the picture whose top left is at (x, y) in a
///           picture full_width × full_height. On return the pixels `cover` covers hold the lifted picture
///           (alpha untouched).
/// - cover:  width * height bytes, out: how much of each pixel is the lifted picture (0 = none of it).
void iv_shadow_plan_apply(const iv_shadow_plan *plan, float *rgba, int width, int height, int x, int y, int full_width, int full_height,
                          uint8_t *cover);

void iv_shadow_plan_free(iv_shadow_plan *plan);

#endif
