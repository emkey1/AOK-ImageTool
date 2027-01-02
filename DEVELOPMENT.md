# Developing AOK-ImageTool

The [README](README.md) is for people using the app, and the built-in Guide (Help ▸ AOK-ImageTool Guide, source
[ImageViewer/Help/guide.html](ImageViewer/Help/guide.html)) describes every feature. This is the developer's view.

## Building

Requires Xcode 27. Open `ImageViewer.xcodeproj` and press ⌘R, or:

```sh
xcodebuild -project ImageViewer.xcodeproj -scheme AOK-ImageTool -configuration Release -derivedDataPath build build
open build/Build/Products/Release/AOK-ImageTool.app
```

The app runs on macOS 15 and later; newer APIs are availability-gated and their frameworks weak-linked. Image
Playground and the Foundation Models features need a Mac with Apple Intelligence turned on; Generate, Colorize, Fix
Blur and Erase need their models (below).

The release is a universal build (Apple silicon and Intel), and the README and Guide say the app runs on both. The
image models are Apple silicon only: `GenerativeModel.isSupported` is `#if arch(arm64)`, and everything that needs a
model checks it, to leave the feature out or say what it needs (Settings shows “Needs a Mac with Apple silicon”). AI
upscaling asks VideoToolbox (`SuperResolution.isSupported`) and is hidden where that says no.

