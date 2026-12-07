// The Adjust panel's eight colors (reds, oranges … magentas), each made more or less saturated, lighter or
// darker, or shifted in hue on its own: a Core Image color kernel, so every pixel is worked out exactly (a
// lookup table bands in skies) and bright HDR and wide-gamut colors pass through unclipped. `ColorMix` in
// ColorMix.swift says what the numbers mean and makes this kernel's arguments; DEVELOPMENT.md has the reasons.
//
// The colors it works on are the ones the picture can hold, which is what's on the screen: Contrast and
// Saturation, which come before it, leave dark colors with parts below zero, and those are taken as the color
// they're shown as (see `colorMix`, first step).
//
// Built with -fcikernel, by the Metal compiler and its linker: the target's MTL_COMPILER_FLAGS and MTLLINKER_FLAGS.

#include <CoreImage/CoreImage.h>

extern "C" { namespace coreimage {

    // Luminance of a linear sRGB color.
    static constant float3 luma = float3(0.2126, 0.7152, 0.0722);

    // OKLab (Björn Ottosson) from linear sRGB: lightness, then (a, b). Hue and chroma there match what's seen,
    // whatever the brightness.
    static inline float3 toOKLab(float3 rgb) {
        float3 lms = float3(dot(rgb, float3(0.4122214708, 0.5363325363, 0.0514459929)),
                            dot(rgb, float3(0.2119034982, 0.6806995451, 0.1073969566)),
                            dot(rgb, float3(0.0883024619, 0.2817188376, 0.6299787005)));
        float3 q = sign(lms) * pow(abs(lms), float3(1.0 / 3.0));
        return float3(dot(q, float3(0.2104542553, 0.7936177850, -0.0040720468)),
                      dot(q, float3(1.9779984951, -2.4285922050, 0.4505937099)),
                      dot(q, float3(0.0259040371, 0.7827717662, -0.8086757660)));
    }

    // And back.
    static inline float3 fromOKLab(float L, float2 ab) {
        float3 q = float3(L + 0.3963377774 * ab.x + 0.2158037573 * ab.y,
                          L - 0.1055613458 * ab.x - 0.0638541728 * ab.y,
                          L - 0.0894841775 * ab.x - 1.2914855480 * ab.y);
        float3 lms = q * q * q;
        return float3(dot(lms, float3(4.0767416621, -3.3077115913, 0.2309699292)),
                      dot(lms, float3(-1.2684380046, 2.6097574011, -0.3413193965)),
                      dot(lms, float3(-0.0041960863, -0.7034186147, 1.7076147010)));
    }

    // Linear sRGB from OKLab's LMS, a row for each of red, green and blue (fromOKLab's last step), and the
    // luminance of an LMS color.
    static constant float3 redOf = float3(4.0767416621, -3.3077115913, 0.2309699292);
    static constant float3 greenOf = float3(-1.2684380046, 2.6097574011, -0.3413193965);
    static constant float3 blueOf = float3(-0.0041960863, -0.7034186147, 1.7076147010);

    // How far along the straight line from `from` (inside the gamut) to `to` the gamut reaches: 1 or more when
    // `to` is inside it, less when the line leaves it on the way. The gamut is the one whose matrix rows are
    // g0…g2, and inside means no component there below zero (or below `slack`, zero or less, times the
    // luminance). In linear light that's a cone with flat sides, which a straight line leaves once, at a place
    // that has a formula and moves smoothly as the two colors do.
    static inline float reach(float3 from, float3 to, float slack, float3 g0, float3 g1, float3 g2) {
        float3 a = max(float3(dot(from, g0), dot(from, g1), dot(from, g2)) - slack * dot(from, luma), float3(0.0));
        float3 b = float3(dot(to, g0), dot(to, g1), dot(to, g2)) - slack * dot(to, luma);
        float3 fall = a - b;
        float3 t = float3(fall.x > 1e-9 ? a.x / fall.x : 1e9, fall.y > 1e-9 ? a.y / fall.y : 1e9, fall.z > 1e-9 ? a.z / fall.z : 1e9);
        return min(t.x, min(t.y, t.z));
    }

    // A color brought inside the gamut, if it's outside: along the straight line toward the gray of its
    // lightness, which for a color only a little outside moves it a little, at very nearly the same hue.
    static inline float3 held(float3 color, float L, float slack, float3 g0, float3 g1, float3 g2) {
        float3 gray = float3(L * L * L);
        float r = reach(gray, color, slack, g0, g1, g2);
        return r < 1.0 ? mix(gray, color, r) : color;
    }

    // How wide the gamut's soft edge is: within this much of the edge (a component under a twentieth of what a
    // gray as light would have), a color counts as partly outside.
    static constant float soft = 0.05;

    // The area under "how far inside" (nothing at the edge, all of it `soft` in from it) up to a margin of x.
    static inline float area(float x) {
        return x <= 0.0 ? 0.0 : (x < soft ? x * x / (2.0 * soft) : x - 0.5 * soft);
    }

    // What a chroma (a, b) adds to the cube roots of LMS (fromOKLab's first step): a color of lightness L and
    // x times that chroma has the cube roots L + x * spoke(ab).
    static inline float3 spoke(float2 ab) {
        return float3(0.3963377774 * ab.x + 0.2158037573 * ab.y, -0.1055613458 * ab.x - 0.0638541728 * ab.y, -0.0894841775 * ab.x - 1.2914855480 * ab.y);
    }

    // How far inside the color with these cube roots of LMS is: the least of its gamut components (e0…e2 give
    // them from LMS, less the slack) and of its LMS, which a real color has none of below zero. (A gamut may
    // reach past the colors there are: ProPhoto's blue corner. Nothing is pushed out there.)
    static inline float margin(float3 roots, float3 e0, float3 e1, float3 e2) {
        float3 lms = roots * roots * roots;
        return min(min(dot(lms, e0), dot(lms, e1)), min(min(dot(lms, e2), lms.x), min(lms.y, lms.z)));
    }

    // How much room a color of lightness L and chroma `ab` has, measured along its own hue and lightness.
    //
    // Not "how far until the edge": followed outward at one hue and lightness, colors near pure blue run along
    // the gamut's side instead of through it (the red hovers at zero, a hair under and a hair over, for a tenth
    // of the way), so the first place outside is in one spot for one blue and far from it for the next, and a
    // limit set there tore a boosted sky along a line. Instead every step of the way counts for as much as it
    // is inside, and the edge is soft: a color goes from inside to outside over `soft`, not at a point. Then a
    // hair's difference in the color is a hair's difference in the room. (Once outside is outside for good:
    // the lowest margin so far is what counts, so the far side of a dip adds nothing.)
    //
    // `within`: of the way from gray out to the color, the part that's inside, 0 to 1.
    static inline float within(float L, float2 ab, float3 e0, float3 e1, float3 e2) {
        float3 k = spoke(ab);
        float unit = L * L * L;
        float lowest = 1e9;
        float inside = 0.0;
        for (int i = 0; i <= 12; i++) {
            float next = min(lowest, margin(L + k * (float(i) / 12.0), e0, e1, e2) / unit);
            if (i > 0) {
                float drop = lowest - next;
                inside += drop > 1e-6 ? (area(lowest) - area(next)) / drop : clamp(lowest / soft, 0.0, 1.0);
            }
            lowest = next;
        }
        return inside / 12.0;
    }

    // `beyond`: from the color outward, how many times its own chroma there's room for, 0 to 3 (which is all a
    // boost can use). Measured the same way whatever is asked for, at steps that start fine and widen: measured
    // over just the stretch a boost asked for, in twelve even steps, a longer stretch placed the edge
    // elsewhere, and more Saturation could give a strong blue less. (Thirty-two steps: with twenty-four, a
    // color could come out a hair less saturated than a paler one of its hue, at Rec. 2020's blue corner.)
    static inline float beyond(float L, float2 ab, float3 e0, float3 e1, float3 e2) {
        float3 k = spoke(ab);
        float unit = L * L * L;
        float lowest = 1e9;
        float inside = 0.0;
        float last = 1.0;
        for (int i = 0; i <= 32; i++) {
            float u = float(i) / 32.0;
            float x = 1.0 + 3.0 * u * u;
            float next = min(lowest, margin(L + k * x, e0, e1, e2) / unit);
            if (i > 0) {
                float drop = lowest - next;
                inside += (x - last) * (drop > 1e-6 ? (area(lowest) - area(next)) / drop : clamp(lowest / soft, 0.0, 1.0));
            }
            lowest = next;
            last = x;
        }
        return inside;
    }

    // Those, averaged with the same for the hues just under a degree to either side. At pure blue the room
    // changes by a tenth within a fraction of a degree (that's the gamut's shape there, not an error), which
    // two blues one step apart in an 8-bit picture can straddle; averaged, the change is spread over degrees.
    static inline float withinAbout(float L, float2 ab, float3 e0, float3 e1, float3 e2) {
        float2 across = float2(-ab.y, ab.x) * 0.01396218;
        float2 along = ab * 0.99990253;
        return (within(L, along - across, e0, e1, e2) + within(L, ab, e0, e1, e2) + within(L, along + across, e0, e1, e2)) / 3.0;
    }
    static inline float beyondAbout(float L, float2 ab, float3 e0, float3 e1, float3 e2) {
        float2 across = float2(-ab.y, ab.x) * 0.01396218;
        float2 along = ab * 0.99990253;
        return (beyond(L, along - across, e0, e1, e2) + beyond(L, ab, e0, e1, e2) + beyond(L, along + across, e0, e1, e2)) / 3.0;
    }

    // The strongest component of a color in the gamut whose rows are g0…g2.
    static inline float strongest(float3 color, float3 g0, float3 g1, float3 g2) {
        return max(dot(color, g0), max(dot(color, g1), dot(color, g2)));
    }

    // s:        the pixel, in Core Image's working space (linear sRGB, extended: wide-gamut colors have a
    //           component below zero, HDR ones above one).
    // satA/B:   what each color's chroma is multiplied by (red, orange, yellow, green / aqua, blue, purple, magenta).
    // briA/B:   each color's brightness, in stops.
    // hueA/B:   each color's hue shift, in degrees of OKLab hue.
    // g0…g2:    rows of the matrix from the working space to the picture's own color space in linear light,
    //           whose gamut the result is kept inside.
    // f0…f2:    the same for the gamut the pixel is brought into before anything else: the picture's own, or
    //           for a picture kept in an extended-range space (extended sRGB or Display P3, not an HDR photo's
    //           PQ or HLG), which has colors beyond its own primaries, Rec. 2020's.
    // ceiling:  how bright (in the picture's space) brightening may take a color: 1 for an ordinary picture.
    //           Below zero, nothing is changed and each pixel comes back as the color the picture can hold
    //           (the first step below, on its own): what the eyedropper reads.
    float4 colorMix(sample_t s, float4 satA, float4 satB, float4 briA, float4 briB, float4 hueA, float4 hueB,
                    float3 g0, float3 g1, float3 g2, float3 f0, float3 f1, float3 f2, float ceiling) {
        float4 px = unpremultiply(s);
        float3 rgb = px.rgb;
        bool taken = false;   // `rgb` is no longer the pixel as it came

        // First, the color as the picture can hold it. What comes before this (Warmth and Tint pushed far;
        // Contrast and Saturation, when the kernel ran after them) works in linear light without limits and
        // can leave a color with a part below zero, which the screen shows as zero: (-0.03, 0, 0.24) is seen
        // as a pure blue. Taken as the numbers they are, such "colors" have a hue that's noise, or none (with
        // Contrast up, many of a picture's dark colored pixels were no color at all by their numbers, and were
        // left as they were while the rest went gray). So a part below zero is zero here, as on the screen:
        // that is the color that's judged and changed. A pixel that isn't changed goes back as it came, with
        // its numbers (see the end).
        float3 own = float3(dot(rgb, f0), dot(rgb, f1), dot(rgb, f2));
        if (min(own.x, min(own.y, own.z)) < 0.0) {
            own = max(own, float3(0.0));
            // (Back through the inverse of that matrix: its columns are the cross products of its rows.)
            float3 c0 = cross(f1, f2);
            rgb = (c0 * own.x + cross(f2, f0) * own.y + cross(f0, f1) * own.z) / dot(f0, c0);
            taken = true;
        }
        // And a color there is. A gamut may reach past the colors there are (ProPhoto's blue corner: one of
        // OKLab's LMS at zero or under), where hue swings on a hair or means nothing. Such a number is taken
        // as the nearest color there is: brought toward the gray of its greatest LMS until its least is a
        // fiftieth of that. (Every color of sRGB, Display P3, Adobe RGB and Rec. 2020 is clear of it: Rec.
        // 2020's blue, the nearest, is at a thirtieth.)
        float3 lms0 = float3(dot(rgb, float3(0.4122214708, 0.5363325363, 0.0514459929)),
                             dot(rgb, float3(0.2119034982, 0.6806995451, 0.1073969566)),
                             dot(rgb, float3(0.0883024619, 0.2817188376, 0.6299787005)));
        float most = max(lms0.x, max(lms0.y, lms0.z));
        float least = min(lms0.x, min(lms0.y, lms0.z));
        if (least < 0.02 * most) {
            rgb = most > 0.0 ? mix(float3(most), rgb, 0.98 * most / (most - least)) : float3(0.0);
            taken = true;
        }
        if (ceiling < 0.0) { return taken ? premultiply(float4(rgb, px.a)) : s; }

        float3 lab = toOKLab(rgb);
        float L = lab.x;
        float C = length(lab.yz);
        // Black, or gray: no hue to go by, nothing to change.
        if (!(L > 1e-4) || !(C > 1e-6)) { return s; }

        // Which two colors the hue lies between, and how far along (eased, so each color's range has a level top
        // and no corners).
        float centers[9] = { 25.0, 62.0, 103.0, 140.0, 192.0, 253.0, 300.0, 335.0, 385.0 };
        float sat[9] = { satA.x, satA.y, satA.z, satA.w, satB.x, satB.y, satB.z, satB.w, satA.x };
        float bri[9] = { briA.x, briA.y, briA.z, briA.w, briB.x, briB.y, briB.z, briB.w, briA.x };
        float hue[9] = { hueA.x, hueA.y, hueA.z, hueA.w, hueB.x, hueB.y, hueB.z, hueB.w, hueA.x };
        float h = atan2(lab.z, lab.y) * 57.29577951;
        if (h < centers[0]) { h += 360.0; }
        int i = 0;
        for (int k = 1; k < 8; k++) { if (h >= centers[k]) { i = k; } }
        float t = clamp((h - centers[i]) / (centers[i + 1] - centers[i]), 0.0, 1.0);
        float w = t * t * (3.0 - 2.0 * t);
        float K = mix(sat[i], sat[i + 1], w);
        float B = mix(bri[i], bri[i + 1], w);
        float H = mix(hue[i], hue[i + 1], w);
        if (abs(K - 1.0) + abs(B) + abs(H) < 1e-5) { return s; }

        // A color that's outside the picture's own gamut to begin with (in an extended-range picture: any other
        // was brought inside above) may stay as far out.
        float y0 = dot(rgb, luma);
        float3 in0 = float3(dot(rgb, g0), dot(rgb, g1), dot(rgb, g2));
        float slack = y0 > 0.0 ? min(0.0, min(in0.x, min(in0.y, in0.z)) / y0) : 0.0;
        float top0 = max(in0.x, max(in0.y, in0.z));
        // The gamut's components, less that slack, from LMS (see `margin`).
        float3 lumaOf = luma.x * redOf + luma.y * greenOf + luma.z * blueOf;
        float3 e0 = g0.x * redOf + g0.y * greenOf + g0.z * blueOf - slack * lumaOf;
        float3 e1 = g1.x * redOf + g1.y * greenOf + g1.z * blueOf - slack * lumaOf;
        float3 e2 = g2.x * redOf + g2.y * greenOf + g2.z * blueOf - slack * lumaOf;

        // Hue and chroma are changed in OKLab, at the same lightness, which is exact about hue; the room there
        // is at that hue and lightness says how far the picture's gamut lets them go.
        float3 color = rgb;
        float2 ab = lab.yz;
        float Lc = L;
        bool exact = true;   // `color` is still fromOKLab(Lc, ab)

        // Hue: turned. Where the new hue has less room than the old one, the color is made paler by as much
        // (by the two hues' room, one over the other, so that no turn at all is no change at all, even for a
        // color on the edge).
        if (abs(H) > 1e-4) {
            float turn = H * 0.01745329252;
            float2 turned = float2(ab.x * cos(turn) - ab.y * sin(turn), ab.x * sin(turn) + ab.y * cos(turn));
            float had = withinAbout(L, ab, e0, e1, e2);
            float has = withinAbout(L, turned, e0, e1, e2);
            ab = turned * min(1.0, has / max(had, 1e-6));
            color = fromOKLab(L, ab);
            // (The soft edge can leave it a hair outside.)
            float3 gray = float3(L * L * L);
            float r = reach(gray, color, slack, g0, g1, g2);
            if (r < 1.0) {
                color = mix(gray, color, r);
                exact = false;
            }
        }

        // Chroma: scaled. Down is always inside. Up, the color gets all it was asked for where there's room for
        // twice that, and less the less room there is, closing in on the gamut's edge without reaching it: so
        // a boosted area keeps its shading instead of clipping to a flat patch.
        float wanted = max(K, 0.0);
        if (abs(wanted - 1.0) > 1e-6) {
            if (!exact) {
                float3 now = toOKLab(color);
                Lc = now.x;
                ab = now.yz;
            }
            float scale = wanted;
            if (wanted > 1.0) {
                float r = min(beyondAbout(Lc, ab, e0, e1, e2) / (wanted - 1.0), 2.0);
                scale = 1.0 + (wanted - 1.0) * (r - 0.25 * r * r);
            }
            color = held(fromOKLab(Lc, ab * scale), Lc, slack, g0, g1, g2);
        }
        float3 result = color;

        // That edge is where a component runs out (reaches zero). The other way out is past white: at the same
        // lightness, a more saturated color has a stronger strongest component, and a light one (a sky at full
        // blue) has no room for that. So the color is never left stronger in its strongest component than it
        // was: what the saturation would add there is taken off the whole color instead, which keeps its hue
        // and its saturation and makes it deeper, as film does. By the same measure whatever the brightness,
        // so a sky keeps all its shading (holding the lightness until white is reached, and only then giving
        // way, flattens the brightest part).
        if (wanted > 1.0 || abs(H) > 1e-4) {
            float top1 = strongest(result, g0, g1, g2);
            if (top0 > 0.0 && top1 > top0) { result *= top0 / top1; }
        }

        // Brightness: only for what has a color to speak of (a gray's hue is noise). Darker is a plain
        // multiply: a stop less light at the end, as saturated as it was. Lighter is a multiply too, where
        // there's room under white: a stop more light at most, easing toward white's lightness without
        // reaching it. Where there isn't (a sky already at full blue), the only lighter there is, is paler.
        // Of what the color would be over by, a part is given up as lightness and the rest as chroma: all
        // lightness for a color a hair over, more of it chroma the further over it is (all of it chroma at once
        // made a yellow one step under full strength stay as it was and the one at full strength go visibly
        // pale, for a hundredth more light). And less of it chroma the nearer white the color is, where a
        // little more light costs a lot of chroma: a full yellow, a thirtieth from white, gives up a sixth of
        // its saturation, where a sky at full blue gives up a third.
        //
        // The chroma is given up along the straight line in linear light to the gray of that lightness, where
        // the strongest component falls evenly and meets white's level at one place, which has a formula. (At
        // one hue and lightness in OKLab it doesn't: near yellow it stays level most of the way to gray, so
        // where it comes under white swung between one pale yellow and the next, and in ProPhoto it rises and
        // falls, with two answers.) That line drifts in hue, blue toward purple, so the hue is put back after,
        // and what that adds to the strongest component is taken off the whole color.
        float stops = B * smoothstep(0.015, 0.085, C / L);
        if (stops < 0.0) {
            result *= exp2(stops);
        } else if (stops > 0.0) {
            float3 now = toOKLab(result);
            float white = pow(ceiling, 1.0 / 3.0);
            if (now.x > 1e-4 && now.x < white) {
                float lighter = white * (1.0 - pow(1.0 - now.x / white, exp2(stops / 3.0)));
                float roof = max(ceiling, strongest(result, g0, g1, g2));
                float gain = lighter / now.x;
                float3 lit = result * (gain * gain * gain);
                float past = strongest(lit, g0, g1, g2) / roof - 1.0;
                if (past > 0.0) {
                    // Of what it's over by, the part given up as chroma: none of a hair, up to all of a lot,
                    // or up to eight times the room there is between the gray that light and white.
                    float share = min(1.0, 8.0 * (1.0 - lighter * lighter * lighter / roof)) * past / (past + 0.03);
                    float less = pow(1.0 + past, (share - 1.0) / 3.0);
                    float top = roof * pow(1.0 + past, share);
                    lighter *= less;
                    float gray = lighter * lighter * lighter;
                    float3 pale = toOKLab(mix(float3(gray), lit * (less * less * less), (roof - gray) / (top - gray)));
                    float chroma = length(pale.yz);
                    float was = length(now.yz);
                    lighter = pale.x;
                    lit = was > 1e-9 ? fromOKLab(lighter, now.yz * (chroma / was)) : float3(lighter * lighter * lighter);
                    float over = strongest(lit, g0, g1, g2) / roof;
                    if (over > 1e-6) {
                        lit /= over;
                        lighter *= pow(over, -1.0 / 3.0);
                    }
                }
                result = held(lit, lighter, slack, g0, g1, g2);
            }
        }

        // What the first step took off a pixel (a part below zero; a number that's no color) is nothing the
        // screen shows, but what comes after the kernel works from it: Contrast, Saturation, Sharpness, a
        // filter. So a pixel no slider reaches went back above with its numbers as they came (when every pixel
        // was returned as taken, the first touch of any color's slider shifted the whole picture under those
        // later stages), and one that a slider reaches only a little gets most of them back: the more it's
        // changed, the less, and none from a tenth of a slider's travel on, where it is the changed color
        // and nothing else (every Saturation at -100 leaves gray, whatever the numbers were). In between, a
        // part that was below zero and that the change would bring above it comes up a little later than
        // the change alone would have it. (A tenth and not a quarter: measured on colors as Warmth and Tint
        // leave them, what shows is nearer the change alone, 0.024 at most in a Display P3 picture against
        // 0.041, and nothing else is worse for it but ProPhoto's numbers that are no color. The lab's
        // check 12 has the figures for each color space.)
        if (taken) {
            float much = max(max(K < 1.0 ? 1.0 - K : (K - 1.0) / 1.5, abs(stops)), abs(H) / 12.0);
            result += (1.0 - smoothstep(0.0, 0.1, much)) * (px.rgb - rgb);
        }
        return premultiply(float4(result, px.a));
    }

    // What's brighter than white, through a filter that knows black to white only. Core Image's tone curve cuts
    // everything above white to white, and its highlight filter, asked to darken highlights, makes what's above
    // white brighter the further above it is: an HDR photo lost its bright parts to Brightness, and had them
    // blown up by Highlights turned down. So such a filter is given each pixel no brighter than white
    // (`overWhiteLowered`: a pixel whose strongest part, in the picture's own primaries, is above 1 is scaled
    // down until that part is 1, its color as it was), and its result is scaled back up (`overWhiteRaised`).
    // A pixel at or under white passes through both as it is.
    //
    // g0…g2: rows of the matrix from the working space to the picture's own color space in linear light (so a
    //        strong color of a wide-gamut picture, which has a part above 1 in the working space, isn't taken
    //        as brighter than white).
    static inline float overWhite(float3 rgb, float3 g0, float3 g1, float3 g2) {
        return max(1.0, max(dot(rgb, g0), max(dot(rgb, g1), dot(rgb, g2))));
    }

    // What a pixel `over` times white is divided by for the filter. That alone leaves its strongest part at 1
    // in the picture's primaries, which for a strong color of a wide-gamut picture is still above 1 in the
    // working space, where the tone curve would cut it: so further above white it is brought down until that
    // is 1 too. (Not at white itself: there, and under it, such a color goes to the filter as it always did,
    // and an ordinary picture renders as before. The step between is eased over a quarter of white.)
    static inline float lowering(float3 rgb, float over) {
        float working = max(rgb.r, max(rgb.g, rgb.b));
        return mix(over, max(over, working), smoothstep(1.0, 1.25, over));
    }

    float4 overWhiteLowered(sample_t s, float3 g0, float3 g1, float3 g2) {
        float4 px = unpremultiply(s);
        float over = overWhite(px.rgb, g0, g1, g2);
        if (over <= 1.0) { return s; }
        return premultiply(float4(px.rgb / lowering(px.rgb, over), px.a));
    }

    // filtered: what the filter made of the lowered picture; original: the picture before it was lowered.
    // keep:     how much of what was above white stays above it: 1 puts a pixel back as many times brighter
    //           as it was lowered, less brings what's above white down toward white (Highlights turned down).
    float4 overWhiteRaised(sample_t filtered, sample_t original, float3 g0, float3 g1, float3 g2, float keep) {
        float4 px = unpremultiply(original);
        float over = overWhite(px.rgb, g0, g1, g2);
        if (over <= 1.0) { return filtered; }
        float4 out = unpremultiply(filtered);
        return premultiply(float4(out.rgb * (lowering(px.rgb, over) * (1.0 + keep * (over - 1.0)) / over), out.a));
    }

    // An HDR picture's colors kept under its own headroom (`ceiling` times white, in the picture's primaries):
    // what its file holds. Light changes can take a highlight past it; the file would cut it off there when
    // it's saved, so what's shown is cut off there too, each part on its own, as white is in any picture.
    float4 keptUnder(sample_t s, float3 g0, float3 g1, float3 g2, float ceiling) {
        float4 px = unpremultiply(s);
        float3 own = float3(dot(px.rgb, g0), dot(px.rgb, g1), dot(px.rgb, g2));
        if (max(own.x, max(own.y, own.z)) <= ceiling) { return s; }
        own = min(own, float3(ceiling));
        // (Back through the inverse of that matrix: its columns are the cross products of its rows.)
        float3 c0 = cross(g1, g2);
        float3 rgb = (c0 * own.x + cross(g2, g0) * own.y + cross(g0, g1) * own.z) / dot(g0, c0);
        return premultiply(float4(rgb, px.a));
    }

    // An HDR picture folded into an ordinary one, and unfolded again (see `HighlightFold`): for the tools that
    // work on eight bits a color, and for the image model, which knows black to white only. A pixel whose
    // strongest part (in Display P3, where the folded picture is kept) is over `knee` is scaled, its color as it
    // was, so that part runs up a logarithmic shoulder that reaches 1 at the picture's headroom:
    //     folded = knee + (1 - knee) * log(1 + a * (part - knee)) / l,   l = log(1 + a * (headroom - knee)),
    // with `a` such that the shoulder leaves the knee at the slope the picture has under it. Because the whole
    // color is scaled by one number, eight bits hold its hue and saturation as finely above white as below it;
    // only how bright it is gets coarser there (a step is 4% of it at the top for a headroom of 3 and 7% for 8, against 1%).
    //
    // g0…g2: rows of the matrix from the working space to Display P3 in linear light.
    float4 highlightsFolded(sample_t s, float3 g0, float3 g1, float3 g2, float knee, float a, float l) {
        float4 px = unpremultiply(s);
        float part = max(dot(px.rgb, g0), max(dot(px.rgb, g1), dot(px.rgb, g2)));
        if (part <= knee) { return s; }
        float folded = min(1.0, knee + (1.0 - knee) * log(1.0 + a * (part - knee)) / l);
        return premultiply(float4(px.rgb * (folded / part), px.a));
    }

    float4 highlightsUnfolded(sample_t s, float3 g0, float3 g1, float3 g2, float knee, float a, float l) {
        float4 px = unpremultiply(s);
        float part = max(dot(px.rgb, g0), max(dot(px.rgb, g1), dot(px.rgb, g2)));
        if (part <= knee) { return s; }
        float unfolded = knee + (exp((min(part, 1.0) - knee) * l / (1.0 - knee)) - 1.0) / a;
        return premultiply(float4(px.rgb * (unfolded / part), px.a));
    }

    // Noise Reduction's finer grain (see `EditRenderer.denoised`). `fine` is the picture and `before` a smaller
    // copy of it made this size again: what's between them is the detail only this size shows, grain included.
    // How strong that detail is at a pixel, against `grain` (what noise alone would make it), squared.
    float4 bandEnergy(sample_t fine, sample_t before, float grain) {
        float3 d = fine.rgb - before.rgb;
        float e = dot(d, d) / (3.0 * grain * grain);
        return float4(e, e, e, 1.0);
    }

    // The picture with that detail kept where it's stronger around a pixel than noise would make it (`around`:
    // the above, averaged over the pixel's neighbors) and taken out where it isn't, over `after`: the smaller
    // copy with its own noise reduced, made this size again.
    float4 bandsShrunk(sample_t fine, sample_t after, sample_t before, sample_t around) {
        // (Where the picture is clear there's nothing to reduce, and the smaller copies' soft edges mustn't leave color there.)
        if (fine.a <= 0.0) { return float4(0.0); }
        float keep = clamp(1.0 - 1.0 / max(around.r, 1e-4), 0.0, 1.0);
        return float4(after.rgb + (fine.rgb - before.rgb) * keep, fine.a);
    }

}}