There's no Intel Mac to test on, so the Intel half is checked under Rosetta, in the macOS 15 VM (first with 1.4.0).
An Intel-only Debug build (add `ARCHS=x86_64 ONLY_ACTIVE_ARCH=NO` to the build line; Debug otherwise builds only the
Mac's own architecture) passes the self-test there, check for check as the Apple silicon build run without models
does (`AOK_MODELS_DIR` pointing at an empty folder; 391 checks with 1.8.1), and `open --arch x86_64 -a
AOK-ImageTool.app` runs a release as Intel code to look at. That exercises the Intel code and the “needs Apple silicon” paths; it says nothing about Intel
graphics or how fast a real Intel Mac is.

Swift 5 language mode, with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`: types are main-actor unless marked
`nonisolated`, as the background imaging and model code is.

## Project layout

```
ImageViewer/
  App/           App entry, menus & commands
  Model/         ViewerModel (folder, navigation, display), edits, file ops, keyboard; FolderScanner.swift (reading a
                 folder, and FolderWatcher: FSEvents on it, so pictures other apps add, remove or finish writing show
                 up, in subfolders too; only changes to listed pictures and folders have it read again);
                 ObjectSelection.swift (Select Object's selection: clicks, brush strokes, steps, how it's shown)
  Imaging/       Decoding, prefetch cache, thumbnails, Core Image edit renderer, writer, metadata, animations;
                 Tilt.swift (Crop's Vertical and Horizontal: the camera-rotation homography and what it keeps),
                 Perspective.swift (Crop's Corners and Straighten Document: the true shape, corners on the turned picture),
                 ImageModel.swift (the shared runner for the picture-in, picture-out Core ML models),
                 Sharpen.swift (Fix Blur: Restormer in tiles, GFPGAN on aligned faces)
    Fill/        Extend: content-aware fill (C engine, ContentAwareFill.c), generative fill
                 (StableDiffusion.swift: Core ML inpainting; GenerativeExtend.swift: windows, cache, model install);
                 Removal.swift (Remove and Change Objects: LaMa, Match Photo, Generate, recolor; patches in
                 RemovalStore, and Clone & Heal); Change.swift (reading Change Objects' instructions); Recolor.c; Heal.c;
                 Shadow.c (Remove Shadows: finding a shadow and what lifting it takes); Reflections.swift (Remove
                 Reflections: DSIT on the painted glass, what it took off subtracted at full size); Colorize.swift
    Stitch/      Stitch Pictures: Stitch.c (corners, matching, RANSAC homography, the two-band renderer),
                 Stitch.swift (how the pictures lie on each other, leveling, the view), StitchFill.swift (crop, fills),
                 StitchDetail.c (the pictures' fine texture for what's filled in)
  Canvas/        AppKit zoom/pan canvas (CALayer-backed, HDR), Live Text overlay
  Intelligence/  Vision services, Foundation Models describer/chat, folder index & search; SmartCrop.swift (what
                 Smart Crop keeps of a picture, and the crop)
  Views/         SwiftUI: window, toolbar, browser (grid/filmstrip/sidebar), inspector, tools, sheets
  Support/       Preferences, model downloads, updater, migration, Photos (PhotosLibrary: Open from Photos via
                 PhotoKit, Live Photos; PhotosCatalog: the library as a folder; PhotosRoundTrip: Edit With), debug self-test and screenshot scenes
  Help/          The Guide (guide.html + light/dark screenshots), shown by GuideWindowController
  AppIcon.icon   App icon (Icon Composer layers, in Foray's style)
scripts/
  make-icon.swift                Redraws AppIcon.icon: swift scripts/make-icon.swift [preview.png]
  convert-inpainting-model.sh    Builds the generative fill model from the official weights
  convert-colorize-model.sh      Builds the colorizing model (DDColor) from its official weights
  convert-removal-model.sh       Builds the object removal model (Big LaMa) from its weights
  convert-sharpen-models.sh      Builds Fix Blur's models (Restormer's two, GFPGAN) from their official weights
  make-test-images.swift         Makes the synthetic files in TestImages/
  shadow-lab.c                   Remove Shadows' engine on its own, with tracing (see its top)
  color-mix-lab.swift            The Adjust panel's color kernel on its own: checks, charts, a photo before and after
  heal-lab.swift                 Clone & Heal's blend on its own, on made pictures and on the app's own inputs
  smart-crop-lab.swift           Smart Crop's rule on a folder of photos, with what it kept drawn in
  archive.sh                     Archives and sends the app to be notarized
  make-dmg.sh, dmg-layout.swift  The installer (after AOK-Foray's)
TestImages/      Generated demo photos and format samples, for the self-test
```

The project uses Xcode's synchronized folder, so new files under `ImageViewer/` are picked up automatically.

**Why the fill engine is in C:** Swift's unoptimized Debug code runs tight pixel loops roughly 1,000× slower than Release, which would make Extend unusable when running from Xcode. C files are compiled with `-O3` in every configuration (`GCC_OPTIMIZATION_LEVEL = 3`; Swift stays debuggable). The engine is coarse-to-fine patch synthesis that copies real pixels, so fills stay sharp. It's followed by a gradient-domain (Poisson) blend, so skies and other smooth gradients join without seams. It avoids copying the main subject (found by Vision), except near the edges being extended.

## Models

The optional models aren't in the repository or the app. The app downloads them from this repository's
[`models-1`](https://github.com/emkey1/AOK-ImageTool/releases/tag/models-1) and
[`models-2`](https://github.com/emkey1/AOK-ImageTool/releases/tag/models-2) releases (prereleases, so the updater
never takes one for a new version of the app; each archive names its release in `ModelDownloads.swift`):

| Archive | Contents | License |
| --- | --- | --- |
| `AOK-SD15-Inpainting-Unet.zip`, `AOK-SD15-Inpainting-Other.zip` | Stable Diffusion 1.5 Inpainting for Core ML: the UNet; the text encoder, VAE encoder and decoder, tokenizer files | CreativeML Open RAIL-M (LICENSE.txt and NOTICE.txt inside) |
| `AOK-DDColor.zip` | DDColor large for Core ML | Apache 2.0 (LICENSE.txt and NOTICE.txt inside) |
| `AOK-LaMa.zip` | Big LaMa for Core ML (full precision, 800 × 800) | Apache 2.0 (LICENSE.txt and NOTICE.txt inside) |
| `AOK-Restormer.zip` | Restormer's motion and defocus deblurring for Core ML (half precision, 384 × 384 tiles) | MIT (LICENSE.txt and NOTICE.txt inside) |
| `AOK-GFPGAN.zip` | GFPGAN v1.4 for Core ML (full precision, 512 × 512 aligned faces) | Apache 2.0 with listed exceptions (LICENSE.txt and NOTICE.txt inside) |
| `AOK-DSIT.zip` (`models-2`) | DSIT from XReflection for Core ML (half precision, 768 × 768) | Apache 2.0 by XReflection's README (LICENSE.txt and NOTICE.txt inside) |

Each archive's size and SHA-256 are in `Support/ModelDownloads.swift`; a download that doesn't match isn't installed.
Splitting Stable Diffusion in two keeps each file under GitHub's 2 GB limit per release asset.

To rebuild them from the official weights:

```sh
scripts/convert-inpainting-model.sh ~/Downloads/sd-inpainting --install
scripts/convert-colorize-model.sh ~/Downloads/ddcolor --install
scripts/convert-removal-model.sh ~/Downloads/lama --install
scripts/convert-sharpen-models.sh ~/Downloads/sharpen --install
scripts/convert-reflection-model.sh ~/Downloads/reflections --install
```

Each script uses a throwaway Python environment inside the folder you name and pinned versions of the converters
(Apple's [ml-stable-diffusion](https://github.com/apple/ml-stable-diffusion), [DDColor](https://github.com/piddnad/DDColor)).
`--install` puts the result in `~/Library/Application Support/com.oneopa.AOK-ImageTool/Models`; without it, use
**Settings ▸ Editing ▸ More ▸ Install from Folder…**. To publish new archives, zip the installed folders (with the
model's LICENSE.txt and a NOTICE.txt), upload them to a new `models-N` prerelease, and update the URL, sizes and
checksums in `ModelDownloads.swift`.

**Corrected programs.** Half precision can't hold some of the normalization arithmetic: squares over 256 overflow in the
Stable Diffusion VAEs' group norms, and Restormer's attention sums 147,456 of them. What that does depends on how Core ML
runs the program. macOS 15's CPU really computes it, so the VAEs give flat gray and generated pictures come out as a blur;
any Mac's CPU gets Restormer's colors wrong. The app therefore carries corrected programs (`Support/ModelFixes/`, made by
`scripts/fix-model-programs.py`) that do that arithmetic at full precision, with the same weights, and `Support/ModelFix.swift`
puts each in place of the `model.mil` it was made for just before the model loads, so nothing has to be downloaded again.
A new conversion has a different program, which is left alone: run the script on it and update the checksums in `ModelFix.swift`.

## How a generated fill is made

The code is in `Imaging/Fill/`.

1. **Working size.** The canvas is worked on at the model's size (short side 512 px), in overlapping 512 × 512 windows along the long side. The window with the most of the photo in it goes first, and each later window builds on what's already there.
2. **Rough start and prompt.** Each window starts from a content-aware fill instead of pure noise. This keeps the model continuing the photo instead of starting a new picture beside it. The fill isn't blurred: blurred (as it was until December 2026), the model sometimes kept the blur and painted a soft, out-of-focus panel beside a sharp photo (a lawn, 4 seeds of 12); Stitch's Fill and Remove Objects' Generate still blur theirs (`GenerativeExtend.roughBlur`), not measured. `-extendTest <image> <out folder> <x> <y> <width> <height> generate [seed]` replays an Extend headlessly (normalized crop, as `EditState.crop`); `DRAFT=1` writes the first pass alone, as the crop tool previews it, and `PROMPT=` stands for words typed in the sheet. Unless the user types something, the prompt is Apple Intelligence's description of the photo's setting (`ImageDescriber.describeSetting`, cached per photo), which leaves out the people and the subject, so the model continues the place without painting a second subject.
3. **Our own inference loop** (`StableDiffusion.swift`). It covers the CLIP tokenizer, the 9-channel inpainting UNet with classifier-free guidance, and a DPM-Solver++ scheduler (20 steps). Apple's Swift package doesn't do inpainting.
4. **No second pass** (since 2026-12-21). The final fill (after Done) is the first pass, enlarged (step 7). Until then, a second pass redrew the new area at up to twice the working size, plus a band just inside the photo's edges (4% of its short side). It worked image-to-image from the first pass (strength 0.3), and the photo was cross-faded into it across the band. This went wrong in three ways. On a sunlit lawn (the user's photo, extended right) it painted mown-looking stripes the first pass didn't have. It redrew the light as well as the detail: across 8 seeds, the new area stepped up or down from the photo's edge by up to 21 levels of 255; without the second pass the step was at most 5. On a city sky it left bands where its windows met. The cross-fade also softened the photo's own edge (its grain fell from 21 to 17 there). Three alternatives were tried and dropped. The second pass at 4× kept the first pass's blur. Keeping only its fine detail over the first pass's tones ghosted on foliage, where the two passes disagree about what's where. The first pass alone at its own size, with the texture step bringing all the detail, made a collage on foliage at 7–8× (the step pasted bits of leaves about); at 2–3× it's fine, so the fill stays at 2048. Measured, old against new, on the lawn's 8 seeds and 7 other photos (a crocodile and a bird in foliage, a cactus, a sunset, a shore, a harbor, a portrait): the stripes and steps are gone, the city sky is clean, the rest look alike, and Done takes seconds instead of about half a minute. Lab: `DRAFT=1` with `-extendTest` writes the first pass at the working size.
5. **Seamless edges.** Each window meets what's known through `iv_drift_blend` in C, and the final fill through a membrane (Laplace) seam blend, `iv_seam_blend`, so the new content meets the original without a color cast. Until 2026-12-27 the windows used the membrane too, and new areas could come out pale or dark: the model's mask reaches 4 pixels into the photo, so at the seam it paints again, and a trunk it put a few pixels over read there as a color cast that the membrane spread over everything new. Measured on Red Fox extended to 16:9 (6 seeds), the membrane added 17 to 53 levels of 255 to the new left side, where the model's colors were really 1 to 3 off (measured well inside the photo, where it only copies it). `iv_drift_blend` takes the two apart: that drift, averaged in 16-pixel squares over the 64 pixels past the first 12, is added to everything new, and what's still off at the seam fades out over about 6 pixels (3 to 12 tried; longer brings the glow back). The 12: the mask reaches 4 pixels in and then takes whole squares of 8, so the model paints 4 to 11 pixels of the photo again, by where its edge falls on them, and decoding smears one more. (8 at first; the review before 1.17.1 found that a worst case, a high-contrast rim that all came out as something else, still shifted everything by up to 20 levels at three alignments in eight. On 53 windows of the photos here 8 and 12 come out alike, within 3 levels.) Where little of what's known is that far in (a subject a few dozen pixels across), the drift counts for less, down to nothing: it's never measured nearer. On 9 other photos (2 or 3 seeds each) the mean shift added went from 2.8 levels to 1.3, a cyan patch of sky (Harbor Village) and a pink smear in a cloud went, and the lawn and a sunset, where the drift is real, join as smoothly as before. New Background, Change Objects, Stitch's Generate and New Image paint through the same windows: a dark shadow and a glow round the fox on a new background went, the others look alike or better. The `extendtexture` self-test group checks it on a made window (off by 3 levels; the membrane, 122) and round subjects 17 to 61 pixels across; `scripts/fill-blend-asan.sh` runs it under the sanitizers; `STAGES=<folder>` with `-extendTest` writes each window as the model made it. The photo's outermost pixel, resampled with what's past it, is a little darker than what's inside it. It's taken as new (`band` 1, and `ExtendFill.feather` that wide); otherwise, enlarged, it makes a dark line along the photo.
6. **Scanned prints.** A white or black margin on at least three sides, with the picture's straight edge inside it (`PhotoBorder`), means a print. Extend works from the picture inside, and the photo is drawn over the fill only there (`ExtendFill.content`), so the border is replaced too. Otherwise the model treats the print as an object and paints a scene around it.
7. **Final size.** The result is enlarged to the final canvas, with Apple's super resolution where it's available. The fill is made at 2048 px on its long side; enlarged to a detailed 24 or 48 MP photo's size, the new area came out smooth and smeared beside it (a lawn, the user's report of 2026-12-20). So Generate's finished fill (not Match Photo's) is then given the photo's fine texture at the photo's own size (`ExtendRenderer.textured`, up to 40 MP), by Stitch's texture step (`StitchDetail.c`, see Stitch): each place in the new area takes the fine detail of the place in the photo whose shape it most resembles, over the enlarged fill. It runs in `texture` mode 2, where every pixel keeps the fill and its texture, the photo's own included, since Extend fades the photo in itself; the photo's two outermost pixels, a little unlike what's inside where it was resampled, aren't taken as texture (taken, they drew a line along its edge). It adds a few seconds and is skipped when the photo is no more than a quarter larger than the fill. On Match Photo it made the copied texture murky, and a larger Match canvas leaves a darker band at the edge (its Poisson blend doesn't settle), so Match stays at 2048. Measured: the lawn's new strip has grass where it had a grid of smears; on four other photos (a cactus under cloud and a ship, both HDR, and a city sky) nothing else changed, and on a 12 MP selfie the step is skipped. The renderer draws the stored fill at its own size (`backdropPicture(_:whole:)`); read as a 4096 px thumbnail, as other backdrops are, a 6,000 px fill lost a tenth of its fine contrast on the lawn. The `extendtexture` self-test group checks a made photo of fine grain (the new area gets it; no line at the photo's edge, which fails in mode 1), and a 5,000 px fill of one-pixel stripes rendered whole (fails read as a thumbnail). For the lab, `CANVAS=` sets the fill's size and `TEXTURE=0` leaves the step out.
8. **Sample area** (`EditState.extendSample`, normalized like `crop`, inside the photo; the user asked to "sample an area and say fill the extended area with this", 2026-12-20). The Crop tool's Sample Area button puts a dashed rectangle (`SampleOverlay`) next to the edge extended furthest. Match Photo and Generate's rough start pass the content-aware engine everything outside it as `avoid` (`ExtendRenderer.avoidance`, in place of the subject mask), so they copy only from it; the engine falls back to the whole photo if that leaves nothing to copy. The texture step takes texture only from it (`iv_detail_make_from`'s `sources`). And with nothing typed, the setting Generate's prompt is made of describes the sample, cropped from a 2048 px render, instead of the whole photo. Measured on the lawn: a dark sample beside a sunlit edge darkened what Generate painted by only 3 levels of 255, whether the first pass's strength was 0.9, 0.75 or 0.6, because the rough start is mostly redrawn and its colors are first blended into the photo's edge. So the strength stays 0.9, and the words are Generate's real lever. On Harbor Village extended down, a water sample made Match fill with water, not smeared railing. Generate went to water too, but without a sample it mostly did as well, so it follows a sample less strictly. The sample is part of `ownParts`, and so of the cache key; it turns and flips with the crop, and goes when nothing's extended. Checked by the `extendtexture` group: a made photo grainy on its left half and smooth on its right; both checks fail with the sample ignored. Lab: `SAMPLE="x y w h"` with `-extendTest`, and `-debugExtend -debugSample` to look at the tool. `scripts/stitch-detail-asan.sh` runs the search with a `sources` mask too.

It runs on the GPU. On an M5 Mac, the preview of a 16:9 extension takes about 15–25 s and the final fill a few seconds more, and the first use after installing compiles the model for a few seconds more. The crop tool's preview and the final fill share one generation, so Done doesn't make it again. The loaded model (about 2.5 GB of memory) is released after a few idle minutes.

## How Remove Objects and Fix Blur work

**Remove Objects** (`Imaging/Fill/Removal.swift`, `Views/Editing/RemoveObjectsEditor.swift`). A mark (a brush stroke, a
circled area, or an object Vision finds under a click) is mapped back through the image's turns and flips onto the
decoded pixels, grown a little, and the area around it (at least 800 px, square where it can be) is filled: by LaMa at
800 × 800 with the rest of its square mirrored, by the C engine, or by Stable Diffusion painting a description. Only
what changed is kept, as a PNG patch with a soft edge (`RemovalStore`, an `EditState.removals` entry with its rect),
drawn first in the pipeline, so later crops, turns, Extend and adjustments keep it.

A clicked object's mask is grown a long way (`ObjectRemover.objectGrow`: 2% of the object's size, its length
but at most five times its thickness, plus 0.3% of the photo's: about 30 px on a 12 MP photo), because Vision's outlines are tight and soft and leave a rim and shadow. Grown
that far it also took the edge of whatever the object was behind: a person walking behind a sign had the sign's corner
and logo smeared (2026-12-09, the user's report). So for a click (`keepAround`), `iv_removal_band`
(`RemovalBand.c`) puts back the pixels of the grown band that look like what's beyond it (within 12 of 255 of a pixel
just past the band) and are clearly not the object's color (48 further from every object pixel nearby), less 2 px
where they meet what's filled (an object's blurred edge kept as a faint line otherwise), plus anything left to fill
that's cut off from the object by what's kept (lettering on the sign the object's color). The first eighth of the
grow is always filled. The fill itself still covers all of the grown area, as if the object weren't there: with the
sign's straight edge left beside a tall hole, LaMa carried it on through the hole as a post. What's filled within half
the grow is covered fully, since a fade next to what's kept let the object show through. Measured: the self-test's
figure behind a sign (the sign changed by 0 against 135 and 190 before; it fails with the island step off, and its
missed blurred edge, beside a post of nearly its gray, stays without the 48 rule); on the user's photo the sign is
intact; on a street of people, a man beside the removed woman kept his jeans and bag, which the grow used to eat.
Limits: an occluder the object's color (a dark sign behind a dark coat) is still filled over, and a part of the object
Vision missed that's unlike the rest of it and continues past the band (a sandwich board's thin white frame) is kept,
as it was half-kept before. Painted and circled marks are filled whole, but for people they only run onto (below).

That still filled the sign's lower right corner: there it sat between the person's two legs and coat, so nothing beyond
the band was near enough to match, and the corner was shaded darker than the sign's clean white (the user's second
report, the same day). The answer was the user's: the sign is an object, so find it the way a click finds one and leave
it alone. On macOS 27, `ObjectRemover.objectsInFront` asks Vision's click segmentation about up to 8 points spread round
the object, about 0.6 of the grow outside its outline (skipping points inside a mask already returned), and keeps a
mask that touches the object, takes up at least 3% of the object's box, while its own box holds under 10% of the
object, and lies under 60% inside the object's box; it mustn't overlap the object (10%), surround it, or cover 40% of
the picture. Each rule was measured against a wrong answer: the person's hand, which Vision returned as an object of
its own (it overlaps the mask); a shop front behind a walker's head (its box held half the walker); a cycle lane and a
pay machine at the person's side (they only meet its edge); the jacket seen between a pink bag's straps when the bag
was clicked (it lies inside the bag's box). Vision's subject masks can't tell them apart: they put the sign in the
person's subject. What's found is left out of the fill altogether (LaMa then continues the road up to the sign's edge;
filled too and put back, it carried the sign on past its edge as a pale column) and out of the fade. It costs about a
second a click. Measured on the user's photo, read as SDR and as HDR: of the 207,623 pixels Vision is sure are the sign
(over 200 of 255), none changed (the committed band rules changed 3,377 and 11,576); about 1,250 more along its edge,
where Vision's mask is soft and the pixel is part coat, are filled (what's found counts where its mask, rendered as gray
by Core Image, is over half and over the object's). Nothing is found for three removals on a street of people or for
two others in the user's photo, so those are as before. The self-test's sign, shaded toward a corner between the figure's legs with a mark in it, is found
and unchanged (0), while the color rules alone change that mark by 164; with what's found neither left out of the fill
nor kept from showing it, the check fails. Limits: what's found must be an object Vision can outline from a point
beside it; a small thing in front of the object and inside its outline's box (a cup held up) isn't taken as in front;
below the sign, where the leg was, LaMa's guess at the road has a darker sliver (hiding the sign's rim from LaMa turned
it into a pale smear instead). On macOS 15 the color rules alone apply.

*A railing behind someone* (the user's report, 2026-12-27: Erase on a railing across a whole photo mangled the arm of
the woman standing in front of it). Four things were wrong, and each has a check seen failing without its rule:

- **The grow** went by length: 110 px each way for a rail about 45 px thick. It goes by thickness too now (27 px).
- **Nobody was found in front of it.** Points spread round a long object missed her, and the rules for boxes suit
  compact things. `ObjectRemover.hidingParts` goes by what's hidden instead. Vision's people masks
  (`VisionServices.peopleMasks`, 512 px, one cut through a hand) say who's there and where to ask; click segmentation,
  asked up to 4 times about each person near the object (a bag is often apart), draws the outline. Then up to 6 points
  along what's left of its surroundings, when the object is in pieces, for anything else that cuts it in two. What's
  found counts when an eighth or more of it near the object is between parts of the object (`amid`: a sign in front of
  someone 37%, the wall behind someone 0, the ground round a post 0.5%), and not when the object runs across it. Someone
  beside it loses what's within half the grow, in case they're behind: a line of a sign's edge left on someone behind
  it, LaMa carried on as a pane of glass. Dark lettering on a bag, which the outlines leave out, is closed over
  (0.3% of the photo) where what's round it is surely them; closed anywhere, it kept a bit of the rail beside her arm.
- **The far post stayed in patches**: Vision is little more than half sure of it. What it's more sure of than not now
  counts where that's thick (0.6% of the photo); where it's a thin line it's the border of a sign someone stood behind.
- **The fill was a smear**: the whole width, 4,700 px, made six times smaller for LaMa. A mark that's thin beside its
  area is filled in overlapping pieces (`eraseInPieces`, at least 1,000 px and 3.5 times the mark's thickness), the one
  with the least to fill first, each continuing the ones before. It takes about three times as long (14 s against 5).

The brush leaves people alone too (`besidePeople`), who are mostly outside the paint and under a fifth of it. If the
paint goes on past them on both sides and what's under it is unlike the rest of them beside it, or Vision's outline of
them leaves it out, what's painted is in front of them, and goes. Generate, which puts something new where it's painted,
fills all of it. A stroke's mark keeps both (`painted`, and `mask` without the people), so Try Again with another Fill
takes the right one (`ObjectRemover.filled`).

Measured on the user's photo: of 354,246 pixels surely her, 26,101 changed by more than 8 of 255 in 1.17.1; none now, by
three clicks on the railing and a stroke (the most is 1). On the sign photo and a street, seven clicks as before or better.
Limits: black railing against black trousers isn't told apart, by Vision or by a second click, and stays there, as do the
far post's cap and foot; a brush stroke over it took the people's feet too. A bag's strap that Vision takes for neither
the person nor the bag can come out ragged where it's painted over. `-extendTest -remove` with
`STROKE="x y x y … width"` (0 to 1, from the top left) replays a stroke.

*Pink, pale fills on HDR photos* (the user's report, the same day: a lighter "shadow" where the railing had been). The
area was given to LaMa as 8 bits in the photo's own PQ space. `remove` now takes an HDR photo folded (`HighlightFold`, as
Extend does), and the patch says so (`Removal.headroom`) and is unfolded where it's drawn. On that photo the colored
grain in the fill went from 4 times the road's to twice, about what the model gives the same photo opened as an ordinary
one. `hdrRemovalChecks` fails without the fold, without the unfolding, and when it's unfolded in standard range too. Old
patches have no `headroom` and are drawn as before. Clone & Heal, Remove Shadows and Remove Reflections still make theirs
in PQ (recoloring makes sRGB). Tried and left out, measured on 24 photos with a part hidden and filled (so the answer is known):
pulling the fill's average color toward the photo's beside it, or keeping it within their range, made the color worse on
more photos than it made better; toning down the fill's colored grain changed next to nothing. The model isn't off in
any one direction. Limit: a brush stroke along narrow shadows on cobbles still comes back smoother and grayer than the stones.

A patch is put together with straight alpha (`ObjectRemover.patch`: its color in 8 bits, and how much of it shows
beside it), never faded out by Core Image into 8 premultiplied bits. Premultiplied, a color has one or two levels left
where the patch has all but faded out, and an HDR photo's patch is in its PQ color space, where the step from one
level to the next is then from black to the brightest there is: every soft edge came back with a thin bright line
around it (the self-test paints an HDR picture with itself and checks nothing changes).

**Change Objects** is the same editor in `.change` mode, making the same patches. A click's object mask (Vision) or a
stroke is narrowed to the pixels near the clicked color (`ObjectRemover.selectByColor`, `iv_select_color` in
`Recolor.c`), on the picture as shown. The distance is in L\*a\*b\*: hue difference (scaled by chroma, as in CIE94)
and saturation (C\*/L\*, which shading hardly changes, and which keeps grays such as hair out of a colored shirt) count
most, lightness little; a contrast curve then makes clear matches fully in, since a soft selection leaves some old color.
The selection's masks are made with no color space (Core Image would otherwise linearize them as gray levels). The
instruction is read by `ChangeRequest.parse` (`Imaging/Fill/Change.swift`): ending on a known color name with no
pattern or material word next to it, it's a color, recolored by `iv_recolor`: the area's mean L\* moved to the
target's, each pixel keeping its offset (narrowed toward black or white, so dark targets don't crush shadows), with
the target's a\*b\* faded toward the ends. Outside the selection but in the object it was found in (`reach`, the whole
person clicked), and a few pixels past its edge, a pixel changes by how much it is the selection's color (its a\*b\*
projected onto the area's mean), so the old color showing between strands of hair, or blended into the edge, changes
too, while skin, hair and gray ground don't. Anything else goes to Stable Diffusion with `keepShape`: img2img at
strength 0.8 from the selection itself, recolored first to the first color the description names
(`ChangeRequest.tint`), since the model keeps the colors it starts from. Apple Intelligence was tried for reading
instructions and dropped: it got colors wrong ("teal-ish green" → blue) and called plaid shirts plain red. A change's
`Removal.opacity` is its strength.

**New Image from Description** (`GenerativeImage.picture` and `.finished`, `NewImageSheet` in `Views/Sheets/GenerateSheets.swift`)
paints from nothing with the inpainting model: a canvas with nothing known, at 512 on its short side, painted in Extend's
overlapping windows (`GenerativeExtend.paint`, strength 1, 20 steps), so wide shapes stay one scene. The one kept is
drawn at twice the size and painted again lightly (Extend's refine settings); only that pass's fine detail is kept, over
the preview's own broad color and light (both blurred by 6 px, the difference added back), since each window of a light
repaint drifts a little in color and would show as a seam. Then super resolution takes it to 2048 px. The prompt is
"a high quality photo of …" unless the description names another kind of picture. `-extendTest -create
"<description>" <square|landscape|portrait|wide> <out-prefix> [seed]` (with `PREVIEWS=n` to time several) runs it.

**Auto Straighten** (`Imaging/Straighten/Straighten.c`, `VisionServices.straightenAngle`; Adjust's and Crop's Auto).
The first one took the longest line or two, and Vision's horizon: a pool's far edge or a tram beat the sea's horizon
behind it (the user's photo, 2026-12-27). Now each way the camera may have been held (turn and pitch) is tried against
all the straight pieces at once: uprights meet at the point straight down, level lines in two directions at right
angles meet on the horizon. A horizon has its own detector (a clean step, even on both sides, in brightness or in
yellow against blue), so it counts behind people and palms.
- `margin` is how far the best is ahead of the best answer more than 1.5° away; `surety(for:)` is what's asked of it,
  more for a bigger turn, as turning a good photo is worse than leaving one a little off.
- Measured on 169 iPhone photos whose maker note has the motion sensor's gravity (itself up to 2.5° off, so sea
  horizons were checked by eye): 124 answers, half within 0.46°, three quarters within 1.2°, 4 more than 3° off (a sign
  or a painting shot from one side, mostly). The old rule had 41. Turned 6° first: 105 answers, 3 of them over 3° off;
  the old rule had 24 or 25. The numbers in the C were set on half of the photos and held on the other half.
- The lens (`focal(of:edits:in:)`) matters for wide ones: an iPhone's 0.5× taken for its main camera can come out 10°
  wrong. Without metadata the main camera's is taken.
- The gravity reading itself isn't used: the hint made no real difference where there was an answer.
- The checks (`AOK_SELFTEST_ONLY=straighten`), the new ones each seen failing (on the old rule, without the color
  plane, without the lens, with the lens at the wrong scale, or with no margin asked): a horizon's tilt, a bird, a room, uprights leaning apart, streets
  in perspective, a very wide lens, a sunset with people in front, converging quays. Plain grain, which gives no
  lines at all, is checked too, but nothing was found that breaks it. `scripts/straighten-asan.sh` runs the C under the
  sanitizers.

**Vertical and Horizontal** (`Imaging/Tilt.swift`; `EditState.verticalTilt`, `horizontalTilt`) are the Crop tool's
perspective sliders, made to do what Photos' do. The picture, after its turns and flips, is shown as its camera would
have seen it turned by those angles: pixels become rays through a lens 28/43.27 of the picture's diagonal long (28 mm
on 35 mm film), the rays are turned, and they meet the plane again, which is one 3 × 3 homography. One axis at a time
that is exactly Core Image's `CIPerspectiveRotate` (same lens, and its pitch and yaw go to ±30° too; the self-test compares the tilted outline's size with the filter's), with
the angles the other way round, because that's how Photos' sliders go: a positive Vertical pushes the top back and a
positive Horizontal brings the right side forward. (Compared in Photos 10 on macOS 15: at +12° on either slider a
sign's lettering was within 2 to 5 pixels (of 1,374) of where `Tilt` puts it, and Photos keeps the same rectangle. The self-test
holds a few of those positions.) With both, the turn is a single one about an axis lying in the picture rather than pitch then yaw, so the two
sliders don't come in an order and a quarter turn or a flip carries the tilt along exactly (`EditState.rotate`,
`flip`). Straighten is part of the same matrix, so a tilted picture is resampled once. What's kept (`keptSize`) is the
largest upright rectangle of the picture's own shape, around where its middle lands, inside the tilted outline: it
moves smoothly with the sliders, where the largest rectangle anywhere would jump to one side at the first tenth of a
degree. `EditRenderer.tilted` draws it with `CIPerspectiveTransform` (the picture's edge drawn out two pixels first,
so nothing see-through is blended in where the kept rectangle touches the outline), and `untilted` goes back the same
way for marks, selections and backgrounds (`ShownGeometry.tilt`; `sourcePoint` uses the matrix itself). A picture
that isn't tilted is straightened by the old code, pixel for pixel as before, and `crop` is relative to what's kept
either way, so Extend, retouching and Live Photo frames need nothing of their own.

**The zoom between the viewer and the tools** (`Model/ViewZoom.swift`): the picture's width on screen in points (nil
for Fit), the point of it in the middle (0…1 from the top left; the canvas's document view runs y up) and its shape.
`ViewerModel.activeTool`'s didSet takes the canvas's (`CanvasController.viewZoom()`) as a tool with `hasCanvas` opens
and `apply`s the latest back as one closes, while still on the picture it opened on; the tools take it once their
picture and view size are in (`takeZoom`) and hand it on only when you zoom or move (`keepZoom`): held to a tool's range
(1 to 8× in Select Object) it would otherwise change the viewer's by being opened and cancelled. Not with Show Original on. Width in points, not a
zoom factor, so it's as large on screen in a view of another size; a picture of another shape (a new crop) isn't
zoomed. A copy shown in the picture's place (`copySaved`: a tool's Done, Upscale, Colorize…) gets `carriedZoom` for that file,
taken by the first display of it that isn't a placeholder and has its shape: the placeholder is the file's own pixels,
the whole picture where the copy keeps its crop or straightening as an edit (a straightened one has the same shape and
is smaller). Lock Zoom, when on, wins and drops it. The `zoom`
group checks the arithmetic, and the canvas side on two off-screen canvases of different sizes.

**Corners** (the Crop tool's `cornering`; `Views/Editing/CornersOverlay.swift`, `Imaging/Perspective.swift`) sets the
same `EditState.perspective` as Straighten Document (a `Quad` on the image's own pixels, normalized, y up, squared up
by `CIPerspectiveCorrection` before the turns). It's shown on `EditState.orientationOnly` (turns and flips only), so
the corners put on it are mapped back through `shownGeometry`'s affine and renamed as the image's own corners
(`EditRenderer.sourceQuad`, `shownCorners`): squared up and then turned, it reads as it was seen. `Quad.aspect` is the
true width over height (`trueAspect`, Zhang and He's whiteboard method: the corner rays' depths from where the
diagonals cross). The lens is `FocalLenIn35mmFilm`, only when the EXIF pixel size has the picture's shape (a crop
saved with the camera's metadata keeps its lens, but neither its diagonal nor its middle); without it, it's worked out
from the corners only when both pairs of sides clearly recede (slanted one way only it's 0/0 and a few pixels of
wobble swing it anywhere; the self-test holds noisy corners to no worse than as they look). The corrected picture is
scaled to it, keeping Core Image's pixel count; `CIPerspectiveCorrection`'s outermost pixels can be part transparent
even from an edge-extended input, so they're replaced by the next ones in. Everything that maps through the quad goes by the corrected
picture's corners, so the scaling needs nothing of its own there. A quad saved before has no aspect and renders as it
did. `-extendTest -corners <image> <out.png> <8 numbers> [plain] [find]` runs it; the `corners` group checks the
shape on made views (lens known and not), a card photographed at a slant (its shape, and its marked corners where
they belong), the corners' names under the twelve turns and flips, old quads, and crossed or tiny corners.

**Select Object** (`Views/Editing/ObjectSelectEditor.swift`, `Model/ObjectSelection.swift`) builds its selection on
the picture as it's shown (rendered up to 2048 pixels): one byte a pixel, in steps. A click asks Vision for what's
there: on macOS 27 all the clicks together (`VisionServices.objectMask`, iterative segmentation, each click refining
what the ones before found), earlier the foreground instance under the click (`instanceMask`), which is added, or with
⌥ taken away (`ObjectSelection.take`; on 27 a ⌥-click with nothing clicked yet, or a combined request that fails, is
worked out on its own and applied the same way). A stroke is drawn into the mask as painted (a loop also fills what it
encloses). Every step changes the selection as it then is: Vision's new result is applied as its difference from its
last one (`ObjectSelection.refine`), so what was painted in stays in, and what was painted out stays out wherever a
later result doesn't newly cover it (a whole instance added again, as on macOS 15, does), and the order of clicks and
strokes is the order they were made in. Each of the last 60 steps keeps the selection before it (and Vision's result,
both packed with LZ4: masks are mostly runs of black and white), for ⌘Z. `ObjectSelection.shown` draws the picture
with the selection on it: the rest gray and dark (Dimmed), the selection tinted, or the selection alone over the
view's checkerboard; the line around it follows where it's half selected, so it's as strong along fur as along a hard
edge, and is drawn again when the zoom has changed enough to make it too thick or thin. The selection is carried onto
the image's own pixels when it's used (`EditRenderer.sourceMask`) and back onto the picture as shown when the tool
opens on one there already is (`shownMask`): what's cut out (the picture is then shown without its cutout, to select
in), or the object Adjust Objects is adjusting (`ViewerModel.selectionEdit`, set by Edit Selection…; Done there gives
the object the new selection's file and keeps its adjustments, as one of Adjust Objects' steps when it has some; with
nothing changed, Done is Cancel). A selection that goes on from one it opened with keeps that one where the picture as
shown doesn't reach (`sourceMask`'s `outside`): touching up a cutout on a cropped picture mustn't cut away what's
beyond the crop. Clear starts over, without it (`ObjectSelection.startedOver`). A cut-out object's selection is kept
in Application Support's `Selections` too (`cutout-<id>.png`, up to 4096 pixels, `MaskStore.keepObjectMask`), so the
cutout outlasts a relaunch as the rest of a picture's pending edits do, and is pruned at launch with the other
selections nothing refers to (edits saved to Photos count: `PhotosLibrary.keepFiles`; and one of those whose cutout
file isn't on this Mac is opened as the picture it made, `EditState.referencedFilesExist`). The zoom and brush code
mirrors `RemoveObjectsEditor`'s (`ActiveTool.hasCanvas` routes ⌘Z, the zoom keys and [ ] to both).

**White balance** (`Imaging/WhiteBalance.swift`) is Warmth and Tint, applied by `CITemperatureAndTint` right after
Auto enhance. The filter is a 3 × 3 matrix in linear light, so both helpers search it rather than model it. The
eyedropper averages a small spot of the picture as white balance sees it (`EditRenderer.whiteBalanceInput`: turned,
straightened, tilted and auto-enhanced, uncropped; the click is mapped through the crop) and finds, coarse to fine, the
setting that makes it gray. On a face (Vision's face boxes) it aims for natural skin instead: in log red/green and
blue/green, typical skin is 0.70 from gray at −25° (the ColorChecker's light and dark skin, cheeks in real photos), and
skin within an ellipse around it (0.22 along, 0.17 across) is left alone; skin outside is brought inside it, further in
the further off it was (a cast is likelier than skin at the very edge of natural). Auto scores settings on a grid by how much of a 112 px copy they make nearly gray
(brighter pixels counting more), times a prior for changing less (σ 0.55 for Warmth, 0.35 for Tint), and gives up
when the best makes less than 3% gray. Starting from the photo's average color (gray world) was tried and dropped:
it took the color out of sunsets and autumn scenes. `-extendTest -whiteBalance <image>…` prints what Auto does to
each image as it is and with a warm or cool cast put in (`WB_OUT` saves before/after pictures).

**The eight colors** (`Imaging/ColorMix.swift`, `ColorMix.metal`; `EditState.colorMix`) change the picture's reds,
oranges, yellows, greens, aquas, blues, purples and magentas each on their own: saturation, brightness and hue, -1…1.
The work is a Core Image color kernel written in Metal, run after light and white balance and before Contrast,
Saturation and Vibrance (`EditRenderer.applyAdjustments`: `applyLight`, the kernel, `applyContrastAndColor`; why
there is under the fourth review below), on the whole picture: every pixel is worked out exactly (a lookup table
bands in skies), in the working space, so HDR and wide-gamut colors pass through. It's the app's one Metal file: the target's `MTL_COMPILER_FLAGS` and
`MTLLINKER_FLAGS` are `-fcikernel`, it builds into the app's `default.metallib`, and `ColorMix.kernel` loads it (a
missing kernel leaves pictures unchanged, and fails the self-test).

- *Which color a pixel is* is its hue in OKLab, where hue and chroma match what's seen whatever the brightness. The
  eight centers (25°, 62°, 103°, 140°, 192°, 253°, 300°, 335°; `ColorMix.Band.center`, and `centers` in the kernel:
  change them together) are where things of that name fall, not evenly spaced. Measured on sample colors: lips 22°;
  skin from 29° (rosy) through 45° (a color chart's light and dark skin) to 72° (tan), so skin is red and orange both
  and no one color is "the skin" (the first notes here said 58° to 75°, from golden sample tones: wrong); foliage 135°
  to 141°; the sea 226°; a clear sky 257° to 262°. A hue between two centers is partly each, by a smoothstep of how
  far along it is, so the eight add up to one everywhere, each has a level top, and a change fades into the next
  color with no edge. A color with no chroma to speak of is returned as it came.
- *The color the picture can hold* is what the kernel works on, and its first step makes it so. The stages before
  it don't clamp: Warmth and Tint (CITemperatureAndTint, in linear light) leave strong colors with a component
  below zero (a fifth of an even sample of 8-bit colors, at the two sliders' ends), and in a ProPhoto picture some
  of those numbers are no color at all (a cone response under zero). So a component below zero in the picture's
  own gamut is set to zero, as the screen and the saved file do with it; and a number that still is no color
  (ProPhoto's blue corner) is brought toward the gray of its greatest LMS until its least is a fiftieth of that,
  the nearest color there is. A picture kept in an extended-range space (extended sRGB or Display P3, as an EXR
  or a float TIFF may be: `CGColorSpaceUsesExtendedRange`) has real colors beyond its own primaries, so for it
  the floor is Rec. 2020's, which holds only colors there are. An HDR photo isn't of that kind: its space (PQ or
  HLG, named or not) holds nothing beyond its primaries, so it's kept inside them and under its headroom. Only
  what a slider reaches is changed by any of this: a pixel no slider reaches is handed back with the numbers it
  came with, to the bit, and one that's reached a little keeps most of what was taken off it (the fourth review,
  below). The eyedropper reads the picture as taken (`ColorMix.taken`, the kernel with a ceiling below zero).
- *Saturation* scales chroma at the same lightness and hue (×0 to ×2.5). Mixing toward gray in linear RGB instead,
  which is what the first version did to stay in the gamut, moved orange's hue by 22° and the lightness by up to 0.09.
  *Hue* turns the color by up to three tenths of the way to its neighbor (`ColorMix.hueReach`). At a third, two
  neighbors pulled all the way toward each other bring every hue halfway between them to one hue; past it they cross
  and fold a gradient over. *Brightness* is a plain multiply going down (a stop at the end). Going up it's a higher
  lightness at the same hue and saturation, easing toward white's lightness (or an HDR picture's headroom,
  `ColorMix.headroom(of:)`) without reaching it. A color already as strong as it can be (a sky at full blue, a pure
  yellow) has no such room: it gets lighter by getting paler, which is the only lighter there is (the first version
  did nothing to it at all). Of what the lighter color would be over the roof by, a share is given up as chroma and
  the rest as lightness. The share grows from none with how far over it would be: given all of it at once, a yellow
  one 8-bit step under full strength stayed as it was and the one at full strength went visibly pale, for a
  hundredth more light. And it's capped by how near white the color is (eight times the room between the gray
  that light and white), where a little light costs a lot of chroma: a full yellow, a thirtieth from white, ends
  at (254, 255, 97), a sixth less saturated, where a sky at full blue gives up a third. The chroma is given up
  along the straight line in linear light toward the gray of that lightness, where the strongest component falls
  evenly and meets the roof at one place that has a formula; then the hue, which that line bends (blue toward
  purple), is put back, and what that adds to the strongest component is scaled off the whole color. Brightness
  fades out over the nearly gray, whose hue is noise.
- *Staying in the gamut.* The kernel is given the rows of the matrix from the working space to the picture's own
  color space in linear light (`ColorMix.rows(into:)`), so "inside" means inside the picture's gamut: sRGB, Display
  P3, Adobe RGB, Rec. 2020 or ProPhoto. A boost goes along the line of constant hue and lightness, as far as
  there's room on it (`beyond`): the color gets all it was asked for where there's room for twice that, and less
  the less there is, closing in on the edge without reaching it, so a boosted area keeps its shading. A color that
  was outside to begin with may stay as far out. A hue turned to where there's less room is made paler by the two
  hues' room (`within`), one over the other.
- *No tears* (`within` and `beyond` in the kernel). The first version looked for the place on that line where the
  gamut ends (a component reaching zero), by halving. An independent review found that this tore strong blues: at
  Blue Saturation +100, (30, 90, 255) became (0, 54, 255) and its neighbor (31, 90, 255) became (1, 19, 255). The
  cause is the gamut's shape, not the search: followed outward at one hue and lightness, colors near pure blue run
  along the gamut's side instead of through it. The red hovers at zero, a hair under and a hair over, for a tenth
  of the way (in sRGB at 264.1° to 264.2°; Rec. 2020 has the same at 245°, Display P3 doesn't), so "the first place
  outside" is in one spot for one blue and at the pure blue corner for the next, and no tolerance cures that, it
  only moves the hue where it happens. Limits found along straight lines in linear light, where the gamut has flat
  sides and a line leaves it once, were tried and dropped for the boost: a color exactly on the edge has no way to
  go while its neighbor a hair inside does, which is a tear again, and a margin to cure that left the result well
  outside, to be dragged back at the cost of a degree and more of hue. What works is not to look for a place at
  all: every step of the way out counts for as much as it's inside, and the edge is soft (a color goes from inside
  to outside over a twentieth of a gray's level, `soft`), so a hair's difference in the color is a hair's
  difference in its room. The room is averaged with that of the hues 0.8° to either side, which spreads the tenth
  that the room really changes by at pure blue over degrees. A boost therefore stops a little short of the
  gamut's edge as a rule: the weakest component of a color boosted all the way typically ends at a few hundredths
  of a gray's level, not zero. (Not always: a color that started on the edge stays on it.)
- *What a second review found*, in that kernel, with the lab's checks of the day all passing:
  - *More Saturation could be less.* The room was measured in twelve even steps over just the stretch the slider
    asked for, so a longer stretch sampled the edge at other places: (24, 56, 255) came out less saturated at +100
    than at +64, and of two deep blues the more saturated came out the less. Now the room is measured the same way
    whatever is asked (`beyond`: out to four times the color's chroma, in thirty-two steps that start fine and
    widen), and the boost is `1 + (k − 1)(r − r²/4)` with `r` the room over what's asked, capped at two: its slope in
    the slider is `r²/4`, never negative. Twenty-four steps left a color a hair less saturated than a paler one of
    its hue at Rec. 2020's blue corner; thirty-two don't.
  - *Brightness up tore light yellows*, and in a ProPhoto picture full yellows. It found the chroma that brings a
    lightened color under the roof by halving along one hue and lightness. Near yellow the strongest component
    stays level most of the way to gray along that line (red and green are both near the top), so where it comes
    under the roof swung between one pale yellow and the next, 0.03 to 0.05 apart for one 8-bit step; in ProPhoto
    it rises and falls, with two answers, and neighbors ended 0.15 apart. That's the blue corner's lesson again, at
    the gamut's top: **don't solve for chroma along a line of one hue and lightness where it can run along a face
    of the gamut.** Cross the face squarely (a plain scale of the color, or the straight line in linear light to
    the gray of its lightness, each of which meets a face once, at a place with a formula) and put the hue back
    after. Brightness is now that, with no search in it.
  - *ProPhoto holds numbers that are no color.* Its blue corner, 2.8% of its 8-bit values (0.3% of the cube in
    linear light), has a cone response under zero. OKLab's cube root is infinitely steep there, so hue swings on a
    hair and distances mean nothing, and no check on such "colors" can pass or should. That rework left them
    exactly as they were and eased the change in over the next fiftieth (the least of the three LMS over the
    greatest, 0 to 0.02), which the third review showed to be an edge of its own; they're now brought to the
    nearest color first (above). Nothing is pushed out there either (`margin` counts the LMS with the gamut's
    components). The other four spaces are clear of it: Rec. 2020's blue, the nearest, is at a thirtieth, sRGB's
    at a twelfth.
  - *Checks that couldn't fail.* A limit on "the steepest step" among hues a hundredth of a degree apart could only
    read zero or seventy-seven and up; the pair meant to show a yellow one step under full strength going with its
    neighbor was moved with Green's slider; the HDR check allowed a ceiling the app doesn't use. A check is worth
    having once it has failed on the kernel that had the defect: the lab and the self-test are run against the
    kernel before a change (for the self-test, a copy of the app with its `default.metallib` swapped).
- *What a third review found*, with the lab and the self-test both passing again:
  - *The kernel had only ever been given colors from inside the gamut*, and the app gives it others. With Contrast
    at +25 or more, or Saturation up, the stage that then ran before it leaves components below zero (six in ten
    of an even sample of 8-bit colors, over Contrast +25 to +100 and Saturation +100; many are no color at all). The kernel left a
    number that was no color untouched, so a dark red stayed red under every Saturation at -100 while the picture
    round it went gray (the review counted 15% of a test photo's colored pixels at Contrast +25); it returned what had no luminance
    untouched as well, so of two values a ten-thousandth apart one came out (89, 0, 89) and the other (40, 0, 40);
    and the fade it used around "no color" was a visible edge in a ProPhoto picture, untouched to gray in six
    8-bit steps. All three were the kernel taking numbers for colors. It now takes the color the picture can hold
    first. The lesson is about where a check stands: **test a stage behind the stages that feed it**, with what
    they really hand over, not only with tidy input of its own kind. The lab has a section for it (colors as
    Contrast and Saturation leave them: all gray under every Saturation at -100, the same result as for the color
    the picture can hold, nothing below zero, neighbors together), and the self-test renders a picture through
    Contrast and Saturation with the colors' sliders set, and asks the eyedropper there.
  - *Checks that were blind.* The lab skipped every color with an LMS under a twentieth of its greatest while the
    kernel treated from a fiftieth up, so the band between was never looked at: that's where ProPhoto's edge was,
    and Rec. 2020's blue corner, of which these notes said the hues stay in order (they're up to 6° out). A
    check's rule for what to skip has to be the code's own. In the self-test, one of the sweeps by hundredths of a
    degree was of blues stronger than sRGB has at that lightness and compared nothing; each sweep now has to have
    pairs in it.
  - *Order across colors and sliders isn't kept, and can't all be.* Each slider alone is monotone for one color.
    But of two colors of one hue and lightness the richer can end the paler under Brightness, and with Brightness
    and Hue set a little more Saturation can leave a color a little less saturated. Both come from the gamut's
    top: a color already as strong as it can be has only paler to go when it's made lighter, while one with room
    is made lighter as it is. A different split of Brightness's excess between lightness and chroma (by the
    logarithm of how far over) was tried and moved the figures by a tenth; they're measured and held to (below).
    The changelog's "more of a slider is never less of what it does" now says "on its own".
- *What a fourth review found*, before the first release, with the lab and the self-test passing once more:
  - *The first touch of any color's slider shifted the whole picture.* The kernel ran after Contrast and
    Saturation, and once any slider was off zero it handed every pixel back as the color the picture can hold:
    zero where Contrast or Saturation had left less than zero. Nothing of that shows by itself. But Sharpness,
    Noise Reduction, a filter and objects' own adjustments come later and work from those numbers, so with
    Contrast or Saturation set and Sharpness, Noise Reduction or a filter after it, moving the greens' sliders
    in a picture with no green in it changed its reds, blues and blacks, by up to 138 of 255 in the self-test's
    picture before the fix. Three things changed. **The colors run before
    Contrast, Saturation and Vibrance** (above): what feeds them is light and white balance, and Contrast and
    Saturation do to their result what they do to any picture. A picture with no color changed renders exactly
    as it did in 1.9.0 (the two halves of `applyLightAndColor` in the same order). **A pixel no slider reaches is
    returned as it came**, to the bit (the kernel's early `return s`). And **a pixel that's reached keeps a share
    of what was taken off it**, all of it at the first hair of a slider and none from a tenth of the slider's
    travel on (`much` in the kernel): otherwise the first reached pixel would differ from its unreached neighbor
    by the taking, not by the change. From a tenth on it is the changed color and nothing else, so every
    Saturation at -100 leaves gray whatever the numbers were. A quarter was tried in place of a tenth and was
    worse (what shows in a Display P3 picture up to 0.041 from the change alone, against 0.024).
    What this means in the panel: which color a thing is goes by the picture after White Balance, Exposure,
    Brightness, Highlights and Shadows, not after Contrast, Saturation, Vibrance or a filter; with Saturation at
    -100 or a black and white filter the colors are still there for Pick and for the sliders, and a color's
    Brightness sets the gray it becomes (`ColorMix.band(in:edits:at:)` drops the later stages from its probe).
    Not done: clamping after light and color for every picture, colors changed or not. It would have been the
    smallest fix, and it changes how edits made in 1.9.0 render.
    (December 2026: an HDR picture is now held under its own headroom after the adjustments, for another reason:
    see *Light in an HDR photo* below.)
  - *An iPhone's HDR photo was cut to sRGB by any slider.* A HEIC with a gain map, decoded as HDR, comes in a
    color space with no name (“Display P3 Primaries; PQ”, some with Rec. 2020's primaries) that macOS can't make
    linear: `CGColorSpaceCreateExtendedLinearized` and `CGColorSpaceCreateLinearized` both give nil (27.2).
    `rows(into:)` fell back to sRGB's rows for it, so "inside the picture's gamut" meant inside sRGB: eight of
    twelve iPhone photos looked at were of this kind. The rows are now found from the space's primaries when it
    has no linear twin (`rows(byPrimariesOf:)`: each primary and white at half strength converted into the
    working space, the primaries' amounts solved so they add up to white, which a plain sum misses by 3 to 6% in
    an HLG space, and the matrix inverted). For nine spaces that have both, the two ways agree to five places.
    The notes of the day said these photos come in that space; nothing had checked what the rows were for it.
    The self-test now makes three such photos (a gain map over a ramp to 2, 3 and 4.5 times white) and checks
    that a green is taken past sRGB's edge. Unnamed spaces' rows are kept for the last eight (they were worked
    out again at every render).
  - *Smaller things.* The colors' eyedropper, and White Balance's, stayed out when their button went out of
    sight (another tab of the panel, the panel closed, the grid): `putEyedroppersAway`. A setting that's no
    number (NaN through the subscript) is taken as none. VoiceOver's names for Straighten's sliders are their
    undo names, which the changelog had wrong.
  - *Left as it is.* A color that Exposure has pushed past white is still, to the kernel, the color its numbers
    say, though the screen shows white: Blue's sliders reach a blown sky, and its Brightness down brings some of
    it back. That's the same as for every other adjustment after Exposure, and isn't "the color as you see it",
    which the Guide no longer says.
  - *The lesson*, the third review's turned round: **test a stage with what comes after it too.** A color
    kernel's output is not only what's shown; it's the next stage's input. And a claim that the rest of the
    picture is left alone needs a render with the rest of the panel switched on: the self-test now sets the
    greens' sliders on a picture with no green, under fourteen settings of the other sliders, and compares
    every byte.
- *What's left, measured* (the lab prints these; they're the gamut's own shape, at the ends of the sliders):
  - Two colors one 8-bit step apart can come out several times as far apart as they went in. With one control at
    its end: 9 times in sRGB (0.016 in OKLab, a step that just shows: Blue's Hue all the way toward aqua, at pure
    blue), 8 in Display P3 (light yellows under Brightness), 6 in Adobe RGB and Rec. 2020, 12 in ProPhoto (at
    cyan-blues no screen shows). With one color's three controls at their ends, 14 in sRGB and 19 in ProPhoto; with
    everything at once up to 19 (0.03 in sRGB; 0.06 in ProPhoto, whose 8-bit steps are wide to begin with). Hues a
    hundredth of a degree apart end at most 0.002 apart (0.004 in ProPhoto, with everything set at once).
  - ProPhoto's numbers that were no color sit, once taken as the nearest color, on the very edge of the colors
    there are, where everything is at its steepest: with one control at a time they behave like the rest (8 times),
    but with one color's three controls at their ends, or everything set at once, two 8-bit neighbors there can
    end 30 to 40 times as far apart, 0.06 in OKLab at the most seen, which would show as a step. A camera doesn't
    see such numbers; a profile can produce them for a blue light.
  - Across colors: under Brightness alone, of two colors of one hue and lightness the richer ends the paler by at
    most 0.014 of chroma over lightness in sRGB, 0.018 in Display P3, 0.015 in Adobe RGB (both end at the gamut's
    top a hair apart: not something seen). With Brightness and Hue set, more Saturation leaves a color less
    saturated by at most 0.012, 0.015 and 0.012 there. In Rec. 2020 the two figures are 0.035 and 0.022, in
    ProPhoto 0.13 and 0.2 to 0.4, at cyans no screen shows next to the numbers that are no color (that last one
    moves with the random sample and is printed, not held to); for the colors Display P3 holds, a picture in
    either space reads 0.009 and 0.02. With Saturation and Brightness both raised the order of richness isn't
    kept at all (0.15 in sRGB): the color with room gets richer first.
  - Light yellows under Brightness: a color just under the roof has room to get lighter as it is, one at the roof
    only by paling, and the kernel eases from one to the other over a few 8-bit steps of green, each of which
    moves the blue by twenty: under Green's Brightness +100, which reaches these yellow-greens by a third,
    (228, 253, 0), (228, 254, 0) and (228, 255, 0) end at (231, 255, 53), (231, 255, 75) and (231, 255, 90), the
    first two 0.011 apart.
  - The Hue sliders at a gamut's corner: a turned color brought back inside along a line toward gray (`held`, in
    linear light, which itself bends a blue's hue) loses a little more of its turn than its neighbor. With Blue
    turned toward purple and Purple toward blue, which leaves a tenth of the difference between two hues there,
    the blues from (0, 0, 255) to (23, 8, 255) come out up to 1.7° out of order in sRGB (1.3° in Display P3, 0.5°
    in Adobe RGB, 1.6° in ProPhoto): under a hundredth in OKLab, over twenty 8-bit steps. In Rec. 2020, whose blue
    corner is a single wavelength (the gamut's edge and the edge of the colors there are, at once), it's 6°, with
    Aqua's and Blue's Hue both at +100.
  - A color at a corner of the gamut pales when it's turned: at its own lightness the gamut holds nothing as
    strong at the next hue. Pure blue turned toward aqua loses three tenths of its chroma by a fifth of the
    slider, and (0, 66, 205) is what it becomes; toward purple, an eighth by the slider's end.
  - More Brightness is never darker to within 0.0003 of lightness, and of two colors of one hue and lightness the
    more saturated stays so under a boost to within 0.002 of chroma over lightness.
  - Colors as Warmth and Tint leave them, of which a fifth are outside the gamut at the sliders' ends (the lab's
    check 12): two neighbors one 8-bit step apart end at worst 8 times as far apart in sRGB and
    Display P3, 6 in Adobe RGB and Rec. 2020 and 15 in ProPhoto (every Saturation at +100), which is what colors
    from inside the gamut do. Where a share of what was taken off is kept (the first tenth of a slider's
    travel), what shows is at most 0.036 in OKLab from the change alone in sRGB, 0.024 in Display P3, 0.022 in
    Adobe RGB, 0.033 in Rec. 2020 and 0.054 in ProPhoto: a part that was below zero comes up a little later than
    the change alone would bring it. Through that tenth, more of a slider is less of what it does by at most
    0.0005 (of chroma over lightness for Saturation, of lightness for Brightness) in sRGB, 0.0003 in Display P3
    and Adobe RGB, 0.0014 in Rec. 2020, and 0.045 in ProPhoto, at its numbers that are no color. Two colors that
    showed as the same, with different parts below zero, end at most 0.004 apart.
- *Staying under white, and getting deeper.* The other way out of the gamut is past white: at the same lightness a
  more saturated color is stronger in its strongest component, and a light one (a sky at full blue) has no room.
  The lab's checks first looked only below zero and missed this: such a sky went to 1.8 times white, which clips to
  a flat patch. Now a color is never left stronger in its strongest component than it was: the whole color is
  scaled down by what the boost (or the turn) would have added there. That keeps its hue and its saturation and
  makes it deeper, by the same measure whatever its brightness, so a sky keeps all its shading. Holding the
  lightness until white is reached and giving way only then was tried on paper and dropped: the brightest tenth of
  a boosted sky came out nearly flat. It is not a little, and the Guide says so: at Blue Saturation +100 a sky at
  full blue, (137, 180, 255), becomes (53, 125, 255), a stop less light (0.77 to 0.62 in lightness; at +50,
  (85, 146, 255)); a pale pink loses 0.8 of a stop, a dark navy (20, 30, 60) 1.3 (1.45 with every color's
  Saturation up, as it's partly a purple), a green or a strong red a tenth or less. Over random colorful colors
  with every Saturation at +100 the middle one loses 0.08 of a stop, one in ten 0.8 or more, the worst 1.5. A dark color has room to be richer at the same lightness and is deepened all the
  same: one rule for every brightness was chosen over a boost that behaves differently up a sky. That choice is
  the one most open to a different answer.
- *The eyedropper* (`ColorMix.band(in:edits:at:)`) averages a small patch of the picture as the kernel takes it
  (after light and color, and brought to the colors the picture can hold: read raw, a dark magenta under Contrast
  +10 was no color and the eyedropper said so; without the color changes themselves, objects' adjustments, the
  filter and the detail) and names the color by the same arithmetic (`band(of:)`), with the second color when its share is a quarter or more.
  It calls a patch gray under 0.03 of chroma over lightness, where Brightness hardly reaches; Saturation and Hue
  do still act on such a pixel, on what little color it has.
  It shares White Balance's click handling (`ViewerModel.beginPictureClicks`); one of the two is out at a time.
- `colorMix` is optional so edits saved before it open; it's read leniently, and counts as an adjustment (Copy Edits,
  presets, Reset Adjustments) without being named in any of them. Objects adjusted on their own don't have it.

*Trying it.* `AOK_SELFTEST_ONLY=colors` runs the app's checks: the kernel is there; a color changed leaves those two
or more away, and gray, byte for byte as they were; each slider does what it says; every hue stays in order over
fourteen settings; colors next to each other stay so (the first review's blues, hues by hundredths of a degree
around pure blue and around a light yellow, eight hundred pairs of light yellows one 8-bit step apart under five
settings, a ProPhoto picture's full yellows); more of a slider on its own is never less, and along lines of one
hue and lightness the richer color stays the richer under a boost; Brightness up on colors at full strength; a
ProPhoto number that is no color taken as the nearest there is; a picture rendered through Contrast and Saturation
with the colors' sliders set (all gray under every Saturation at -100, two dark neighbors still neighbors, the
eyedropper finding the color that shows); black and see-through pixels; see-through, Display P3 (in float, in P3's own primaries: an 8-bit render clips
whatever it's given) and HDR pictures, under the ceiling the app renders with; saving, presets, Copy Edits; and the
eyedropper, across and up and down. `scripts/color-mix-lab.swift` is the kernel on its own (its top says how to
build it): the same properties over a few hundred thousand colors in sRGB, Display P3, Adobe RGB, Rec. 2020 and
ProPhoto (every hue by hundredths of a degree, nearly sixty thousand pairs of 8-bit neighbors in each, the sliders
step by step and together, the gamut's own edge all the way round, and colors as Contrast and Saturation leave
them), charts of every hue before and after, a photo before and after with given settings, and `colors` to see what
given colors become (`in=prophoto` and the like for another space). Work on the kernel there first, and check a
change against the kernel before it: the checks for tears were written to fail on the one that tore, and a sweep
by half degrees had passed it. The kernel costs three times what the first one did on a 3 MP preview and six times
on a whole 12 or 49 MP picture, with all three sliders in use: 12, 47 and 200 ms on an M-series GPU, against 4, 8
and 29 (Saturation alone 7, 27 and 112; Hue 6, 22 and 91; Brightness 2, 6 and 21). Metal has no `degrees()` or `radians()`, and a constant at file
scope must be `static constant`, not `static const`.

**Light in an HDR photo** (`Imaging/OverWhite.swift`, three kernels in `ColorMix.metal`; December 2026). An iPhone's
HDR photo decodes to PQ with a declared headroom (`CGImageGetContentHeadroom`: 3.0 to 4.5 on the photos looked at,
with 3 to 20% of each brighter than white), renders to RGBAh in the same space with the same headroom, and is saved
with `kCGImageDestinationEncodeToISOGainmap`. What was wrong, measured on gain-map ramps to 2, 3.4 and 6 times white
(`AOK_SELFTEST_ONLY=hdr AOK_HDR_LAB=1`; `AOK_HDR_PHOTO=<photo>` for a real one, `AOK_HDR_SAVE=1` to save and read it
back, `AOK_HDR_LOOKS=<names>` to choose the changes):
- `CIToneCurve` (Brightness either way, Highlights turned up, Auto's curve) clamps to 0...1: everything brighter
  than white came out white (83% off at worst).
- `CIHighlightShadowAdjust` with a highlight amount under 1 (Highlights turned down, the Dramatic filter, Auto)
  works as meant up to white and runs away above it: at -30, 2.0 became 2.8 and 3.0 became 6.2; at -100, 1.0 became
  0.5 and 3.0 became 8.9.
- Exposure, Warmth and Contrast take a pixel past the declared headroom, and ImageIO's gain map stops there (it
  is otherwise faithful for grays: 1 to 4%). So a saved copy wasn't what the tool showed, and a vignette (which
  runs last) darkened in the tool what the file had already cut off.

What's done, both in the working space:
- *The two filters get the picture with nothing above white, and it's put back after* (`OverWhite.kept`). A pixel
  is divided by its strongest part in the picture's own primaries (`ColorMix.rows(into:)`) when that's over 1,
  filtered, and multiplied back by `1 + keep × (m - 1)`. `keep` is 1 for the tone curve (as many times brighter as
  it was) and `1 + 0.75 × min(0, highlights)` for Highlights turned down, so -100 leaves a quarter of what was
  above white on top of what the filter makes of white (half): next to nothing above white is left. Brighter stays
  brighter along a ramp (checked). A pixel at or under white in the picture's own primaries goes to the filter as
  it came, so an ordinary picture renders as it did (checked to 1 of 255 against the filters applied directly, in
  sRGB and Display P3 with its strongest colors). The tone curve cuts in the *working* space, where a strong
  Display P3 color at white is above 1 and always was cut; above white such a color is brought down until it's 1
  there too (`lowering` in the kernel, eased in over a quarter of white so there's no step at white). So a strong
  color between white and a quarter over it can still be cut some, like the same color at white.
- *An HDR picture that declares a headroom is held under it* (`OverWhite.under`, step 9a of `applyAdjustments`:
  after the look, before crop and vignette), per channel in its own primaries, as the file will. `OverWhite.ceiling`
  is nil for anything else, an HDR picture that declares no headroom included; and a picture that declares one and
  has pixels past it (none seen: a gain map's content is within its headroom by construction) is cut to it by any
  edit. A photo stored on its side is turned through Core Image as it's opened and keeps its headroom (checked). Declaring a measured headroom for each render instead was rejected: macOS's tone mapping
  on screen goes by the declared headroom, and what a display shows can't be captured to check it.
- Not done: the CIPhotoEffect looks (Mono, Noir, Silvertone, Chrome, Fade, Instant, Process, Transfer) clamp to
  standard range, and are left to (a look; under full Intensity they're dissolved with the HDR picture). Colored highlights above white come back paler from any saved file,
  edited or not (up to half off on the made orange, blue and green bands): a gain map is one number for a pixel.
  The self-test's saved-as-shown check therefore goes by the white band and reports the colors.
- What renders differently from 1.10.0: an HDR photo with Brightness, Highlights, Dramatic or Auto, or with any
  change that reached past its headroom; a picture kept in an extended-range space (a float TIFF, an EXR) with
  values over 1, which the two filters no longer cut or inflate; and an ordinary picture where Exposure or Warmth
  (or Tint, or Auto) has pushed parts past white before Brightness, Highlights or Shadows; and an object's own
  Brightness or Highlights, which come after the whole picture's Contrast and Saturation. Brightness's curve cut
  each component of those to white on its own and now keeps the color: a gray still shows white (unless a later
  step, Contrast, Saturation, a filter or the vignette, brings it back), a color blown in one component comes out
  a few levels different ((1.4, 0.9, 0.5) at Brightness -50: about (1, 0.88, 0.44) before, (1, 0.83, 0.43) now,
  by hand). Highlights: on a gray ramp a stop up, at 60%, 80% and 100% of it, of 255, -50 shows as before (197 255
  255) and -100 gave 169 214 255 and gives 169 192 207 (checked, grays and that push only): what was a little past
  white came under it before too, the brightest stayed white, and now all of it comes down in order, as long as
  it's under five times white (at -100 a gray m times white comes out at 0.5 × (1 + 0.25 × (m - 1))).
- macOS 15 reads and writes a gain map less exactly than macOS 27: a made ramp comes back uneven by 2% from point
  to point (1% on 27), and the untouched photo saved and read again is 8% off in its grays (4% on 27). The checks
  ask that an edited photo is no worse by much (4 points), and print the baseline.
- This Mac's display (a MacBook Air's) has an HDR headroom of 2, so what a 4× photo looks like on screen is tone
  mapped by macOS either way; the checks are on the numbers.

**Extend on an HDR photo** (`Imaging/HighlightFold.swift`, two kernels in `ColorMix.metal`; December 2026). A phone's
HDR photo decodes into a space of its own: Rec. 2020's primaries, the PQ curve, the photo's HDR metadata. Extend made
its fill there at eight bits (`RGBABitmap`, the C engine and the model all work on bytes) and kept it there as a lossy
HEIC. In that space white is code 148 of 255 and 18% gray is 105: 43 steps, each about 4% brighter than the last (3.8% at
white, 4.3% at gray), with
primaries so far apart that one step of one of them is a tint. And the model was shown the photo as CoreGraphics
tone-maps it into sRGB, so what it painted came back no brighter than white beside clouds three times white; the seam
blend made up the difference, which differs from column to column along the seam (cloud here, sky there), in streaks.
The report was a cactus garden under clouds, extended upward: lavender, pink and green blotches and upright streaks in
the new cloud.

- **The fold.** `HighlightFold` takes the picture into Display P3 with the ordinary curve. A color whose strongest
  part is under `knee` (0.5, linear) stays; a stronger one is scaled, as a whole, so that part runs up a logarithmic
  shoulder reaching 1 at the picture's headroom (what it declares, else its brightest color, at most 16). The
  shoulder leaves the knee at slope 1 (`shoulder` solves for that), so there's no bend for the model to paint. The
  whole color is scaled by one number, so eight bits hold hue and saturation as finely above white as below; only
  brightness is coarser up there (at the top of the shoulder a step is 4.3% at a headroom of 3 and 7.3% at 8, about
  1.2% just over the knee; rounding is off by half a step at most, and the round trip is within 2.1% at 3,
  measured). `EditRenderer.render(…, fold:)` gives the geometry stage folded; `ExtendRenderer.geometryImage` asks
  for it for every HDR picture, so Match Photo, Generate, the rough start and the seam blend all
  work on an ordinary picture. `ExtendFill.headroom` says the fill is folded, and step 5 of `makeImage` unfolds it
  (in floating point, before it's enlarged) under the photo. A fill without it (an ordinary picture's, or one made
  before this) is drawn as it is. When the photo is opened in standard range (HDR turned off in Settings, Stitch,
  Combine) the fill stays folded: unfolded it would be cut off at white beside a photo whose highlights the system
  has rolled under it, and the fold's shoulder is close to that roll (a made photo's new part was 0.17 lighter over
  36% of it unfolded, 0.02 over 5% folded).
- **Core Image tone-maps such a photo by itself** when it's drawn straight into an ordinary color space: the photo's
  own space carries its HDR metadata, and the conversion out of it goes by where it's headed. `createCGImage` into
  Display P3 gave 0.38 where the photo's light is 0.59, at eight bits and at sixteen, with `render(toBitmap:)` too,
  whatever filters were in between, with the headroom set to 1 (`settingContentHeadroom`, macOS 26) or the source
  made with `toneMapHDRtoSDR: false` (macOS 27.2). Drawn into extended linear Display P3 the photo comes as it is,
  and a picture made of those numbers converts plainly. So `HighlightFold.picture(of:context:)` goes in two steps:
  the light as half floats first, then the fold of that. The first version folded a picture that had already been
  brought under white, and the fill came back at half the photo's light; the check that would have caught it used
  a made float picture, which has no such metadata, and passed. It now uses a gain-map HEIC read as the app reads
  one.
- **Previews.** The generated canvas the Crop tool shows is unfolded before the adjustments and drawn as the photo
  is (`EditRenderer.adjusted(…, fold:)`), and the quick Match Photo preview is folded, filled and unfolded
  (`ExtendRenderer.previewFill(…, fold:)`). Both were standard-range pictures around an HDR photo.
- **Checked** (`AOK_SELFTEST_ONLY=extendhdr`): ramps to 1, 2, 3 and 8 times white through the fold and back; a
  gain-map photo folded as Extend gets it (39 to 54% off when it was folded straight from the photo's own space);
  Extend with Match Photo on an HDR photo whose rows are all alike, where what belongs above it is the same row: a
  part's share of its color 0.0010 off on average and 0.015 at worst (0.0125 and 0.073 made the old way), as bright
  within 6%; the same photo with a rolled-off base opened in standard range, where the new part must be as light
  as the photo (it fails with the fill unfolded); and both previews. Under Rosetta on macOS 15 the system's decoder
  reads that one made photo as an ordinary one (10 bits, no headroom; the same file read by Apple silicon code has
  3.18, and the 45 other HDR test files read alike both ways), so there the Extend checks on it are skipped with a
  note. On the cactus photo itself (`-extendTest` with `HDR=1`, which reads the photo as
  HDR; `FILL=1` writes the fill, `PROBE=x,y,w,h;…` prints areas' light): the new cloud is smooth, at the photo's
  level (0.62 0.66 0.86 against the cloud under it at 0.60 0.65 0.88, linear Display P3).
- **Not changed.** The model's own color: in that photo's new cloud red is about 3% stronger against green than in
  the cloud below, and the same shows with the photo read as an ordinary picture. The seam blend takes out a cast
  across a whole window; this is the model's idea of the thing it painted. And Remove Objects, Change Objects,
  Clone & Heal and Remove Shadows keep their patches in an HDR photo's own space at eight bits as Extend did
  (`ImageWriter.writeAsIs`): the same coarse steps, on a much smaller area. Not looked at yet.

**Sharpness and Noise Reduction** (`EditRenderer.detailed`, `denoised`; two kernels in `ColorMix.metal`; December
2026). Reported as "don't appear to do anything". Measured with `AOK_SELFTEST_ONLY=hdr AOK_DETAIL_LAB=<photo>`
(`AOK_DETAIL_OUT=<folder>` keeps crops), which prints for each setting how far the picture moves fitted to a window,
at 100%, and in the small picture drawn while a slider is dragged (`ViewerModel.proxyDimension`, 2048), and adds
noise of 6 and 14 of 255 to the photo at half size to see how much is left:
- *Sharpness* was `CISharpenLuminance` with a radius of 1.7 of the picture's own pixels. On a 48 MP photo fitted to
  a window, 25 moved it 0.37 of 255 with edges ×1.04, and ×1.21 at 100%; a 12 MP photo got ×1.15 fitted. The radius
  is now `1.7 × max(1, longest side / 4032) × scale`: the same part of the picture whatever its size, and the same
  as before up to 4032 pixels long (by the long side, not the pixel count: a 12 MP picture in 16:9 is 4608 long
  and gets 1.14 times the radius). The 48 MP photo at 25: ×1.16 fitted, ×1.17 while dragging. The filter is true to scale
  (the same picture at 2, 4 and 8 times the size with the radius to match gives the same result as seen, to 0.1%),
  but the small picture is sharpened at the very pixels it's seen at, and a large one loses its finest boost when
  it's fitted: dragging can show up to half as much again as what's left (the self-test's made picture, seen at
  2048). Enlarge a test picture with Lanczos, not pixel by pixel, or one 8× isn't one 4× made twice as large.
- *Noise Reduction* was `CINoiseReduction` (level 0.01 + 0.05 × amount, sharpness 0.4) in linear light on the
  picture's own pixels. With known noise it left more than there was (6 of 255 at 25: 6.0 → 7.1; 14 at 25 and 50:
  13.9 → 18.7 and 17.6): its sharpening sharpens the grain. Without the sharpening and in the screen's tones it
  does reduce noise on a made picture, but on real photos it flattened texture for as much as it took out (12 MP,
  noise of 6: 4.48 → 4.40 at best). `CIGuidedFilter` guided by the picture itself is the identity.
  Now: the picture (in `CILinearToSRGBToneCurve` tones) is split by size, from this render's own down through the
  size it's seen at (`seenSide`, 2048, or the picture's own when that's smaller) to an eighth of that: by halves
  to the seen size, which is a step of its own when the render is more than a quarter larger, then three halves
  more. A render smaller than the seen size stops at the same eighth and has fewer steps, a thumbnail none. (Both
  curves keep values over 1 and under 0, sign and all: tried.) Between each size and the next smaller, the detail
  (`fine - before`, where `before` is the smaller made this size again, both by Lanczos) is kept by
  `1 - 1/e` (not under 0), where `e` is the detail's energy around the pixel (Gaussian, radius 1.5) over what
  noise alone would make it: `grain = 0.6 × level × finer`, `level = 0.1 × amount^1.4`, and `finer` how many
  times finer than seen that size is (to 4; under 1 below it), since white noise averages out as a picture is
  made smaller. So the slider means a noise *as seen*, the small picture drawn while dragging goes through the
  same sizes from 2048 down as the full one, and the sizes above it only add what it can't show. The smallest
  size is returned as it is.
  Measured (rms off the clean picture, of 255): the made picture, noise 6: 5.06, 1.76, 3.48 left at 25, 50, 100
  of 6.01; noise 14: 13.48, 10.92, 3.50 of 13.91. A 12 MP photo (a 48 MP one at half size) with noise 6: 3.06 at
  25 of 4.47; with 14: 5.38 at 50 of 10.22. A 3 MP one (a 12 MP photo at half size, full of grass): 3.78 at 50
  of 4.48; 8.32 at 100 of 10.33. Past the noise's own level it costs more texture than it takes noise: every
  figure above gets worse again at the next setting up. A clean 12 MP photo: edges ×0.96, ×0.87, ×0.69 fitted at
  25, 50, 100. Dragging against settled, fitted: the same on the made picture; on the two photos the settled
  picture has moved 0.4 to 0.5 of 255 more on average (the sizes above 2048 leak a little into what's seen).
  Tried and dropped: the same split with `CINoiseReduction` at the seen size (worse on photos: 4.40 against
  3.97); thresholds by the square root of `finer` (dragging and settled apart by half).
- A photo with Sharpness set that's over 4032 pixels long, or with any Noise Reduction, renders differently from
  1.10.0.
- Both are sized by the whole picture, so on a tight crop the small picture drawn while dragging (the crop of a
  2048-pixel proxy) has none of the finer sizes the settled render shows. A Live Photo's video frames are sized by
  their own size beside the still's (`applyToFrame`), not by PhotoKit's `renderScale`, which is 1 for a frame a
  quarter of the still's size. The Extend sheet's Generate preview passes a `scale` that's off after a quarter turn
  or a straighten (`Extend.swift`, there before this): small, not fixed. Where a picture is clear, Noise Reduction
  returns clear (the smaller copies' soft edges would leave color there).
- The checks (`AOK_SELFTEST_ONLY=detail`) each failed on the old filters: known noise at every setting, a clean
  picture's edges, grain in a picture four times the size seen fitted and while dragging, and Sharpness in
  pictures four and eight times the size.

**Pencil Sketch and Colored Pencil** (`FilterPreset.pencil`, `.coloredPencil`, under Artistic in Adjust's Filters;
`Imaging/Drawing`: `PencilDrawing.c` draws, `PencilSketch.swift` is its place in the pipeline). The user asked for
filters "and one that turns pictures into pencil like sketches" (2026-12-25). The first version was one Metal kernel
(a color dodge, outlines from two blurs, streaked noise for hatching); the user judged it "Not bad, but not great" and
asked for one written from scratch (2026-12-26). This one lays strokes, as a hand does:
1. The picture is simplified: averaged along the way it runs (structure tensor), then flattened where it's nearly
   flat (a guided filter), so cloth and skin lose their texture and strands keep theirs.
2. A tone plan: levels, a little equalization and local contrast, then the power that puts the same amount of pencil
   on every page (`INK`). With fixed settings, other photos came out as ink prints.
3. Each stroke starts at a random place and is laid only if the paper *around* it (averages over small squares) is
   lighter than the plan, so tone comes from how closely strokes lie. Going by the pixel instead filled in every gap.
   It runs along the form, or at the hand's slant (−50°) where the picture has no direction. Two broad passes, two
   fine ones, then outlines. A soft gradient (a background out of focus) has a direction but nothing to follow, and
   strokes along it draw rings like a map's: it gets the slant too (`crisp`).
4. Colored Pencil: each stroke takes, from 34 pencils, the one that brings that patch nearest the photo's color,
   laid over what's there. A gray stays about gray (its slight tint isn't exaggerated).
5. Faces (Vision) get a finer pencil.
- Strokes are recorded (`IVDrawing`) and put on paper at any size (`iv_drawing_render`), so the drawing is made once,
  from the picture at one size (`PencilSketch.side`: 2048, more for a panorama), whatever size is wanted, and kept by
  its pixels' hash (`Drawings`, the last two): the window, the full-size render, a crop and Intensity reuse it.
  `makeImage(forDrawing:)` is what it's drawn from. It's drawn when the edits are put together (`Page.draw`), before
  Core Image renders anything; the `CIImageProcessorKernel` only puts the finished strokes on paper. A picture built
  just to ask its size says so (`makeImage(sizeOnly:)`) and isn't drawn.
- Never ask Vision for anything inside a Core Image render, or with a lock held. The drawing used to be made in the
  kernel, which runs with the `CIContext`'s lock held, and asked Vision for faces there. Vision needs a free thread of
  Swift's pool; with previews, the window and a save all waiting for that lock, there was none, and the app hung while
  saving (2026-12-27). Faces are now looked for with nothing locked and for 3 s at most; a drawing made without
  waiting for them isn't kept.
- `.task(id:)` keys and caches take `EditState.fingerprint` (JSON with sorted keys). `JSONEncoder` alone can write the
  same edits in another order each time, so the Adjust panel's previews could be made again and again with nothing
  changed (seen with a preset on: 44 drawings in 12 idle seconds, none since).
- Closer than it was drawn, it gets finer grain, soft edges and more pressure: without the grain a 48 MP save looked
  like marker; with it and no more pressure, darks were 23 of 255 lighter than the window's, and would have jumped
  when the full-size picture came in. Smaller, it's put down larger and averaged (thin strokes suffered otherwise).
- Tiles laid in four rounds that don't touch, each with its own random numbers, make it use every core and still
  come out the same every time.
- Time on an M5 (optimized build): 0.9 to 1.7 s in the window, 1.2 to 3.5 s more at full size (24 to 48 MP); a
  Live Photo's frame, drawn at 1280, 0.3 to 0.7 s, so a three-second motion takes most of a minute.
- Lab: `-extendTest -filter <preset raw value> <out folder> <image>…` writes each image as seen (2048), in full, as a
  tile and as a video frame, with times. `build/sketch-lab` (not in the repo) sets the engine's numbers from the
  environment (`IV_TUNE`) and lays variants side by side.
- The checks (`AOK_SELFTEST_ONLY=sketch`, on a made photo), each seen failing on code broken for it: tones in order,
  strokes and not an even gray, a thin line, drawn once for every size, the same strokes at half size, a crop as part
  of the whole, the same tones at four times the size, the same drawing twice, Colored Pencil's red, a see-through
  part left so, 60 pictures and tiles drawn at once all getting done (the hang above), the same edits always having
  the same fingerprint (not seen failing: in the self-test the unsorted encoding happens to come out the same each
  time). `scripts/pencil-drawing-asan.sh` runs the C under AddressSanitizer, UBSan and ThreadSanitizer.

**Saving an HDR picture with nothing past white.** `ImageWriter.prepared` writes an HDR picture (an HDR photo's
render) as a gain map. ImageIO's encoder leaves room in the standard-range picture underneath for highlights, so
when there are none (Noir, Mono, a sketch, a photo without highlights) white was 0.73 there, and every app and
screen that shows standard range showed a light gray (measured on the user's HDR bird photo: Noir 0.73, Pencil
Sketch 0.72; unfiltered, with highlights to 1.9, white was white). Now `reachesPastWhite` measures the brightest
value, and at 1.01 or under the picture is written as an ordinary one (`standardRange`, Display P3, 16 bits) in
every format: Noir 1.00, Pencil 0.99 after. Traps on the way:
- `CIAreaMaximum` takes each channel's maximum in Core Image's working space (extended sRGB) and then converts the
  one pixel, so white beside Display P3's red read 1.14 in Rec. 2020. Converted to Rec. 2020 first, it reads 1.00.
- Core Image tone maps a picture in PQ drawn into a standard-range space, whatever headroom it's told (the
  `contentHeadroom` option on the PQ picture, or a CG copy with headroom 1): white came out 0.90 and red pale. By
  way of extended linear Display P3 (half floats), then as a picture with headroom 1, white is 0.9994 and red pure.
- Read a check's pixels as they are: a 64×48 picture scaled to 2×1 by Core Image blends its edge with
  transparency (alpha 0.875), which looked like a dim PNG.
The check (in `sketch` and the full run): a PQ picture of white and Display P3's red, saved as JPEG, HEIC and PNG,
comes back with no gain map, white over 0.97 and red pure (fails at 0.74 with a gain map, at 0.90 converted
straight).

**Clone & Heal** is the editor's `.clone` mode. A stroke (soft-edged) and the offset to where it copies from (set by the
first stroke after an ⌥-click, then kept, as Photoshop's Aligned does) are mapped onto the decoded pixels
(`ObjectRemover.sourcePoint` maps points as `sourceMask` maps masks), and `ObjectRemover.clone` makes the patch: Copy
takes the moved pixels as they are; Heal (`iv_heal` in `Heal.c`) solves Laplace's equation for the difference
between destination and source across the stroke, with the difference just outside it as the boundary (Gauss-Seidel
with over-relaxation, coarse to fine over a pyramid), and adds it to the source, so the copied detail meets its
surroundings without an edge. `-extendTest -clone <image> <out.png> <from x> <from y> <to x> <to y> <radius> [copy] [hdr]`
paints a dab headlessly. The offset is rounded to whole pixels: copied from between them, grain came out at half
its strength.

*What Heal takes its color from* (December 2026). The report was "Clone & Heal seems to use the non fixed shadow
portion of an image chosen as the sample position": a lit shirt painted over a bright patch came out dark, as if
Remove Shadows' work had been undone. What's copied is the picture as it then is, earlier lifts and strokes
included (the self-test holds that). The dark was the jacket's: part of the stroke's rim lay on it, and the
membrane carried the jacket's difference across the shirt. `leaveOutStrangers` (Heal.c, its comment has the
rules) now looks at what's known near the mask in cells of four pixels: *home* is the kind of place most of them
are; what differs from home and is reached from it with no edge on the way is home in other light and is kept; what
lies beyond an edge (36 of 255 or more within a dozen pixels, more in heavy grain), under at least 2 and at most 45
in 100 of the cells near the mask, is another thing and is made unknown, with the cells its edge lies across.
Where that thing goes on under the mask, the patch is thinned: nothing at half the brush's strength or less, all
of it where the brush is whole (`spared`), so a soft edge doesn't paint over it. If no home is found, or less than
a quarter of the cells near the mask would be left, nothing is left out.
- **Edges are judged in sRGB** (`iv_heal_as_seen`; `ObjectRemover.clone` renders the same pixels a second time when
  the picture's space isn't sRGB). The picture it was reported on is an HDR photo, and in its own numbers (PQ) the
  jacket and the shirt are 30 of 255 apart where they're 90 on screen: three versions of the rule passed the lab
  and the self-test and did nothing in the app before that was seen. The healing itself is done in the picture's
  own numbers, as before.
- **The lab** is `scripts/heal-lab.swift` (its top says how to build it against the routine of any commit): made
  pictures with known answers, on any seed; dabs at random over a folder of photos, each that comes out differently
  written as before | as it was | now; one dab on one picture; and `raw`, which runs what the app itself handed
  the routine (a build with `-DIV_HEAL_TRACE` writes it to the file `IV_HEAL_DUMP` names, prints what was left out,
  and with `IV_HEAL_MAP=1` a map of the cells). The map and the dump are what found each of the misses: a made
  rim was always easier than the real one.
- **Measured.** The made cases hold on 40 seeds, and the routine of 1.10.0 fails the ones that should change.
  "Exactly as before" there means to the byte: plain cloth, a ramp of 40 of 255, a soft shadow 40 to 140 pixels
  wide, a stroke wholly in shade, a thing under half the rim, 60 dabs on heavy grain. Over 600 dabs at random on
  the 20 test photos (copied from the likeliest of 24 places nearby), 394 come out differently from 1.10.0; of 18
  of those looked at, six were plainly better (a dark cliff beside bright sea, white beside a blue shape, cream
  beside dark lettering: no blob or halo of the other's color) and the rest the same to the eye.
- **Limits.** An edge needs about 36 of 255 over a dozen pixels as measured through the cells, which a made step of
  48 only just fails to reach (34 to 35): fainter things at the rim still lend their color. A thing under 45 in 100
  or more of the cells near the mask heals as before (at half and half there's no telling which side the stroke is
  for). A shadow with a hard edge, under a minority of the rim, is taken for a thing and its dark isn't carried
  in. Where the edge has a gap (a soft way round it within 24 pixels of the mask), what's beyond it is kept. Where
  the brush is at more than half strength it paints over the other thing. Pixels brighter than sRGB's white
  (an HDR photo's highlights) all read as white, so nothing among them is an edge.

*Crop and an open tool.* "Recropping resets heals" was the toolbar's Crop button: it opened Crop over Clone & Heal
(or any tool) and put the tool away with its strokes unkept. `ViewerModel.canToggleCrop` and `toggleCrop` are now
what the toolbar, Adjust's Crop and the picture's menu go through: Crop doesn't open while another tool is.
Intelligence ▸ Extend… was a second way in (it opens in Crop, and went by `canExtend`, which can't ask for no tool
since Crop's own Extend button uses it): it and `beginExtend` now go by `canBeginExtend`. The menu's Crop and the C
key went by `canEdit` already. The toolbar's Previous and Next, the Viewer/Grid switch and a click on another
picture still close an open tool the same way (not changed).

*A tool's copy keeps its crop.* What the user had actually done: "I cropped an image, used clone and heal, changed my
mind and cropped the image again, and the clone and heal had been reset." Done's copy was the picture as cropped just
then, so re-cropping meant going back to the original, which has no heals. `saveCopy(keepingShape:)` (passed by
`finishRemovingObjects` and `finishAdjustingObjects`) now splits the edits with `EditState.copyParts`: `baked`
(removals, light and color, detail, look, objects' own adjustments) goes into the copy's pixels at the picture's whole
size, and `shape` (document fix, turns, flips, straighten, tilts, crop, and the vignette, which is laid on the final
frame) becomes the copy's own pending edits. Everything baked is per-pixel or tied to the image as decoded, so the two
parts render the same as the edits did in one, but for Sharpness and Noise Reduction, which look at a pixel's
neighbors and are done before a straighten or tilt in the copy and after it in the tool: close, not to the bit (checked for each kind of shape and look in the clone and local
self-test groups). `copyParts` is nil, and the copy is saved as it shows, for a turn or flip alone (nothing to lose),
a crop past the image (Extend's fill belongs to its frame), a cutout or a background; `saveCopy` also skips it for a
photo from Photos (the copy leaves for the library). With a tool's copies off no copy is saved at all: the work stays
an edit of the picture, beside its crop. The copy's edits are set in `insertItem(_:select:edits:)` before it is listed (so it is never shown uncropped,
nor filtered out by "Edited Images"), then stored in `PendingEdits` and mirrored to another window on the folder
(`mirrorEdits` accepts a file of its folder that it doesn't list yet); if another folder is showing by the time the
copy is written, `copySaved` leaves its crop in `PendingEdits` for when its folder is opened again. Undo of the copy
keeps its edits for Redo (`takeBackCopy` → `putBackCopy`); that path trashes a file, so it's checked by hand, not in
the self-test.

To replay Done on a real photo: `AOK_SELFTEST_ONLY=clone AOK_CLONE_PHOTO=<photo>` (with `AOK_CLONE_LOOK=shape`,
`light`, `vignette` or `all`, and `AOK_CLONE_OUT=<folder>` to keep the pictures) crops and straightens a copy of the
photo in the test's own folder, heals a patch, saves the copy both ways (whole with its shape kept, and as cropped,
the way it was) and says how far each is from what the tool showed, and from the other. Measure HDR pictures in light
(Core Image to extended linear sRGB), as the lab's second line does: drawn into an 8-bit sRGB context, CoreGraphics
tone-maps each by its color space, and a copy looked 7 of 255 off on average that is 0.6 off. On a 48 MP HDR HEIC and
a 1024-pixel HDR JPEG (December 2026), in 64-pixel cells, of 255:
(These three are as measured before the HDR light fix of the same month; what it changed is in the last one.)
- crop and straightening alone, or with a vignette, or with Exposure and Highlights changed: the two ways of saving
  are 0.1 to 0.3 apart on average, 4 at worst;
- Exposure and Highlights changed and a vignette over it: 0.7 (HEIC) and 1.5 (JPEG) on average, 20 at worst, in blown
  highlights alone. Light changes push highlights past what the file holds (11× white in the tool's picture, 3.4× in
  the file); saved as cropped, the vignette darkened them before they were cut off at that, and saved whole it darkens
  them after, so they come out up to half a stop darker under the vignette;
- not from this change, and the same both ways of saving: with Exposure and Highlights changed, a saved HDR copy isn't
  what the tool showed (1.3 on average on the HEIC, 5.0 on the JPEG, 16 to 44 at worst), where it's 0.6 with the light
  left alone. The file can't hold what the light changes make of the highlights. (Looked into since, and fixed:
  see *Light in an HDR photo* above. The same replay on the 48 MP HEIC with crop, light changes and a vignette
  together, afterwards: saved whole against the tool 0.8 on average and 3.7 at worst, highlights to 3.3× white and
  0.08 stops apart at most.)

`-extendTest -change <image> <out.png> <x> <y> "<instruction>"` runs it headlessly
(`MASK_OUT` saves the selection), and `-extendTest -interpret "<instruction>"…` shows how instructions are read.

**Smart Crop** (`Intelligence/SmartCrop.swift`; the Intelligence panel's and menu's button, and the Crop tool's)
keeps where the eye goes (Vision's attention boxes) and each subject whole with room around it (the foreground's
instances; with none, what Vision is at least half sure is an object), and crops to that: `SmartCrop.see` reads a
picture, `SmartCrop.answer` is the geometry, with no Vision in it. Room round a subject is half its longer side,
between 6% and 15% of the picture's shorter side. Each side comes in on its own, so the shape changes; the Crop
tool passes its aspect when one is chosen and gets the smallest crop of that shape round what's kept. A crop keeps
four tenths of the picture at least (a smaller box is grown about its middle in its own shape, and where one side
meets the picture's first, a long thin box, the other makes up the rest; with a shape asked for, as much of that
as the shape allows), and under nine tenths, or the picture is "already well framed"; with nothing seen it's
"Nothing stands out to frame".
- *Why it was rewritten* (December 2026): "“This image is well framed” is the answer far too often." It was: for 24
  of 26 photos tried (the user's six from a zoo, 18 of the 20 test photos). The rule was attention's box plus 18%
  on every side, grown to the picture's own shape, taken under 85% of the picture; Vision's box is where attention
  is a twentieth of its peak or more, which nearly always has a side of two thirds of the picture, and with the
  padding and the shape that's all of it.
- *What it's fitted to, and isn't.* One crop made by hand: a small bird low in a pen, cropped by its owner to
  x 0.071–0.881, y 0.074–0.929. The rule gives x 0.04–0.90, y 0.03–0.90: the two share 87% of what they cover
  (attention's box unpadded is within 2 to 4% of the hand crop on three sides; the fourth is the room under the
  bird, which Vision's box cuts off at the legs). Everything else is judgment looked at on the other 25: 20 of the
  26 get a crop, none cutting a subject Vision found; six are well framed, five of them filled by their subject
  (two cranes, a rock face, two bowls of fruit, a field of tulips, a circle) and one (a small monkey on a branch
  across the whole frame, which Vision takes for the subject) where a person would have cropped. Scenery with no
  subject is cropped to attention's box alone, which can cut a foreground (a harbor's near boats, the start of a
  path): a matter of taste, not held by any check.
- *The lab*: `scripts/smart-crop-lab.swift` (its top says how to build it) runs the rule over pictures and writes each
  with what was seen and the crop drawn on it, and the picture cropped beside it; `ref=` compares with a crop made
  by hand. `-extendTest -smartcrop <picture>…` prints what the app itself sees and answers (its crops' sides within
  2% of the picture of the lab's on the 22 compared: the six from the zoo decoded as HDR, and the 16 test photos).
  `AOK_SELFTEST_ONLY=smartcrop` runs the checks: the bird's numbers against the hand crop and against the rule
  before (kept in the check, to count what it gave), made cases with known answers, 2000 at random (in the
  picture, in the shape asked for, and with none cutting nothing seen and keeping four tenths: that last failed
  172 of them until long thin boxes were grown on their short side), and the 16 test photos through Vision (13
  get a crop; before, 2).

**Remove Shadows** is the editor's `.shadow` mode, `ObjectRemover.liftShadow` and the C engine in `Shadow.c`. Each lift
is a patch like a removal's, so it steps, saves and stacks as they do, and Strength is the patch's opacity. The engine
plans on a small copy of the picture (1024 pixels on its long side) and lays the plan on at full size: per channel
`log(out) = off + slope · log(in)`, with `off`, `slope` and how much of each pixel changes smooth enough to carry up from
the small copy, so the full picture's own detail is what's redrawn. Light is linear Display P3 floats throughout: an
iPhone's HDR photo decodes brighter than white, and its shade is lifted to that (a first version, fed bytes in the
picture's own PQ space, banded).

*Finding a shadow from a click* (on a grid of cells, 256 across) is tried two ways, then a third, a fourth and a fifth. By darkness: what's darker than the
picture's split in two and joined to the click is a first guess; the commonest step in log RGB between cells either
side of the guess's edge is the shadow's depth (counting only steps a shadow could make, every channel darker and
blue least, since shade is lit by the sky; a rock against the sky is no shadow's edge); the shadow is what's within
half that depth of the click's level and joined to it, less (in a deep shadow, of more than seven times) the dark
things its own edge shows to be lit, with what it encloses unless that's too bright to be a matte thing in shade (a
lamp; too bright for this picture, that is: an HDR photo's sunlit ground is brighter than white). That's exact on paving or a wall and fails
on a busy picture, where a white flower in shade is brighter than a dark one in sun. So, failing that, by color
(`split_by_color`): from the same kind of guess, each cell goes to the side whose colors it's more like, its
neighbors having a say, a few rounds over; and a cell in shade has its twin in the sun, the same color brighter by the
shadow's step, which keeps a dark thing in the sun from counting as shade where its brighter twin is nowhere. A shadow
found either way has to show itself before anything is lifted: the step across its refined edge every channel darker
and blue least, none many times deeper than another; four in ten of the pairs across the edge agreeing on that step;
the two sides' levels spread about as widely (the same things either side: dark rock against snow isn't); and half
its edge (six tenths, by color) the light's own. Otherwise the click is declined, and the user paints.

*A click neither way makes anything of is tried a third way*: by darkness again, taking the click at its word that
it's in shade (`find_shadow` with `by_color` 2). It's for a shadow on the ground at the foot of a wall that's in its
own shade, with dark animals lying in it: by darkness the wall is as dark as the ground and is in the shadow too, and
the ground beside the dark animals (and the white of a black and white face) is what "the dark things its own edge
shows to be lit" takes for lit, the click with it; by color the shade is most of the picture. Three things differ.
The level is the clicked surface's and not the one spot's (what the click is joined to within the first guess, cell
to cell while it changes little and keeps the click's hue; its upper quarter, and no more than a third of the depth
above the click): shaded ground is twice as dark by a wall as in the open. A part counted as lit that holds the
click, or lies beside the click's own part, is shade after all if its edge with the outside is the light's (the same
surface outside, brighter by the shadow's whole step, for thirty cells and half as many as are anything else's;
`edge_kind`): on made shadows a click in the sun showed four such cells at most. And a surface that only runs on out
of the found part is left out (`leave_what_runs_on`): where the found part's edge has no step across it and the
surface there isn't the clicked one (forty such cells, with thirty of the light's), the shadow's own edge must lie
inside, where that surface ends. It's followed inward from those cells while it changes little, not into what's more
the click's color than its own, and parted from the rest by the cheapest line (`iv_grid_cut`, the cut Stitch's seams
use: a cell followed costs something to keep, a cell more the click's color as much to leave, parting two neighbors
more the more alike they are), unless most of the clicked surface would go with it. Where what's left out meets what
stays isn't the light's edge: it's no evidence for the shadow or against it, has no soft part, is refined by where
the color changes (the two sides can be as dark as each other), and the lift keeps to its own side of it. All of it
only in a deep shadow, of seven to thirty times (a shallow one's soft edge looks like a surface running on, and
nothing lit by the sky is darker than thirty), only when one of the last two steps changed what was found, and never
for more than two fifths of the picture; then it has to show itself as any other. It's only tried where the first
two ways find nothing: on 880 clicks over 44 pictures (the demos, twelve with made shadows, sixteen of the
user's) the third way changed four, all on the photo it was made for. What it can't tell: a patch of the wall that's
the ground's color and touches the ground goes with the ground (it comes out lit), and the edge it parts a surface
at is good to a cell, so a narrow strip of shaded ground can stay dark along a wall's foot.

*What none of the three makes anything of is tried a fourth way: on the clicked surface alone* (`by_color` 3,
`shade_on_surface`). It's for an arm's shadow on a gray shirt in a selfie by a pool, which wasn't found wherever it
was clicked: dark hair, a black top, a cap, dark glasses and the trees behind are all darker than the picture's middle
and joined to it, so the first two ways took them for the shadow too, and their edges, rightly, showed it to be none;
and the third is only for shadows deeper than seven times, and this one is four. On the shirt itself nothing could be
plainer (97 pairs in 100 agree). So: the clicked surface is what's joined to the click and of its hue, or of the hue
it has in the sun (`clicked_surface`: the shade is bluer, so from the click's hue to a little redder); the shadow on
it is what's darker than the level whose outline has the steepest step, within that surface (`under_steepest`: of 56
levels, the highest at which the step peaks at four fifths of the steepest or more, then up from there while it's
within a twentieth of that peak, so the soft edge is inside), and up to six cells of its folds, up to thirteen times
darker still (`into_folds`: a sleeve's side, left out, was a black rim along it; a fold darkens by degrees, so a drop
of more than three times within two cells ends it: a black strap or tie of the shade's hue); both again by the hue of what was
found, which is surer than one spot's; and where the click itself comes to nothing (on a strand of hair, a seam, a
button), from four cells to each side of it. All that isn't the surface is `apart`: the pairs, the soft edge, the
light's own share of the edge and what "sunlit" means are taken from the surface only. For that it has to show more
than the other ways: a step of twice to seven times, three pairs in four agreeing, five eighths of its edge the
light's, and no more than a quarter of the picture.

*What's lifted on one surface is held to what that surface is in the sun* (`sunlit_surface`, and the end of
`apply_row`). The first version found that arm's shadow and lifted it badly, which only showed at full size: the JPEG's
blocks of color, not to be seen in the shade, came out yellow, pink and blue; a pale, ragged line ran along the beard;
the shadow's edge stayed as a yellowish seam. What's done, in logs:

- **Its hue.** The surface's hue in the sun is known, near by and overall. What's lifted is taken towards it, all but
  as much of the difference as the sunlit side has itself (`speckle`: how unlike in hue pixels a little apart are, on
  each side, across and down; 0.38 of it is kept on that photo, never under a tenth). A pattern's own colors, faint
  stripes or checks, count on both sides (how far the sunlit side's pixels are from its hue, less 0.02, what that
  plain shirt has): without that they were taken for speckle, and lost up to nine tenths of their color. Now a pattern
  of 0.15 in log red over green, or more, keeps nearly what it did without any of this; one of 0.10, hardly to be seen, about
  four fifths of that. What's further off than the shade's speckle reaches (five times it, from 0.08 to 0.16, to twice that) keeps
  its own color, a print or a hair. In the soft edge no color ends further off than it was: a
  hair's tip in the sun already isn't in the shade's blue, and with that taken off it was yellow.
- **How bright.** Up to a tenth above the surface's 98th percentile along the shadow's whole edge (one figure, not one
  for each place), and up to a fifth past that in log, by degrees; beside another thing, up to the lifted
  surface's level there and what its brighter parts are above that (`above`: stripes, the ridges of folds). A spot of sun in the shadow isn't bleached by it, and nothing is made darker than it was. It's
  the mean of the three logs that's compared, as that figure is: by luminance, which it first was, yellow, orange,
  lime and red shirts were held to between half and three quarters of what they are.
- **Beside another thing** a pixel is the surface as far as its lifted hue and level (with `above`) say so (over a few pixels
  together), and otherwise isn't lifted: a beard's hairs over the shirt.
- **The soft edge.** What's averaged along it is how far each pixel is from the sun's level to the shade's *there*, not
  its level, and over a short stretch (three quarters of a cell). A sleeve is far darker round its side than in front;
  brought to one level, its front was brighter than the sun and the sunlit cloth beside it darkened. A strip of shade
  too narrow to have an inner side is given the whole step. (That's an assumption, so it isn't counted as the light's
  own edge. Counted, it let ten things be lifted that weren't shadows, hair, a jacket, a glass roof.)

Two things to judge such a lift by: the picture at full size and twice that, beside the sunlit part of the same
surface; and numbers for the same patches in sun and shade (level, hue, how speckled the color is). On that photo the
lifted shirt's level is 0.50 to 0.51 beside 0.47 to 0.53 in the sun, its hue within 0.02, its speckle 0.009 to 0.011
beside 0.003 to 0.005 (it was 0.02 to 0.026). What's left: a spot of sun inside the shadow shows as a small pale patch, a
faint grayer band where the shadow's lower edge crosses a fold, and the sleeve's far side is darker than its front.

It's also tried, over a first way that did find something, when the sunlit side of that was several things with none
of them half of it: a shadow across a shirt and the bare arm on it taught the lift a mix of the two, and the shirt
came out orange. The surface's own lift is taken instead when it makes the shirt another hue (a fifth in log RGB,
`hue_apart`), and otherwise the first stands. (Made pictures of a shirt and an arm come out right the first way, so no
check covers this rule: it was judged on that photo.) And when the first find only just passed (under three pairs in
four agreeing, and under three quarters of its edge the light's), the surface's is taken if there's hardly a doubt
about it (95 in 100, nine tenths). On the photo that's one click among the 113; of 354 such weak finds on the pictures
below, four change (a post beside a cat: the cat is left alone).

What it can't tell: something of the surface's own color that touches it, gray hair on a gray shirt, is the surface,
and comes out lit with the shadow. A print is part of it inside the shadow only: one the shadow's edge crosses is
another thing and stays dark, a small pale one there comes out somewhat dim, and so does a white print on a gray shirt
(0.62 where 0.85 is right), held to the shirt's own brightness. A black strap of the shade's hue that's out of focus,
its edge spread over a dozen pixels of the small copy or more, can't be told from a fold, and a few hundredths of it are
lit (a tenth, at forty).

*What none of the four makes anything of is tried a fifth way: by its edge* (`by_color` 4, `shade_by_edge`; the user's
report of 2026-12-29). With that shirt lifted, the rest of the same shadow, on the man's upper arm, his forearm and his
cheek and beard, still wasn't found by a click, and painting it gave a poor lift. A bare arm is round: its side turned
from the sun is as dark as the shade in front, and it ends in black cloth, so no level or hue parts the shadow from the rest.
What does is its edge, as an eye does it: a shadow is the dark side of its edge.

- **Patches.** The picture is parted wherever its color or level steps sharply (`patches_of`, tried at three thresholds);
  parts of the same shade that touch are joined (`join_alike`). A patch that runs into another thing along a soft
  stretch is parted again by whether it's joined and alike (`part_by_light`: a sunlit cheek and the shirt).
- **The shadow** is the clicked patch if a brighter one beside it is the same thing in the sun (`sun_beside`): enough steps
  between them are what light makes (every channel, blue least), at least half of all the steps between those two. A
  click in a patch too big to be it goes to the nearest one like the clicked spot. Painted, it's the patch most of
  which is painted.
- **What tells it from a dark thing before a bright one,** whose pairs agree just as well: a drawn cap over a face was
  "lifted" to skin, and so were a ship against the sea and the sea against the sky. On 3,708 clicks over 103 pictures and
  601 on 43 faces these part them: the edge takes at most 0.55 of its step in two pixels (the shadows 0.35 to 0.47, a
  cap 1.13); the step is at most nine times; no channel's step is over 0.28 of the mean step more than another's; at least
  a seventh of the patch's outline is that edge; and blue's step is less than red's by a twentieth of the mean or more,
  as shade is lit by the sky (the arms, the cheek and the walls 0.10 to 0.19). Without the last, faces in even light
  indoors, whose sides are as dark with an edge as soft, came out pink all over or in blotches.
- **What it leaves alone.** A spot of sun inside the shadow stays as it is, and a click on the sunlit side finds nothing.
- **Lifting it** is one step per channel for the whole patch, not a curve; darker patches between it and the sun are lifted
  with it (`deeper_shade`), and at a border with another thing each pixel goes by its color (`edge_of_patch`). Growing
  into the soft edge goes by the shade right beside, not by the patch's middle level: a round arm's sunlit skin near its
  dark rim is as dark as that, and a piece of it was lifted. The same from a darker patch: from the dark gap
  between two arms it ran on over the other arm. And a pixel between the shade and another thing is never made brighter
  than both. On a face, what's redder than the shaded skin and
  as red as in the sun already is a lip that ran on out of the shadow: lifted again, it glowed. (Any channel, on any
  thing, left dark outlines round branches' shadows on a wall.)
- **On a face** the part worked on is Vision's rectangle and as much again, and that moves by a few pixels when something
  else in the photo has been lifted. The cheek was found from the first click and not after the arm's had been: 896
  pixels across is where cells went from three pixels to four, and the pairs left were 18 where a slightly smaller part
  had 200. So the cells are the nearest size to 280 across, then the next (`by_color` 5, 6), and the pairs keep half as
  far from other things. A result on one framing says nothing: 64 framings, and the least number of pairs in any
  (238 now), do.
- **At full size** nothing is left to lift by past the end of the soft edge, or it comes in between the copy's pixels as a
  light line; the self-test looks for it on a picture twice the copy's size.
- **When it's preferred.** An earlier way's find stands unless its sunlit side was several things, and this one has hardly
  a doubt (pairs 0.95, edge 0.85) or that mix made the shadow more than twenty times darker than the sun, which none
  is by day. What was painted is tried so when its pairs agree under three times in four, and
  taken if it covers 0.78 of the painted cells as dark: an arm painted roughly is 0.85 to all of them, one of two things
  the paint follows 0.7, and what the paint alone gave lifts both. On a face
  (`iv_shadow_plan_make_close`, on the close-up the face's own way uses) it's tried before the face's way for paint,
  and after it for a click: the face's way is for skin, and lifts a beard to a flat brown.

Of those 3,708 clicks, against 1.17.4: none lost, 11 new, 9 found this way that were found another (on a wall, where the
old lift was pink or bleached the whole picture, and that forearm); every other find the same to the byte. About four of
the new ones aren't clearly shadows (a strip of sea, a cap under a sail, a coat, a cabin's window), and lift only what was
clicked. What it leaves: a gray beard's strip right beside a gray shirt, the thin tail of a shadow narrower than a few
cells, a beard painted together with the cheek if it's told apart from it (it takes a second stroke), and faces under some 600 pixels across with as much
again round them, where it's found at some framings only. At twice full size the border of what was lifted can be seen on a beard.

Measured on 103 pictures (16 demos, 87 of the user's), 36 clicks each: of the 2,934 clicks that lifted nothing, 22 now
lift something, on 17 pictures. About half are shadows (a tram's on the street, branches' on a wall, the shirt's); the others
are mostly dark things with a sunlit twin beside them (rock on a snowy mountain, a hillside behind a city), and are
undone with ⌘Z. Of the 739 that lifted something before, seven changed, all by the two rules above. On the photo it
was made for, 108 of 113 clicks across the shadow find it; the five that don't are at its rim or under hair.

*Shade beside a thin sunlit thing* (the third way only). Step 1 counts the cells beside anything sunlit as sunlit, two
cells out. Round a wide thing the edge's own search (below) gets that margin back; beside a thing under three cells
across, an animal's horns reaching up out of the shadow, a rail, it didn't, and between two of them the margins meet:
a strip of ground as dark as the rest stayed dark. So a cell as dark as the click's shade (under 1.3 times its
level), within five cells of the shadow, with a thin sunlit thing within three cells on one side and another,
or the shadow, within three on the opposite side (along any of four axes: `runs_to`), joins the shadow. Thin is what
an opening by one cell removes from the sunlit cells, and it has to be thin: a black stripe across a sunlit head,
pale fur either side of it, is as dark as the shade and as near the shadow, and with any sunlit thing counting it was
lifted 33 levels on the self-test's scene. Where a surface was left out, a cell goes to whichever of it and the
shadow is nearer, the surface also at one cell more: where two horns cross a wall's foot there's nothing else to say
where the wall ends between them, and a strip of shade can stay dark there. For the first two ways the rule (then only
between two sunlit things, of any width) changed 35 of the 880 clicks, 11 of them from a lift to none or back, and
was left out.

*What's painted* is taken at its word, with one correction. A shadow circled, or painted with a broad brush, has
sunlit ground inside the paint, and the engine only looks for the true edge within 16 pixels of where it's told. So
if the painted edge isn't the light's own for half its length, the paint is trimmed: its middle is surely shade, what
lies just outside it surely isn't this shadow, and the cells between go to the one whose colors they're more like,
the deeper in the paint the likelier shade. The trimmed one is used if more of its edge is the light's own.

*The plan.* The edge is found again pixel by pixel, and points a little inside it are paired with points straight
across, outside: the same surface in shade and in sun. The pairs whose step is the shadow's own color give, per
channel, a curve of what each level of shade becomes in sun (never falling, never steeper than a plain brightening),
one figure for how much flatter the sunlit side's texture is, and what the curves leave over near each sample (a
wall's shade is shallower than the ground's). The soft edge is brought to the sunlit side's level distance by distance
from the edge, so no line is left where it ran. Not every edge of the shadow's color is the light's, though: a sunlit
thing reaching into the shadow (an animal's head, a post) has an outline against the shade behind it that's as deep
a step. Brought level, the ground in a band round it took the thing's level and color and the thing was lit twice
(1.12.0, on a pale antelope's head against shaded sand: a gray border 190 pixels wide at full size). Two things
together tell such an outline: the sunlit side is only a patch (it doesn't survive shrinking by three soft-edge
halves, about 72 pixels across at 1024), and the step is sharp (its height over its steepest slope, in linear light,
under 3.5 pixels: 1 to 2.8 along that head, 4.5 to 7 where the shadow's real edge crossed the animal's shoulder),
decided a stretch of edge at a time. There the edge is a plain one, lifted up to and nothing beyond. Either test
alone was wrong: the patch alone drew a hard line across the shoulder, and telling by the two sides' colors or
spreads overlapped with real edges. A plain edge's ramp is three pixels either side of an edge that sits a pixel or
so to the shade's side of a sharp outline, so a thin dark line stays along it (a crisper ramp there was tried and
made real shadow edges worse on the made-shadow pictures, 31 levels to 39 where it differed). On those pictures the
outline rule itself is about even (36 to 34 where it differs). A patch painted in the middle of a shadow has no edge to learn from,
and uses what an earlier lift in the picture learned (`transfer`, which the editor keeps with its steps while the
tool is open, so a lift taken back takes what it taught with it). So does a thing standing in a shadow that's
already been lifted round it (a person, a post), painted over: its edge is the thing against the lifted ground, one
color against another, and learning from that turned a blue post the paving's color. `liftShadow` sees that case
(most of what lies just outside the paint was made much brighter by the changes so far) and asks for a borrowed
lift (`have_transfer` 2): the paint trimmed to the dark thing in it, lifted by the earlier curves, with no soft edge.

*Part of a shadow painted over* has an edge that runs through the shade where the paint stops, the same either side.
There's no step there, so the depth is taken from the part of the edge that has one (a tenth of it is enough: with
the whole edge counted, half a shadow painted came out half as deep, or was refused), and the edge is left where it
was painted there instead of being moved to wherever the picture's own darker and lighter things would put it. The
next piece, painted against the first, has lifted shade along one side and sunlit ground along the rest, and learns
from the rest as usual. What the paint encloses counts as painted (a ring round a shadow means the shadow), and in
this tool the editor fills a closed stroke that encloses three tenths of what it paints, where Remove Objects asks
for all of it: with the brush as broad as it starts, a loop round a modest shadow painted more than it enclosed,
and only the ring was lifted.

*The light inside a shadow isn't the same all over.* Deep in one, less of the sky and of the sunlit ground reaches
the shade than at its edge, where the curves are learned; on the photo the tool was built for (a square in Lisbon),
paving lifted by them came out right beside the edge and, halfway across the picture from it, a fifth too green and
two fifths too blue against the sunlit paving. So where one surface makes up at least half of the sunlit side of the samples (its
commonest color: paving, grass, sand, a wall; and there are 200 samples or more), that surface is followed across
the shadow: wherever it shows, lifted,
it should be the color it is in the sun, and what it's off by there, averaged wide (a tenth of the picture, twice),
is taken off everything near, since it's the light that drifted and it lit the things standing there too. It fades
in over twice the soft edge's width from the edge, and is capped at a factor of two. A busy edge has no one surface
to follow and is left as it was. On shadows made with one depth all over it changes next to nothing, as it should.

*Trying it.* `-extendTest -castShadow <image> <out> [depth]` lays a shadow across a photo, and `-extendTest -liftShadow
<image> <out.png> <x> <y> [hdr] [work=<file>]` clicks one and says how sure the engine was. `scripts/shadow-lab.c` is the
engine on its own (its top says how to build it), on a BMP or on the small copy `work=` wrote (give that file a name
ending in `.f32`: the lab goes by it), which is what the app really gives it: on a picture near a threshold, a BMP scaled by `sips` and the app's own copy can go different ways.
`IV_SHADOW_TRACE=1` says what it found on the way, `IV_SHADOW_WAY=0|1|2` tries one way only, `IV_SHADOW_DUMP=<path>`
writes what each way found, `IV_SHADOW_NODRIFT=1` leaves the shade's light as the edge has it, and
`IV_SHADOW_EXPOSURE=0.45` darkens what the lab writes, to look at an HDR photo's copy. Two things learned setting the thresholds: judge it on shadows cast in the engine's own
light (a shadow multiplied in in sRGB's linear light isn't one step per channel in P3 for saturated colors, and pairs
across it then disagree, which a real shadow's don't); and count false alarms as well as finds (144 clicks on the demo
photos, which have no cast shadow, lift something in 9, most of them real shade in Waterfall). Known limits: a click
takes dark things standing in the sun next to a shadow (Autumn Path's trunks) for part of it, and declines some busy
pictures a person reads at once (Tulip Field); painting does both.

*A shadow across a face* is found another way (`face_plan`, behind `iv_shadow_plan_make_face`), because nothing above
holds on a face: the shadow's edge is soft in one place and hard in another, glasses, hair and a beard lie in it, and
the shade may be redder than the sun's side (lit by a wall) as easily as bluer. But skin is one surface in two lights.

- **Finding the face** (`ObjectRemover.face(in:at:painted:)`, `liftFaceShadow`). Vision gives the faces with their eyes,
  mouth and outline (`VisionServices.facesWithEyes`), on a copy of the picture 1280 pixels at most; in a bigger
  picture, if no face is at the point, on the 2560-pixel part round the point as well (a small face in a
  48-megapixel photo is a few dozen pixels in the first copy). The face taken is the one whose box, a little
  enlarged, holds the click (or the middle of the paint, if the paint isn't much bigger than the face), 96 pixels
  across or more. Without both eyes the face plan isn't tried (a dark lens can't be told from deep shade), and the
  face is treated as one whose plan declined. The engine is given
  the face as an ellipse with its eyes and mouth, which fix the face's own across and down: a head is as often tilted
  as not, and a picture may be on its side. The ellipse is the box's, but across the face it runs from cheek to cheek
  by Vision's outline of the face (`faceContour`), and down to the chin: on a face seen from one side the box sits
  over the features and the near cheek and temple are well outside it. The engine plans on a copy of the part round
  that ellipse (2.4 times the face, 1024 pixels at most). **If the point is on the face (in that ellipse, or a
  little outside) and the face plan declines, the ordinary planner is held back** (it takes dark glasses or a head
  of hair for a shadow there; the errors are `noFaceShadow` and `noFaceShadowPainted`). It still runs for a click,
  but its shadow counts only if it's four times the face's box and more (a person standing in a building's shadow);
  for paint, only if an earlier lift has learned this picture's shade (a face left dark in a shadow already lifted),
  or if the paint's bounds are under a quarter of the face's box (a nose's shadow), which the ordinary planner does
  well. A point near a face but not on it, a face under 96 pixels, one Vision doesn't find, and paint much bigger
  than the face all go the ordinary way as before.
- **The two colors.** From the skin at the click (under paint: the darker half of the painted skin), the sun's color
  is the commonest skin clearly brighter and of a related hue, or the click's own; the shade's is the commonest skin
  0.9 to 2.4 under that in log light, or the commonest 0.7 to 0.9 under it if that's far the commoner (a shallow
  shadow, with only hair for anything deeper). Not round the eyes, where the commonest dark thing may be a pair of
  lenses. The hue windows are wide both ways: shade is redder than the sun's side on skin lit by a wall, bluer under
  an open sky. **Paint says** the shade is under it and the sun outside it, unless the whole face is painted (which
  says no more than a click): the sun's color is looked for outside the paint first, the shade's inside it, down to
  0.4 under. The step has to be a shadow's (0.8 or more in every channel, none under 0.55 of the deepest: a flushed
  cheek is darker in green and blue and hardly in red; under paint 0.3 and 0.45 will do). If the click's own color
  stood for the sun's and a good deal of warm skin is much brighter, it declines (the sun's side wasn't known for
  skin, and what would pass for the shade is something darker).
- **Parting sun from shade.** Sunlit skin is of many levels itself, so the two sides part at the least common level
  of skin between the two colors, and only if that gap is real: under 1/2.3 as common as the less common side (a
  softly lit face with a bright middle and darker sides comes to about a half). The sun's color is then taken again
  as the middle color of the sun's side, and the gap judged a second time from that, so the verdict depends less on
  where the click was. A face with no such gap is declined on a click; painted, the paint is the shade and the rest
  the sun. A painted face with no gap, or with no shade outside the paint, has to pass one more test, that what's
  painted is darker than the sunlit skin as shade is (0.35 to 2.1 in log light): hair painted over on an evenly lit
  face is darker than that, and sunlit skin painted over isn't darker at all.
- **Skin.** A pixel is skin if its hue is what skin that bright would have: between what the two lights mixed would
  give and the shade's own hue (a camera clips sunlit skin pale, so skin half in the sun is nearer the shade's hue
  than the mix says). Much darker than the commonest shade, it's skin only where the skin near it is in shade (grown outward a
  fifth of the face's half width at a time, four times: under a hat's brim deep shade is a broad band), inside the
  face, and not round an eye: next to sunlit skin that's hair, and round an eye it may be a lens. Round an eye that
  isn't known for bare, what's under half the shade's own level isn't skin whatever its hue.
- **Eyes.** Three verdicts, from how much of what's round an eye (an ellipse a lens would fill) is skin about as
  bright as the skin a little farther off. *Bare*: half of it and more, with skin along the line through the eye out
  to where a lens's sides would be; everything round a bare eye goes with the skin. *Behind a lens*: under a fifth
  to a third of it; there only what's surely skin is raised, and nothing under half the shade's own level counts as
  skin. *Not to be told* (between the two: a bare eye deep in a shadow, a narrow lens): what the skin encloses is
  raised, as elsewhere, which fills a bare eye and lifts a narrow lens partly. Both sample faces' sunglasses read as
  lenses; the made portraits' eyes mostly as bare.
- **The lift** is of levels. The skin's level and color at large is smoothed over a quarter of the face's half width
  among skin of about its own level (a bilateral grid: levels 0.5 apart in log light, each blurred alone, numerator and
  weight summed before dividing), so a shadow's edge stays an edge while the face's modelling and texture ride on it
  and are kept. That level is raised to three quarters of the level of sunlit skin near it (skin well on the sun's
  side, not just over the parting), and takes the hue the face's own skin has at that level. Only where a good share
  of the skin nearby is in shade (a cheek turning out of sight keeps its darkening), or under paint.
- **What isn't skin** goes with the skin round it, never past the sunlit level: inside a closing of the skin by a
  seventh of the face's half width (brows, an eye, the rims of glasses; a dark lens of the usual size and a beard
  are too big), in the mouth (an ellipse round Vision's lips), and round a bare eye. What's raised much and redder than skin comes out near skin's hue (the band along a shadow's edge on skin
  is very red, light through the skin, and would glow); an eye's blue and its white keep theirs. The reach is 1.3
  ellipses, less under the chin.
- **It declines** unless a quarter of the face's middle is skin, a seventh of that in the sun, an eighth in shade (a
  quarter of the painted skin, under paint), and a twentieth of the face would be raised by a quarter or more (a
  fifth of what the paint reaches).

How it was judged, and what it can't do. The photo it was built for (two people in hard sun, both in sunglasses) is
the user's and isn't in the repository. For faces of other kinds, portraits of nobody were made with New Image
(`-extendTest -create "close-up portrait of …"`), the app's own working copy of each written out
(`-liftShadow … work=<file.f32>`, with `AOK_SHADOW_TRACE=1` for the ellipse, eyes and mouth), and known shadows cast
on those copies in the engine's own light (a cap's brim, one side, the lower face, a bar, dapples; hard and soft
edges; three depths), lifted in the lab, and measured against the copy before the shadow: how far the shaded skin
came up, how evenly, whether eyes and lips came with it, and what changed on the sunlit side. That board found what
the first version did wrong on any face but the two it was built on: bare eyes and lips left dark, the sunlit side
judged too narrowly and lifted, the face flattened to one level, portraits with no shadow lifted (six of nine).
On the three evenly lit portraits (sixty shadows) the shaded skin now ends 0.21 from its mark in log light where it
ended 0.46, eyes, lips and brows 0.33 where they ended 0.73, and all nine portraits without a shadow are declined;
it takes 38 of the sixty where the first took 54, the soft and dappled ones being the ones left. Honest limits now:
a face softly lit, with a bright middle and darker sides, has no gap between sun and shade and needs painting, and
painted it comes out partly lifted; lifted skin is flatter and less vivid than sunlit skin; a line can stay where a
hard edge ran; the lift ends at the face's edge, so an ear or a neck beyond stays in shade; a shadow painted in
pieces comes out in steps (a piece already lifted counts as sunlit skin for the next, at three quarters); hair in the
same shadow against the skin, hair of the very color of the face's shaded skin (in the sun too: nothing in its color
tells it from skin in shade), and something skin-colored beside the face, can come up with it; a bare eye under
heavy makeup or a fringe isn't known for bare and can stay dark; narrow dark glasses in a shadow are lifted partly;
shade more than 2.4 in log light under the sun's side (eleven times darker) isn't looked for. Two independent reviews of the code on a made face,
varying one thing at a time, found most of what the rules above now guard against; their drivers weren't kept. On
forty family portraits with no shadow to speak of it declines every face. To try it: `-extendTest -liftShadow` with a
point on a face (its output says "a face"; `paint=<radius>` paints a disc there instead), and in the lab
`IV_SHADOW_FACE=cx,cy,rx,ry,x,y,x,y,x,y` on the copy `work=` wrote, with `IV_SHADOW_DUMP=<path>` for the planner's
maps (skin, shade, sun, protect, within, support, up). The self-test's face checks run the engine on a made face
(dark glasses, narrow ones, or bare eyes; a redder, a bluer and a shallow shadow; paint over the whole face, a piece
of the shade, the hair, sunlit skin; a face on its side); finding the face is Vision's
part and isn't covered there.

The **Reflection** way (the editor's `selectsReflection`, `PrefKey.reflectionSelects`) is `ObjectRemover.liftReflection`
(`Fill/ReflectionLift.swift`), with no model: the selection is the reflection itself (a click found by Vision as Remove
Objects finds an object, or a soft stroke). Over the selection and a margin, in linear light, with smoothing σ of 0.3% of
the picture's long side (at least 2 pixels), worked at a scale where σ is 4 pixels when it's more (long sides over 1,333): the photo's blur over the selection, less the blur of what's
round it carried in across it (push-pull), is the reflection, capped by the smoothed local minimum (radius 1.5 σ) so a
bright thing under it isn't left black. That's subtracted at full size by `takingOff`, shared with DSIT's path.
Blurs and the minimum are vImage (`Planes`), as the Debug build's plain Swift loops took 11 s. Tried and not taken
(`build/reflection-lab/tools/liftlab.py`): measuring by the darkest light alone (keeps a bright boat, leaves most of a
reflected shirt), and capping by a wider minimum (the same trade). Its limit is that: a bright thing under the
selection, or crossing its edge, is taken for reflection. `-extendTest -liftReflection <image> <mask.png> <out.png>
[hdr]` runs it; the `reflection` group (needing no model) checks known answers over the harbor's water at 768 pixels
and, worked smaller, at 2048 cut off by the bottom edge, one over bright houses that fails without the cap, the fill
known from one side only (the coarsest level once left cells at 0 there), and that a whole-picture selection is declined.

**Remove Reflections** is the editor's `.reflection` mode and `ObjectRemover.removeReflections` (`Fill/Reflections.swift`).
A stroke (or Whole Picture) is a soft mask. The model sees the mask's bounds with a tenth of their size round them, at
least 512 px a side (moved inward at the picture's edge, not cut short), scaled to fit 768 and mirrored out to the
square, in sRGB: the light is drawn as floats in extended linear sRGB and encoded here, cut off at white, since drawn
straight into sRGB Core Image tone-maps an HDR photo (see the Extend HDR notes) and the reflection was measured on a
picture dimmer than the one it's taken off (the bakery photo read as HDR: a mean of 105.8 straight, 116.7 as light).
What it took away, `max(0, seen − clean)` in linear light (a reflection only adds light, so nothing the
model brightened or recolored is kept), is scaled back up as an opaque float layer (Core Image's blend modes mix by
the layer's alpha) and subtracted from the full-size source with `CISubtractBlendMode`; the result, covered by the mask,
is an ordinary patch (`Removal`), so Strength, undo, Done's copy and saving work as for Remove Shadows. Working only
where painted is deliberate: on the trial photos without glass DSIT lightened a sharp shadow and stripped distance haze,
and it darkens a little overall. The 768 model was kept over a 1024 conversion, which took twice as long and left more
of a reflected hand. Peak memory on a 48-megapixel photo is about 3 GB, mostly the photo. *Trying it:*
`-extendTest -reflections <image> <out.png> [x y w h] [hdr]` runs it on the whole picture or a soft-edged rectangle
(normalized, top-left origin). The self-test's `reflection` group checks the layer, the context area, a known answer
(Harbor Village behind glass reflecting a quarter of Rainy Street's light, mirrored and soft: about 19 dB to 26 dB on
the whole picture), half the picture painted (the other half unchanged), and Done's stacked copy; without the model
only the first two run. It runs in the full self-test too. Not covered by a check: HDR photos (measured by hand with
`AOK_REFLECTION_TRACE=1`, which prints the model's input both ways). Not changed: like the other patch tools, a
step's patch is 8-bit in the photo's own space, which for Whole Picture on an HDR photo is the whole frame in 8-bit PQ.

**Fix Blur** (`Imaging/Sharpen.swift`, `Views/Sheets/FixBlurSheet.swift`). Restormer (Out of Focus or Camera Shake)
runs over the whole picture in 384 × 384 tiles that overlap by 48 px and fade into each other; a tile that comes back
far from its input keeps the original. Then `keepColors` puts each part's average color (4 × 4 blocks, three box blurs
of 7 blocks: about 14 px each side) back to the original's, keeping the model's detail on it, and fades back to the
original where the model moved that average by more than `colorDrift` (12 of 255; all of it at 24). Restormer is
trained on ordinary street scenes: on saturated magenta, Camera Shake gave red with an 8-px grid, the same at full
precision everywhere (so not the fp16 problem below), and Out of Focus shifted whole crops' level by about 9 of 255.
On hand-blurred crops of 10 sharp photos (known answers), the app with this against the app without, PSNR against the original: Out of Focus closer in all
20 runs (+1.8 dB on average, up to +5.8), Camera Shake closer in 13 and further in 4 by at most 0.07 dB. A
second pass of the model over its own result was tried (2026-12-09) and dropped: it moved 38 of those 40 results
further from the original, adding edge contrast and grain in smooth areas, not detail. When the preview is hardly
sharper than its spot (`BlurFixer.sharpening`: the ratio of mean luma-Laplacian, with the Strength blend taken out,
below `littleSharpening`, 1.05), the After pane says there was little blur to take out (2026-12-10: the user's
album cover, soft glow artwork, looked the same before and after; Out of Focus left its title at 0.80 of its edges,
Camera Shake at 1.00). Measured on 448-px spots: test photos blurred on purpose 1.56–3.14 (Out of Focus) and
1.08–1.32 (Camera Shake), so none says it; sharp photos 0.85–1.76 and 0.98–1.15; three of the user's phone photos
1.00–1.27. It can't tell detail from damage: on the middle of that cover Out of Focus scored 1.48 by painting dark
blotches into the smooth saturated gradient. Pictures to make the "little blur" case with the models were tried and
don't: blurred far past rescue, the models add a lot to faint edges as a share of them; halved then doubled, they
really sharpen it.

Those blotches (2026-12-19) are Restormer's own, in fp32 as in fp16, and come only from colors: the same tile given
its brightness alone (Rec. 709 luma in all three channels) came back clean, and so did the fox's fur and the
hummingbird's flowers it roughened. Its attention is across channels over the whole tile, so a tile's colors steer
what it adds. But seeing colors it sharpens better (about 1 dB closer to the sharp original on hand-blurred photos).
So a tile whose change goes far beyond its own detail runs again on its brightness (`needsSecondOpinion`, below),
the brightness run's change is added to each of the picture's colors alike (`addBrightness`), and `secondOpinion`
takes it where the colors' run changed the brightness far more than it did: local RMS change against the original's
luma (box reach 4), `(colors − 1) / (brightness + 1)`, from 1.2 (all the colors' run) to 2.0 (all the brightness run),
softened twice with a box of reach 3. Other tiles' second picture is the first, so they keep the colors' run. Every
tile run twice, against the colors' run alone, PSNR to the sharp original on six photos blurred by 4 and 7 px and on
the sharp ones: closer in 15 of 18 (by up to 4.4 dB: the hummingbird, sharp), further in 3 by at most 0.40 dB; the
cover's blotched square went from 7.61 to 1.19 RMS from the brightness-only result.

Which tiles run twice. 1.16.0 ran a tile again where its brightness change (less its local level, local RMS over about
9 px) passed 8 levels on more than 1% of it: within 0.15 dB of every tile twice, but a photo the model rewrites
everywhere runs nearly every tile twice, and the user's 48-megapixel HDR photo took 225 → 439 s (386 of 432 tiles).
Raising that bar (simulated from every-tile runs, each tile's share past 6–24 levels recorded; `barsim`, within 0.1 dB
of real runs) brought the cover's blotches back at 10 levels and fully at 12 while that photo still ran 354 of 432
tiles twice: blotches are a small change, and a detailed photo's real sharpening is a large one. So the test now
weighs the change against the picture's own detail (`secondOpinionTest`): where the change is past 4 levels and past
2 × (the input's detail + 1) (its local RMS from a mean of two box blurs of reach 7, over reach 4), on more than
0.5% of the tile. Real runs: that 48-megapixel photo runs 2 of 432 tiles twice, in the same time as the colors' run
alone (324 against 334 s back to back); the cover's square stays at 1.19; the 18 known answers come out +0.89 dB over
the colors' run alone on average (1.16.0's: +1.26), all the large gains kept (the hummingbird +2.3 and +4.0, the fox
+3.3), what's given up being mostly on the sharp photos, where the second run had kept Out of Focus from overdoing
them (Sunflowers 2.1 dB, the others 0.8–1.3), now back to about 1.15's. Of the candidates tried (change floors 4, 6, 8; ratios
1.5–6; shares 0.2–5%: `detailsim`), this kept the cover and gave the most for the fewest tiles. The test is measured in
sRGB whatever the picture's space: an HDR photo reaches `deblur` as 8-bit PQ, where the same change is two to four
times fewer levels (blotches 10 deep pass on 15% of a picture in sRGB, 8% through PQ and back, none read as PQ: a self-test check, with
one for a detailed picture sharpened hard, which must run once).
`AOK_BLUR_COLOR=1` (the colors' run only, as before 1.16), `AOK_BLUR_BRIGHTNESS=1` (the brightness run only) and
`AOK_BLUR_EVERY_TILE=1` (every tile twice) compare in Debug; `-fixBlur` prints the tiles run twice and the share taken
from the brightness run. In Debug, `-fixBlur` also writes `<out>.tiles.txt`: each tile's place and its share past the test, then past 6–24
levels. Lab tools in `build/blur-lab` (not in git): `detailsim` and `barsim2` score tile tests from every-tile runs,
`barsim` plain bars, `tilegate` the first threshold, `fuse` and `tiles` the rule. For faces, Vision's landmarks (eyes, nose, mouth corners) are fitted to GFPGAN's
512 × 512 template with a least-squares similarity transform; the restored face is mapped back and blended in with soft
edges, as much as the strength says.

Conversions are checked against the original PyTorch models: LaMa and GFPGAN must run in full precision (half
precision gives noise or a flat color), Restormer is fine in half precision on the GPU but not on the Neural Engine, so
`ImageModel` runs on CPU and GPU. NAFNet was tried for camera shake and dropped (colored noise on some pictures, even
in its own code).

## How Stitch Pictures works

`Imaging/Stitch/` (`Stitch.c`, `StitchCut.c`, `Stitch.swift`, `StitchFill.swift`, `StitchDetail.c`), `Views/Sheets/StitchSheet.swift`,
`Model/ViewerModel+Stitch.swift`. No model and no outside library: it runs on Intel and macOS 15.

**Why not Vision.** `VNHomographicImageRegistrationRequest` is exact (under 0.2 px) only while two frames differ by up
to about 2% of their width; at 4% it's off, beyond that its answer is meaningless, and it reports confidence 1 either
way. `VNTranslationalImageRegistrationRequest` finds big shifts but knows nothing of perspective. Stitching needs
pictures that share a quarter to a half of themselves, so the matching is our own.

1. **Corners** (`iv_stitch_features`). Harris corners at up to 2,400 px (`Stitch.workingSide`), the strongest three in
   each cell of a grid (44 cells along the long side) so they're spread over the picture, placed between pixels by a parabola through the
   peak. Each is described by 256 brightness comparisons around it (BRIEF), turned to the corner's own direction, so a
   camera rolled a little still matches. Nothing in a corner makes it match across zooms, so two pictures taken with
   different lenses are compared with the finer one made smaller, to where both show things equally large. What's
   compared is each picture's pixels per radian at the size it's lined up at (its 35 mm focal length in EXIF times
   its size), and the lenses count as different when those are more than 15% apart (`Stitch.layout` keeps each
   picture's corners at each size it's asked for; sizes are rounded to 40 px and never under 480, so lenses up to 5×
   apart are evened fully and further apart only in part).
2. **Pairs** (`iv_stitch_align`). Every picture against every other, in three steps.
   - *First pairs.* Corners that are each other's nearest (Hamming distance) and clearly nearer than the runner-up are
     paired; RANSAC finds the homography most pairs agree on (within 2.5 px), refit by least squares on the centered,
     scaled points. The pairs are kept clearest first (nearest against runner-up), and the samples are drawn from the
     clearest 16 at first and from more as the rounds go on: two pictures that share little have a few dozen true
     pairs among two or three hundred false ones, and drawn evenly those were found in one run and not the next.
     Fewer than 8 agreeing: not the same place.
   - *Looking again* (`pairs_near`, `look_again`). Once it's roughly known how one picture lies on the other, each
     corner is paired with the one most like it within 7.5 px (then 5) of where it should be: no more than 76 bits
     apart, and clearly more alike (0.86) than it is to any other corner within 30 px of there. That finds two to four
     times the pairs, and the homography is fitted to all that agree, again for as long as that finds more. Without
     the "clearly more alike" part some corner always lay where it should on water, leaves or a crowd: 12 to 16 pairs
     as a rule and up to 40 for a homography that's simply wrong, enough to pull the fit off (a made pair sharing a
     strip of 72 rows was joined 45 px out).
   - *Chance.* The same look with the homography pushed aside (by 12 and 7 tolerances, and by -9 and 13), where no
     true pair can agree, counts what agrees by chance: about 3, up to 17 in the photos tried.
   A pair counts as showing the same thing with at least 20 agreeing pairs beyond chance (`Stitch.leastAgreeing`) and
   a homography that keeps the overlap the right way round and about the size the two lenses make it (`plausible`,
   which is told how many times finer one picture is than the other; not judged at the
   picture's corners, which with a wide lens can be behind the other picture's camera). Through 1.10.1 the rule was 20
   of the first pairs and a tenth of all paired, which no two pictures of different places meet but neither do
   pictures that share only a strip or only what's far away (a set of 17 taken from a moving car joined 2). What the
   rule rests on: of 1,800 pairs of photos of different places not one had the 8 first pairs; of the 240 pairs of
   photos of one place that had them, the weakest were 9 to 17 beyond chance (left out) and the rest 20 to 2,000. The
   median brightness ratio at the agreeing corners is the pair's gain.
3. **Layout** (`Stitch.layout`). The surest links make a spanning tree over the biggest set of pictures joined to each
   other (of two sets as big, the one whose links agree on more); the picture fewest links from the furthest one is the middle one, and every other picture's homography onto
   it is the product along the tree. (No bundle adjustment: fine for a handful of pictures, and it would drift round a
   full circle.) Homographies are kept scaled to determinant 1, which also fixes their sign: a direction is in front of
   a camera exactly when its third coordinate comes out positive. Gains are chained the same way and centered on their
   geometric mean.
4. **The view.** The pictures are looked at from one view, a rotation of the middle picture's camera: ahead is where
   the cameras look between them; down is what the files say (an iPhone writes its motion sensor's reading in its maker
   note, key 8: gravity along the phone's axes, which `Stitch.down` turns into the picture's own directions for the
   back camera, if the picture hasn't been turned, flipped, straightened or tilted here; of the four ways round a picture can be shown, it's the one
   with down nearest the picture's bottom, which is how the camera turned it, so a picture saved again with its turn
   applied reads right too) or, failing that, the normal of
   the plane the cameras' left-to-right directions lie in (a panned camera keeps its sides level), when they turned at
   least a dozen degrees and that normal is within 40° of down in every picture. The two agree to about 3° on real
   pairs. Without either, or when the pictures look more than 50° up or down, the view is as the middle picture was
   taken, from between them. The rotations come from the homographies and the lens
   (the 35 mm equivalent focal length in EXIF); pictures without one (scans) are joined flat on the middle picture's
   plane, where the lens cancels out. Level, Tilt and Turn are a further rotation of the view.
5. **Shape.** A direction of the view goes to the picture's pixels as a flat (rectilinear) view, a cylinder or a
   sphere (`view_ray` and `view_point` in the C). Automatic is flat up to 80° across and tall, a cylinder up to 95°
   tall, a sphere beyond. A flat view shows nothing more than 72° off its middle; what's cut is reported (`trimmed`).
6. **Seams** (`iv_stitch_seams_make`, `StitchCut.c`). Where pictures overlap, each place is one picture's. A grid is
   laid over the directions the pictures cover (a sphere of the unturned view, 288 cells to the middle picture's long
   side, about 400,000 cells at most: `Stitch.Seams`; a direction more than 88° up or down or 175° round from the
   middle picture's is off the grid, and there the pictures cross-fade over all they share, as they do when there's
   no memory for the cut). The pictures are laid down from the middle one outward; each takes
   what nothing covers yet, and its overlap with what's there is split by the cheapest line (`iv_grid_cut`: Boykov and
   Kolmogorov's max-flow on the grid). Crossing between two cells costs how much the pictures differ there (their
   256 px copies, exposure evened), plus a little so that a line isn't longer than it need be; cells next to what only
   one side covers must stay with that side; and each cell leans to the picture it's nearer the middle of, and, when
   the lenses are known and more than 15% apart, to the picture that shows it finer (`Seams.finer`, 2 for each
   doubling, up to two doublings: enough that a picture taken closer in keeps the part of a wider one it lies inside,
   which the first lean alone gave to the wider one. Of the 17 from the car, the three ultra-wide ones owned 83% of
   the result). So the line
   runs where the pictures agree, around a person who moved or a palm that parallax put somewhere else, not through
   them. Each picture gets two maps: what's its own (`own`) and that blurred (`soft`, 7 cells). The grid belongs to
   the layout, not the view: it's looked up through the view's turn (`toSeams`), so Level, Tilt, Turn, the shape and
   the size don't move the seams, and the preview shows the seams the saved picture gets.
   Until 1.10.1 light cross-faded over the whole overlap and detail came from whichever picture's middle was nearer,
   so anything the pictures disagreed about showed twice, half through each other.
7. **Blending** (`iv_stitch_render`). Three bands, each picture's small copies made once (`iv_stitch_low`): the
   *light* (a 24 px copy) cross-fades over the overlap by each picture's distance from its own edge, among the
   pictures about as light there as the place's owner (so a car's roof in one picture doesn't shade the sky of the
   others); the *shape* (the 256 px copy less the light) crosses the seam over the soft map's width; the *detail*
   (the pixels less the 256 px copy) is the owner's alone. Sampling is Catmull-Rom for the saved picture, bilinear for previews; rows are
   rendered in parallel. Everything is 8 bits in the first picture's color space, standard range (HDR photos are
   opened without HDR, as Combine does). Where there are no seams (off the grid, or no memory) the detail is shared by
   each picture's distance from its own edge to the 16th power, and under the seams a billionth of that is added, so
   that a place the grid gives to a picture that doesn't reach it is still shown. Those weights are doubles: at a picture's very edge the weight is 1e-4, whose
   16th power is zero as a float, and 1.5.0 divided by it, so each picture's outermost two or three pixels came out
   black wherever no other picture covered them (a dark line around a filled stitch, and along a cropped one's edge).
8. **Edges.** `iv_stitch_covered_rect` finds the largest covered rectangle (the histogram method) for Crop. Fill
   renders the view at up to 2,048 px, fills it with the content-aware engine or with `GenerativeExtend.paint` in
   Extend's two passes (from masks rather than a rectangle), seam-blends it to the pictures, and `Stitch.filled` puts
   the full-size stitched picture back over it. The pictures are kept to within a few pixels of their edges
   (`Stitch.bandFraction`; Extend's wide redrawn band showed along a stitch's long edges).
   *Fill's frame* (`StitchFrame`, the sheet's `StitchFrameOverlay`): the part of the stitched picture that's kept,
   0...1 of it each way, nil for all of it; dragged by its sides, corners and inside (`StitchFrame.dragged`: on the
   picture, a tenth of it at least; an edge the handle moves is put on the picture's own once it's dragged to within
   1.2% of it, which moving the frame by its inside doesn't do). `Stitch.part(of:frame:)`
   is that part as a stitched picture of its own (the pixels copied, `origin` moved, `covered` and `coverage` its
   own), so a filling is made for it and laid on it as on a whole one: the sheet renders the view bigger for a frame
   (`Stitch.fillSide(for:)`: the frame's long side 2,048 px, the view at most three times that), cuts the part out,
   and fills that; `saveStitched(frame:)` cuts the same part out of the full-size render. A filling carries where
   it lies in the view (`scale`, `origin`), so one made for a frame holds for any frame within it
   (`iv_detail_finish`'s `left`, `up`), and the sheet keeps it then (`filledFrame`, `StitchFrame.holds`); for any
   other frame it's dropped (the sheet doesn't make another on its own: Fill is clicked again). Whether there's
   anything in a frame to fill is counted from sums over the preview (`Stitch.Cover.covers`): nothing, when the
   pictures cover all of it but perhaps the pixels on its very edge, which can fall either way at the preview's
   size. Such a frame is saved as it is, with Fill and no filling (`Stitch.whole`): the part's own pixels, and the
   line of them the pictures don't cover at full size (as deep as a pixel and a half of the 1,800 px preview, with
   the frame rounded to whole pixels at both sizes: fourteen of a picture 16,384 across) given the color of the covered ones beside them, ring by ring (`iv_stitch_spread`;
   always run, since a rendered picture's `coverage` is sampled and can say "all" of one with a bare column). Until 1.12.1 "nothing to fill" was
   99.95% of the frame covered, and such a frame went through Crop's path: a small bare corner passed, and the
   saved picture was Crop's rectangle inside the frame, smaller than the size shown. Crop itself has no frame of
   the user's: its rectangle is the largest covered one.
9. **Texture for what's filled in** (`StitchDetail.c`, `Stitch.Detail`). A generated filling is about 1,000 px across
   under pictures of 4,000 or more, so enlarged it's smooth beside them, and the model's asphalt or grass is a speckle
   of its own. So filled-in places take the pictures' fine texture. A grid of points is laid over the filling (at its
   own size); each point near something filled in finds the place in the pictures shaped most like the filling around
   it (brightness, blurred, less a much wider blur: plain goes to plain, never a railing onto a wall), and of such
   places the one colored most alike, most evenly textured and nearest; neighbors that could share a place are made
   to, so texture comes in unbroken stretches. Each filled-in pixel then gets, from where its point leads, what the
   pictures hold beyond the filling's size (full size minus the filling's size) and their texture at about the
   filling's size, in place of the filling's own of that size; anything much stronger than the place's usual texture
   (a leaf, a painted line) is turned down, and so is texture taken to somewhere darker. The plan is made once with the
   filling, so the sheet's preview and the picture saved at full size get the same (about a second to plan, a few
   hundredths to apply). `TEXTURE=0` in the lab switch leaves it out, to compare. A place is compared over a square
   round the point, cut short at the image's edges in steps of an eighth of the spacing. When the step doesn't divide
   the spacing, the cut stops a step short of the point's own row or column, which let a place just outside the image
   through: 1.15.1 crashed reading the color one row past the bottom of a 1024 × 1088 filling (2026-12-19). A place
   must now lie inside the image. `scripts/stitch-detail-asan.sh` runs the search under AddressSanitizer and UBSan on
   eight sizes whose bare places touch the edges (seven of them read out of bounds without the fix); run it after
   changing `StitchDetail.c`.
10. **Saving.** The sheet works on pictures of 2,400 px; `saveStitched` opens them again at full size and renders with
   the layout the sheet found (homographies are kept in full-size pixels). A result past 16,384 px or 120 megapixels is
   made smaller, its pictures opened smaller to match.

On an M-series Mac, two 24-megapixel photos line up in about 0.2 s, preview in 0.02 s and render at full size (33
megapixels) in under half a second; two 48-megapixel ones make 97 megapixels in about 2 s; seventeen line up in about
5 s (136 pairs). A generated fill takes about a minute.

**What it doesn't do.** Nothing is bent to fit: a line on the ground near the camera breaks where a seam crosses it if
the camera moved, and something the cheapest line passes between two sightings of shows twice, each whole. Pictures
from another spot are joined by what's far away and their foreground is put where the far scene says, a collage. The
positions are chained along the tree, not adjusted together. The sheet's ✕ on a thumbnail takes a picture out.

**Trying it.** `-extendTest -stitch <out folder> <automatic|flat|cylinder|sphere> <crop|match|generate|none> <image>…`
stitches files as the sheet and Save do and writes each stage (`LOOK=level,tilt,turn`, `SIDE=n` to hold the size
down, `FILLING=<an earlier run's filling.png>` to use that generated filling again, `TEXTURE=0` to leave the filled
parts untextured); `AOK_STITCH_TRACE=1` prints each pair's counts (corners and the sizes compared at, paired, agreeing
at first, on looking again, by chance) and the two estimates of down, and `seams.png` shows which picture owns each
place (a gray each); `AOK_STITCH_SEAMS=0` (debug builds) renders without seams, the pictures cross-faded over all they share (the old way but for the light, which fades as it does now), to compare. The self-test's views
(`StitchViews`) are made by Core Image from one picture as a turning camera would see it, so the true homography is
known and the stitched picture can be compared with a single wide view. `-debugScene stitch` opens the sheet on three
such views, and `-debugStitch flat,fill,match,tilt=4` sets its choices (`frame=0.1:0.2:0.8:0.6` puts Fill's frame
there, as left, top, width and height; `wait` leaves Fill chosen with nothing filled yet).

## How the Photos library opens as a folder

`PhotosCatalog` gives every photo and album a file URL of its own that's always the same, in the folder the files of
Open from Photos are in (`PhotosLibrary.folder`), so all that's done for those (Save to Photos, no renaming, copies
added to Photos) holds here. The URL of a photo is no file until something needs one.

- **Listing** makes `ImageItem`s from PHAssets alone: dates, size in pixels, type (macOS 26), favorite (as a pick),
  stars (macOS 27). Thumbnails come from PHImageManager, without the network: what it has ready first, then a better one.
  A listing the same as the last changes nothing in the window.
- **Names aren't listed.** Photos gives a name only with a call to its service for each photo, `extendedMetadata` on
  macOS 27 included (prefetched or not): minutes for a big library, and again at every change in it. So an item's `name`
  is empty until it's read: for a photo that's shown (`PhotosCatalog.readName`), and for all of them only to sort by name
  or search (`loadLibraryNames`); names read are kept in the caches (Photos Names.plist). Take a picture's name from
  `url.named` or `item.shownName`, never from the URL itself, which ends in `Photo.heic`.
- **It opens on the newest photo** (`newest(in:)`), at the far end of the grid when the oldest come first. SwiftUI's lazy
  grid takes longer the further down it is, so the grid and the filmstrip are `TileScroll`, which works out where tiles go.
  `-debugScene library -debugLibrary 100000` opens and scrolls a made-up library in a window and prints how long the
  window was held up.
- **Files** are made by `PhotosLibrary.ensureFile`. Everything that reads a picture's file must go through it first:
  `ImagePipeline` does, and so do export, Save All, Stitch and Combine; what acts on several pictures at once uses
  `withFiles`, and what hands a file to another app `sharedFile`. An edit made here before arrives with the file
  (`takeLibraryEdits`), so edits are never put on a photo that has no file yet.
- **iCloud:** only the viewer and explicit actions download. Neighbors got ready ahead and the grid ask with
  `network: false` and get `Failure.inCloud`.
- **Unsaved edits** (`unsavedURLs`) are those in the folder showing, and those to photos from Photos wherever they are,
  which quitting would lose. A window keeps the edits of folders it has left, but they aren't its to save or discard.
- **Changes:** any change in the library lists it again. `dropChangedFiles` compares `adjustmentTimestamp` to find the
  photos whose picture changed, and leaves those with unsaved edits here alone.
- **Disk:** past 200 files, `trimFiles` lets go of the older half, except what's showing, edited or handed on.
- **Checked** (`AOK_SELFTEST_ONLY=photos`, and `photosize` for 50,000 photos) with a stand-in library (`PhotosSource`),
  never the one on the Mac.

## How Live Photos work

`LivePhoto` (Imaging/LivePhoto.swift) reads and writes them; `LiveFiles`, `KeyPhotos` and `LivePreviews`
(LivePhotoStores.swift) remember what's found and made; ViewerModel+Live.swift is playback and the menu items, `LiveBadge` (Views/ViewerWindow.swift) the
badge, `playMotion`/`showMotion` (Canvas/CanvasController.swift, CanvasViews.swift) the motion over the picture, and
KeyPhotoEditor.swift the key photo tool.

- **A pair** is a still (HEIC, HEIF, JPEG) and a movie with the same name (`.MOV`/`.mov`), the still's
  `{MakerApple}` key `17` equal to the movie's `mdta/com.apple.quicktime.content.identifier`. Both are compared
  (`LiveFiles.looksLive`, a few milliseconds the first time): a same-named movie with another identifier is not the
  still's motion, gets no badge and stays put when the still is renamed, moved or trashed. So is a movie two stills
  share a name with (IMG_1.HEIC and IMG_1.JPG, `LivePhoto.companion`): what's done to one mustn't take the other's.
  "No movie" is remembered with what was beside the still then, so a movie that arrives later is found (the folder
  watcher sees pictures, not movies). `PHLivePhoto.request(
  withResourceFileURLs:)` validates a pair without touching the library (it refuses a wrong identifier); the
  self-test uses it.
- **The still's moment** is a timed metadata track: `com.apple.quicktime.still-image-time` (an int8, -1) at the
  key time. The same track carries `live-photo-still-image-transform` (a 3×3 homography, as nine float64s) and
  `…-reference-dimensions`. Measured on two phone pairs: apply H to the frame's corners in y-up reference
  coordinates and it maps the frame (as stored, before the track's transform) onto the still (as stored, before
  its EXIF orientation). The residual is about 5 px in 1920; without it one pair is 48 px off.
  `LivePhoto.stillSpace` does that, then orients like the still. `coverage` is the still's part every frame shows
  (a few percent in from its edges).
- **Saving** (`ViewerModel.writeOver`) writes the edited movie first, beside the old one, then the still with the
  pairing (`LivePhoto.pairing`), then puts the movie in place: nothing's replaced unless both were made. If the
  movie can't take its place after the still has, the save is finished all the same (the edits are in the still)
  and the failure is shown.
  `LivePhoto.writeEdited` re-encodes the video (HEVC, Main10 when the source is deep) with `LivePhoto.framing`'s
  edits on every frame (`EditRenderer.applyToFrame`, the same as Photos' live edits), passes the sound through,
  writes a new still-image-time track at the key time and keeps the movie's own metadata (not the smart-style
  maps, which no longer match). Without a key photo, when the picture is only cropped, turned or flipped, the crop
  is kept within `coverage`, so the frames' drawn-out edge never shows.
- **Two things that weren't obvious.** The still's identifier is carried in the metadata
  `CGImageSourceCopyMetadataAtIndex` gives, out of sight: it isn't one of its tags, and properties passed to
  `CGImageDestinationAddImageAndMetadata` don't override it. Every in-place save always kept it; a still saved
  unpaired is written with metadata rebuilt from its tags alone (`ImageWriter.carriedXMP(rebuilt:)`). And a movie
  whose colors aren't tagged is read back brighter than it was written: the writer always tags (the source's, or a
  camera's: P3 with 709 transfer, or BT.2020 with HLG when the frames are deep).
- **What plays** is a temporary movie made by the same writer at up to 1920 pixels (`LivePreviews`, in the caches,
  eight kept, all removed at launch), played in an `AVPlayerLayer` over the canvas's image layer, at its zoom.
  An `AVVideoComposition` was the alternative; one writer means what plays is what's saved. Without a key photo the
  frames show a little less than the picture (`Framing.shown`), and the layer is placed over that part of it, so
  the motion ends where the picture is.
- **A key photo** (`EditState.keyPhoto`, seconds) is the frame at that time lined up on the still
  (`KeyPhotos.render`), brought in to the largest still-shaped rectangle within `coverage` (`keyFraming`), and
  enlarged by the renderer to the still's size in its place (`EditRenderer.baseImage`), so every other edit,
  mask and tool works on it as on the still. The tools that make patches build edits of their own, so they start from
  `ObjectRemover.picture(_:after:keyPhoto:)` and are handed the key photo by the editor: until after 1.17.2 they left it
  out, and their patches showed the still's moment (`KEY=<seconds>` with `-extendTest`'s `-remove`, `-change`, `-clone`,
  `-liftShadow`, `-reflections` and `-liftReflection` replays them on one). `EditRenderer.render` takes a frame that was
  let go of from the motion again, so a tool never opens on the still while its patches come from the key photo; only the
  canvas (`asReady`) shows the still until the frame is there. The subject (Remove Background) is found on the key photo
  (`EditRenderer.picture`) and its mask kept under the file and that moment (`MaskStore.subjectKey`). Frames are
  cached by file, moment and HDR or not (ten kept); a frame that can't be read keeps the key photo (it's tried
  again), only a motion that's gone drops it. The motion's frames get the same zoom, so it ends on the picture.
  `MaskStore.prepare` makes the frame before a render. It's brought to the still's light (`KeyPhotos.lightGain`):
  an HDR still decodes as PQ with diffuse white well above 1 (1.6–1.7 times the SDR rendering in its shadows and
  midtones, more where the gain map lifts), so a frame put in as it is came out a stop dark (measured: 104 against
  the still's 132); a single ratio over the midtones then overshot both ways (camera and video tone curves differ),
  so the gain is fitted: the one that makes the frame at the still's moment look most like the still, gamma
  encoded and clipped, in its middle. Both the user's pairs then came within a few levels.
- **From Photos**, `PhotosLibrary.open` writes the paired video resource beside the working file (the original
  when the edit's settings were used, else the edited one) and `LiveFiles.trust`s it; Save still goes through
  `PHLivePhotoEditingContext`, with a key photo returned for its `.photo` frame. `importPhotos` writes the movie
  with the still's name, and gives it the still's identifier (`LivePhoto.retag`, a passthrough copy) when an edited
  one's two don't match.
- **Checked** (`AOK_SELFTEST_ONLY=live`): a pair made on the spot, a red bar moving across its frames, the still
  taken half way. Found, and not with another identifier; Photos takes it; what plays and what's saved are cropped
  as the picture; at its moment the saved motion is the saved still (the bar's place and the light); a key photo
  is that moment at the still's size, and saved as the still and as the motion's moment; still-only results are
  unpaired, the movie trashed; Rename, Copy and Trash take the movie, and leave a mismatched one; a movie two stills
  share a name with is neither's; a movie that arrives later is found; the subject is looked for on the key photo;
  a key photo whose frame was let go of is taken from the motion again; the patch tools and Generate a Background work on the key photo (`keyPhotoToolChecks`; not Remove Shadows, which has no
  shadow to find in that scene: it was tried on a real pair).
  Each check was
  seen failing on code broken for it. `AOK_LIVE_PAIRS=<still>:<still> AOK_LIVE_OUT=<folder>` instead copies real
  pairs into the folder (their originals are only read), saves them there cropped and lightened and with a key
  photo, and writes each saved movie's frame at its moment beside its still to look at.

## Releasing

Releases follow AOK-Foray's pipeline:

1. Bump `MARKETING_VERSION` (and `CURRENT_PROJECT_VERSION`) in the project, and add the version to `CHANGELOG.md`.
2. In Xcode: the "AOK-ImageTool" scheme, **Product ▸ Archive**, then **Distribute App ▸ Direct Distribution**, which
   signs with Developer ID and notarizes. Wait for "Ready to distribute". (`scripts/archive.sh` does the same from
   the command line, with the account signed in to Xcode.)
3. `scripts/make-dmg.sh` exports the notarized app from the newest archive and makes `dist/AOK-ImageTool-x.y.z.dmg`
   and `dist/AOK-ImageTool.dmg` (the same file, for the permanent latest-version link).
4. `gh release create vx.y.z dist/AOK-ImageTool-x.y.z.dmg dist/AOK-ImageTool.dmg --notes-file <the changelog entry>`.

The app checks `https://api.github.com/repos/emkey1/AOK-ImageTool/releases/latest` once a day (`Support/Updater.swift`).
It installs an update only if the app in the DMG is `com.oneopa.AOK-ImageTool`, signed with the team's Developer ID
and notarized. `scripts/make-dmg.sh --build` makes a locally signed installer for testing the DMG itself.

## Self-test and debug switches (Debug builds)

Debug builds have their own bundle ID (`com.oneopa.AOK-ImageTool.debug`), so their settings never mix with an installed
copy's: the self-test turns off things like moving originals to the Trash while it runs, and a run that's interrupted
can't put them back (the next run starts from the defaults). It refuses to run under the released ID. Installed models are still shared (and so get their
corrected programs, as they would from the app).

Runs every non-UI pipeline headlessly against a folder of images and prints a pass/fail report:

```
xcodebuild -project ImageViewer.xcodeproj -scheme AOK-ImageTool -configuration Debug -derivedDataPath build build
build/Build/Products/Debug/AOK-ImageTool.app/Contents/MacOS/AOK-ImageTool -selfTest TestImages
```

The self-test uses its own temporary storage and restores any preferences it changes, so it's safe to run while you're using the app. It checks the generative fill's scheduler and noise every time, and runs a real generation when the model is installed. `-debugExtend` (Debug builds) opens the first image straight into the Crop tool extending to 16:9 (add `-debugGenerate` for Generate), for checking that UI. `-debugSeed <n>` and `-debugSetting "<words>"` fix the variation and the description Generate works from, which otherwise differ at every launch: the Guide's and README's Extend picture is Red Fox with `-debugExtend -debugGenerate -debugSeed 3 -debugSetting "A snowy forest with bare trees and a frosty ground"`.

The Guide's and the README's screenshots come from `-debugScene viewer|grid|adjust|adjust-object|colors|presets|pictureonly|intelligence|info|stack-open|crop|crop-grid|select|select-alone|select-touchup|select-adjust|remove|change|clone|shadow|shadow-lift|shadow-paint|fixblur|blackwhite|newimage|combine|stitch|live|live-play|keyphoto` (`shadow` opens Remove Shadows with the brush over `-debugPoint x,y` (0 to 1 from the top left), `shadow-lift` clicks there and `shadow-paint` circles the lower left: on a demo photo given a shadow with `-extendTest -castShadow`, as the Guide's picture is, Harbor Village; `select` opens Select Object and clicks a spot chosen for Red Fox, where the fox is (`showSceneForGuide` in `ObjectSelectEditor`), `select-alone` shows it on its own, and `select-touchup`, the Guide's picture, has part of it painted out and being painted back in; `select-adjust` opens Adjust Objects on selecting an object, and `combine` Combine Pictures with Mountain Lake behind; `crop` opens the Crop tool on the picture tilted a little, and `crop-grid` shows the finer grid a dragged slider brings up; `adjust-object` selects the picture's subject and adjusts it on its own; `colors` scrolls the Adjust panel to the eight colors, with the blues deepened and the greens' hue turned; `presets` saves two presets in the run's temporary storage and puts the first on the picture; `pictureonly` is F's full screen as far as a window in the background can show it, with the toolbar, sidebar, inspector and filmstrip put away and the picture on black, but the window left a window). The tool scenes set the tool part way through on particular demo photos (`showSceneForGuide` in `RemoveObjectsEditor`: the boat in Sailboat outlined, the apple in Fruit Bowl selected with "green" typed, a Clone & Heal stroke over Desert Canyon's shrubs); `newimage` opens New Image from Description and paints its previews; `stack-open` wants a folder with a stack in it. They're captured with `screencapture -l` of the window (with its sheet, for the sheets), with `-debugAppearance light|dark` and `-debugWindowSize 1280x800`. Runs with any of these switches use temporary storage and never save preferences. The screenshots were taken with a copy of the app under its own bundle ID, so its recents and window positions stay apart from yours. The demo photos in them were generated by the app's own model.

In Debug builds, `AOK_MODELS_DIR` and `AOK_MODELS_URL` point the models folder and the model downloads somewhere else (for testing the downloader against a local server), and `-extendTest -download generative-fill|colorize|remove-reflections` downloads and installs one headlessly. `AOK_SELFTEST_ONLY=photos|photosize|live|remove|change|clone|smartcrop|shadow|reflection|corners|zoom|hdr|extendhdr|detail|wb|colors|local|presets|fullscreen|fixes|newimage|blur|quality|tags|combine|stitch|watch|select|straighten|tilt|places|download|sketch` runs just those self-test sections (`sketch`: Pencil Sketch and Colored Pencil on a made photo, and an HDR picture with nothing past white saved; `live`: Live Photos, see How Live Photos work; `colors`: the Adjust panel's eight colors, each changed on its own; `local`: objects adjusted on their own; `select`: Select Object's selection, painting, steps and going back to one; `hdr`: a 48-megapixel gain-map JPEG made on the spot, decoded as the viewer decodes it and drawn by CoreGraphics twenty times (macOS 27.2.1 reads past the end of ImageIO's buffer for such a picture, which took 1.8.0 down from the Info panel's histogram; `ImageDecoder.detached` copies its pixels out, which the check counts, since without the copy the run ends in that fault only about every other time); it also makes gain-map ramps to several times white and checks what Brightness, Highlights, the headroom, saving and a vignette do with what's brighter than white; `extendhdr`: an HDR picture folded for Extend and back, and Extend on a made HDR photo with a known answer; `detail`: Sharpness and Noise Reduction on a made picture, with known noise and at several sizes; `shadow`: Remove Shadows on pictures made with a shadow of known depth, clicked, painted roughly and painted generously, with shade that changes across it, and with a thing left standing in it; `presets`: saved presets, their file and applying them; `fullscreen`: what F puts away and brings back, without a window) (`remove` also runs `change`; `download` fetches the LaMa, Restormer, GFPGAN and DSIT archives from `AOK_MODELS_URL`). `AOK_SELFTEST_LIVE=1` adds checks that ask Apple Maps and Wikipedia themselves (`places`). `-extendTest -fixBlur <image> <out.png> [focus|shake|none] [faces]` runs Fix Blur on one picture (with `SHAKE=<pixels>`, on a copy shaken first, or `FOCUS=<pixels>`, on a copy blurred with a disc, to compare with the original; `HDR=1` decodes an HDR photo as the viewer does), writes the model's output before `keepColors` beside it (`<out>.raw.png`) and prints how many tiles were kept as they were and how much of the picture `keepColors` faded back, how many tiles ran a second time on the brightness and how much was taken from that run, and how much sharper the whole picture and a spot in its middle came out (`BlurFixer.sharpening`, as the sheet measures it).

**Full screen (F)** hides the toolbar with the window's own `NSToolbar.isVisible`, not SwiftUI's `.toolbar(.hidden, for: .windowToolbar)`: on macOS 27 the SwiftUI modifier empties the toolbar but keeps its height, which would leave a blank band across the top of the screen. The self-test covers the model's side; the window's side (really going full screen, a window that was already full screen, F during a slideshow, the pointer at the top of the screen) is checked by hand in the macOS 15 VM, where plain keys like F pass through VNC.

`-debugKeys <folder>` (Debug builds) checks the keyboard shortcuts: it presses them as if typed and checks what each did (rotating, rating, Rename, the filmstrip, holding M, ⌘↓, Option on the Rotate button), checks that no two menu items share keys, writes `keytest.txt` and pictures of the toolbar to the folder, and quits. It brings its window forward, so run it in the macOS 15 VM (open it with a copy of a picture; the rating keys write to the file), and click its window if it opens behind another. VNC passes neither ⌘ nor ⌥, which is why it's done this way: menu shortcuts are sent as system keyboard events through the app's own queue, after bringing SwiftUI's menus up to date as a real key press does.
