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
                 ImageModel.swift (the shared runner for the picture-in, picture-out Core ML models),
                 Sharpen.swift (Fix Blur: Restormer in tiles, GFPGAN on aligned faces)
    Fill/        Extend: content-aware fill (C engine, ContentAwareFill.c), generative fill
                 (StableDiffusion.swift: Core ML inpainting; GenerativeExtend.swift: windows, cache, model install);
                 Removal.swift (Remove and Change Objects: LaMa, Match Photo, Generate, recolor; patches in
                 RemovalStore, and Clone & Heal); Change.swift (reading Change Objects' instructions); Recolor.c; Heal.c;
                 Shadow.c (Remove Shadows: finding a shadow and what lifting it takes); Colorize.swift
    Stitch/      Stitch Pictures: Stitch.c (corners, matching, RANSAC homography, the two-band renderer),
                 Stitch.swift (how the pictures lie on each other, leveling, the view), StitchFill.swift (crop, fills),
                 StitchDetail.c (the pictures' fine texture for what's filled in)
  Canvas/        AppKit zoom/pan canvas (CALayer-backed, HDR), Live Text overlay
  Intelligence/  Vision services, Foundation Models describer/chat, folder index & search
  Views/         SwiftUI: window, toolbar, browser (grid/filmstrip/sidebar), inspector, tools, sheets
  Support/       Preferences, model downloads, updater, migration, Photos (PhotosLibrary: Open from Photos via
                 PhotoKit, Live Photos; PhotosRoundTrip: Edit With), debug self-test and screenshot scenes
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
  archive.sh                     Archives and sends the app to be notarized
  make-dmg.sh, dmg-layout.swift  The installer (after AOK-Foray's)
TestImages/      Generated demo photos and format samples, for the self-test
```

The project uses Xcode's synchronized folder, so new files under `ImageViewer/` are picked up automatically.

**Why the fill engine is in C:** Swift's unoptimized Debug code runs tight pixel loops roughly 1,000× slower than Release, which would make Extend unusable when running from Xcode. C files are compiled with `-O3` in every configuration (`GCC_OPTIMIZATION_LEVEL = 3`; Swift stays debuggable). The engine is coarse-to-fine patch synthesis that copies real pixels, so fills stay sharp. It's followed by a gradient-domain (Poisson) blend, so skies and other smooth gradients join without seams. It avoids copying the main subject (found by Vision), except near the edges being extended.

## Models

The optional models aren't in the repository or the app. The app downloads them from this repository's
[`models-1` release](https://github.com/emkey1/AOK-ImageTool/releases/tag/models-1) (a prerelease, so the updater
never takes it for a new version of the app):

| Archive | Contents | License |
| --- | --- | --- |
| `AOK-SD15-Inpainting-Unet.zip`, `AOK-SD15-Inpainting-Other.zip` | Stable Diffusion 1.5 Inpainting for Core ML: the UNet; the text encoder, VAE encoder and decoder, tokenizer files | CreativeML Open RAIL-M (LICENSE.txt and NOTICE.txt inside) |
| `AOK-DDColor.zip` | DDColor large for Core ML | Apache 2.0 (LICENSE.txt and NOTICE.txt inside) |
| `AOK-LaMa.zip` | Big LaMa for Core ML (full precision, 800 × 800) | Apache 2.0 (LICENSE.txt and NOTICE.txt inside) |
| `AOK-Restormer.zip` | Restormer's motion and defocus deblurring for Core ML (half precision, 384 × 384 tiles) | MIT (LICENSE.txt and NOTICE.txt inside) |
| `AOK-GFPGAN.zip` | GFPGAN v1.4 for Core ML (full precision, 512 × 512 aligned faces) | Apache 2.0 with listed exceptions (LICENSE.txt and NOTICE.txt inside) |

Each archive's size and SHA-256 are in `Support/ModelDownloads.swift`; a download that doesn't match isn't installed.
Splitting Stable Diffusion in two keeps each file under GitHub's 2 GB limit per release asset.

To rebuild them from the official weights:

```sh
scripts/convert-inpainting-model.sh ~/Downloads/sd-inpainting --install
scripts/convert-colorize-model.sh ~/Downloads/ddcolor --install
scripts/convert-removal-model.sh ~/Downloads/lama --install
scripts/convert-sharpen-models.sh ~/Downloads/sharpen --install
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
2. **Rough start and prompt.** Each window starts from a blurred content-aware fill instead of pure noise. This keeps the model continuing the photo instead of starting a new picture beside it. Unless the user types something, the prompt is Apple Intelligence's description of the photo's setting (`ImageDescriber.describeSetting`, cached per photo), which leaves out the people and the subject, so the model continues the place without painting a second subject.
3. **Our own inference loop** (`StableDiffusion.swift`). It covers the CLIP tokenizer, the 9-channel inpainting UNet with classifier-free guidance, and a DPM-Solver++ scheduler (20 steps). Apple's Swift package doesn't do inpainting.
4. **Second pass** (the final fill, after Done). The new area, plus a band just inside the photo's extended edges, is redrawn at up to twice the working size in overlapping 512 × 512 windows, image-to-image from the first pass (strength 0.3). Each window sees the original at that scale, so the new area gets texture at the photo's own scale instead of being an enlargement. Meanwhile the first pass shows as a draft.
5. **Seamless edges.** Each window, and then the final fill, gets a membrane (Laplace) seam blend in C (`iv_seam_blend`), so the new content meets the original without a color cast. The photo then cross-fades into the fill across the band (`ExtendFill.feather`) instead of sitting on it with a hard edge.
6. **Scanned prints.** A white or black margin on at least three sides, with the picture's straight edge inside it (`PhotoBorder`), means a print. Extend works from the picture inside, and the photo is drawn over the fill only there (`ExtendFill.content`), so the border is replaced too. Otherwise the model treats the print as an object and paints a scene around it.
7. **Final size.** The result is enlarged to the final canvas, with Apple's super resolution where it's available.

It runs on the GPU. On an M5 Mac, the preview of a 16:9 extension takes about 15–25 s and the second pass about as long again, and the first use after installing compiles the model for a few seconds more. The crop tool's preview and the final fill share one generation, so Done doesn't make it again. The loaded model (about 2.5 GB of memory) is released after a few idle minutes.

## How Remove Objects and Fix Blur work

**Remove Objects** (`Imaging/Fill/Removal.swift`, `Views/Editing/RemoveObjectsEditor.swift`). A mark (a brush stroke, a
circled area, or an object Vision finds under a click) is mapped back through the image's turns and flips onto the
decoded pixels, grown a little, and the area around it (at least 800 px, square where it can be) is filled: by LaMa at
800 × 800 with the rest of its square mirrored, by the C engine, or by Stable Diffusion painting a description. Only
what changed is kept, as a PNG patch with a soft edge (`RemovalStore`, an `EditState.removals` entry with its rect),
drawn first in the pipeline, so later crops, turns, Extend and adjustments keep it.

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

**Clone & Heal** is the editor's `.clone` mode. A stroke (soft-edged) and the offset to where it copies from (set by the
first stroke after an ⌥-click, then kept, as Photoshop's Aligned does) are mapped onto the decoded pixels
(`ObjectRemover.sourcePoint` maps points as `sourceMask` maps masks), and `ObjectRemover.clone` makes the patch: Copy
takes the moved pixels as they are; Heal (`iv_heal` in `Heal.c`) solves Laplace's equation for the difference
between destination and source across the stroke, with the difference just outside it as the boundary (Gauss-Seidel
with over-relaxation, coarse to fine over a pyramid), and adds it to the source, so the copied detail meets its
surroundings without an edge. `-extendTest -clone <image> <out.png> <from x> <from y> <to x> <to y> <radius> [copy] [hdr]`
paints a dab headlessly. `-extendTest -change <image> <out.png> <x> <y> "<instruction>"` runs it headlessly
(`MASK_OUT` saves the selection), and `-extendTest -interpret "<instruction>"…` shows how instructions are read.

**Remove Shadows** is the editor's `.shadow` mode, `ObjectRemover.liftShadow` and the C engine in `Shadow.c`. Each lift
is a patch like a removal's, so it steps, saves and stacks as they do, and Strength is the patch's opacity. The engine
plans on a small copy of the picture (1024 pixels on its long side) and lays the plan on at full size: per channel
`log(out) = off + slope · log(in)`, with `off`, `slope` and how much of each pixel changes smooth enough to carry up from
the small copy, so the full picture's own detail is what's redrawn. Light is linear Display P3 floats throughout: an
iPhone's HDR photo decodes brighter than white, and its shade is lifted to that (a first version, fed bytes in the
picture's own PQ space, banded).

*Finding a shadow from a click* (on a grid of cells, 256 across) is tried two ways. By darkness: what's darker than the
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
from the edge, so no line is left where it ran. A patch painted in the middle of a shadow has no edge to learn from,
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
`IV_SHADOW_TRACE=1` says what it found on the way, `IV_SHADOW_WAY=0|1` tries one way only, `IV_SHADOW_DUMP=<path>`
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

**Fix Blur** (`Imaging/Sharpen.swift`, `Views/Sheets/FixBlurSheet.swift`). Restormer (Out of Focus or Camera Shake)
runs over the whole picture in 384 × 384 tiles that overlap by 48 px and fade into each other; a tile that comes back
far from its input keeps the original. For faces, Vision's landmarks (eyes, nose, mouth corners) are fitted to GFPGAN's
512 × 512 template with a least-squares similarity transform; the restored face is mapped back and blended in with soft
edges, as much as the strength says.

Conversions are checked against the original PyTorch models: LaMa and GFPGAN must run in full precision (half
precision gives noise or a flat color), Restormer is fine in half precision on the GPU but not on the Neural Engine, so
`ImageModel` runs on CPU and GPU. NAFNet was tried for camera shake and dropped (colored noise on some pictures, even
in its own code).

## How Stitch Pictures works

`Imaging/Stitch/` (`Stitch.c`, `Stitch.swift`, `StitchFill.swift`, `StitchDetail.c`), `Views/Sheets/StitchSheet.swift`,
`Model/ViewerModel+Stitch.swift`. No model and no outside library: it runs on Intel and macOS 15.

**Why not Vision.** `VNHomographicImageRegistrationRequest` is exact (under 0.2 px) only while two frames differ by up
to about 2% of their width; at 4% it's off, beyond that its answer is meaningless, and it reports confidence 1 either
way. `VNTranslationalImageRegistrationRequest` finds big shifts but knows nothing of perspective. Stitching needs
pictures that share a quarter to a half of themselves, so the matching is our own.

1. **Corners** (`iv_stitch_features`). Harris corners at up to 2,400 px (`Stitch.workingSide`), the strongest three in
   each cell of a grid (44 cells along the long side) so they're spread over the picture, placed between pixels by a parabola through the
   peak. Each is described by 256 brightness comparisons around it (BRIEF), turned to the corner's own direction, so a
   camera rolled a little still matches. Nothing makes them match across zooms.
2. **Pairs** (`iv_stitch_align`). Every picture against every other: corners that are each other's nearest (Hamming
   distance) and clearly nearer than the runner-up are paired; RANSAC finds the homography most pairs agree on (within
   2.5 px), refit by least squares on the centered, scaled points. A pair counts as overlapping with at least 20
   agreeing corners, a tenth of those paired, and a homography that keeps the overlap the right way round and about the
   same size (`plausible`; not judged at the picture's corners, which with a wide lens can be behind the other
   picture's camera). The median brightness ratio at the agreeing corners is the pair's gain.
3. **Layout** (`Stitch.layout`). The surest links make a spanning tree over the biggest set of pictures joined to each
   other; the picture fewest links from the furthest one is the middle one, and every other picture's homography onto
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
6. **Blending** (`iv_stitch_render`). Two bands. Each picture has a small blurred copy (256 px, `iv_stitch_low`): its
   broad light and color, which cross-fade over the whole overlap by each picture's distance from its own edge, hiding
   what's left of exposure differences. The rest (the picture minus that) is its detail, taken by that weight to the
   16th power, which is nearly all from one picture at a time: nothing is blurred by being averaged, and something that
   moved between pictures shows once. Sampling is Catmull-Rom for the saved picture, bilinear for previews; rows are
   rendered in parallel. Everything is 8 bits in the first picture's color space, standard range (HDR photos are
   opened without HDR, as Combine does). The weights are doubles: at a picture's very edge the weight is 1e-4, whose
   16th power is zero as a float, and 1.5.0 divided by it, so each picture's outermost two or three pixels came out
   black wherever no other picture covered them (a dark line around a filled stitch, and along a cropped one's edge).
7. **Edges.** `iv_stitch_covered_rect` finds the largest covered rectangle (the histogram method) for Crop. Fill
   renders the view at up to 2,048 px, fills it with the content-aware engine or with `GenerativeExtend.paint` in
   Extend's two passes (from masks rather than a rectangle), seam-blends it to the pictures, and `Stitch.filled` puts
   the full-size stitched picture back over it. The pictures are kept to within a few pixels of their edges
   (`Stitch.bandFraction`; Extend's wide redrawn band showed along a stitch's long edges).
8. **Texture for what's filled in** (`StitchDetail.c`, `Stitch.Detail`). A generated filling is about 1,000 px across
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
   hundredths to apply). `TEXTURE=0` in the lab switch leaves it out, to compare.
9. **Saving.** The sheet works on pictures of 2,400 px; `saveStitched` opens them again at full size and renders with
   the layout the sheet found (homographies are kept in full-size pixels). A result past 16,384 px or 120 megapixels is
   made smaller, its pictures opened smaller to match.

On an M-series Mac, two 24-megapixel photos line up in about 0.2 s, preview in 0.02 s and render at full size (33
megapixels) in under half a second; two 48-megapixel ones make 97 megapixels in about 2 s. A generated fill takes about
a minute.

**Trying it.** `-extendTest -stitch <out folder> <automatic|flat|cylinder|sphere> <crop|match|generate|none> <image>…`
stitches files as the sheet and Save do and writes each stage (`LOOK=level,tilt,turn`, `SIDE=n` to hold the size
down, `FILLING=<an earlier run's filling.png>` to use that generated filling again, `TEXTURE=0` to leave the filled
parts untextured); `AOK_STITCH_TRACE=1` prints each pair's counts and the two estimates of down. The self-test's views
(`StitchViews`) are made by Core Image from one picture as a turning camera would see it, so the true homography is
known and the stitched picture can be compared with a single wide view. `-debugScene stitch` opens the sheet on three
such views, and `-debugStitch flat,fill,match,tilt=4` sets its choices.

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

The self-test uses its own temporary storage and restores any preferences it changes, so it's safe to run while you're using the app. It checks the generative fill's scheduler and noise every time, and runs a real generation when the model is installed. `-debugExtend` (Debug builds) opens the first image straight into the Crop tool extending to 16:9 (add `-debugGenerate` for Generate), for checking that UI.

The Guide's and the README's screenshots come from `-debugScene viewer|grid|adjust|adjust-object|presets|pictureonly|intelligence|info|stack-open|crop|crop-grid|select|select-alone|select-touchup|select-adjust|remove|change|clone|shadow|shadow-lift|shadow-paint|fixblur|blackwhite|newimage|combine|stitch` (`shadow` opens Remove Shadows with the brush over `-debugPoint x,y` (0 to 1 from the top left), `shadow-lift` clicks there and `shadow-paint` circles the lower left: on a demo photo given a shadow with `-extendTest -castShadow`, as the Guide's picture is, Harbor Village; `select` opens Select Object and clicks a spot chosen for Red Fox, where the fox is (`showSceneForGuide` in `ObjectSelectEditor`), `select-alone` shows it on its own, and `select-touchup`, the Guide's picture, has part of it painted out and being painted back in; `select-adjust` opens Adjust Objects on selecting an object, and `combine` Combine Pictures with Mountain Lake behind; `crop` opens the Crop tool on the picture tilted a little, and `crop-grid` shows the finer grid a dragged slider brings up; `adjust-object` selects the picture's subject and adjusts it on its own; `presets` saves two presets in the run's temporary storage and puts the first on the picture; `pictureonly` is F's full screen as far as a window in the background can show it, with the toolbar, sidebar, inspector and filmstrip put away and the picture on black, but the window left a window). The tool scenes set the tool part way through on particular demo photos (`showSceneForGuide` in `RemoveObjectsEditor`: the boat in Sailboat outlined, the apple in Fruit Bowl selected with "green" typed, a Clone & Heal stroke over Desert Canyon's shrubs); `newimage` opens New Image from Description and paints its previews; `stack-open` wants a folder with a stack in it. They're captured with `screencapture -l` of the window (with its sheet, for the sheets), with `-debugAppearance light|dark` and `-debugWindowSize 1280x800`. Runs with any of these switches use temporary storage and never save preferences. The screenshots were taken with a copy of the app under its own bundle ID, so its recents and window positions stay apart from yours. The demo photos in them were generated by the app's own model.

In Debug builds, `AOK_MODELS_DIR` and `AOK_MODELS_URL` point the models folder and the model downloads somewhere else (for testing the downloader against a local server), and `-extendTest -download generative-fill|colorize` downloads and installs one headlessly. `AOK_SELFTEST_ONLY=remove|change|clone|shadow|hdr|wb|local|presets|fullscreen|fixes|newimage|blur|quality|tags|combine|stitch|watch|select|straighten|tilt|places|download` runs just those self-test sections (`local`: objects adjusted on their own; `select`: Select Object's selection, painting, steps and going back to one; `hdr`: a 48-megapixel gain-map JPEG made on the spot, decoded as the viewer decodes it and drawn by CoreGraphics twenty times (macOS 27.2.1 reads past the end of ImageIO's buffer for such a picture, which took 1.8.0 down from the Info panel's histogram; `ImageDecoder.detached` copies its pixels out, which the check counts, since without the copy the run ends in that fault only about every other time); `shadow`: Remove Shadows on pictures made with a shadow of known depth, clicked, painted roughly and painted generously, with shade that changes across it, and with a thing left standing in it; `presets`: saved presets, their file and applying them; `fullscreen`: what F puts away and brings back, without a window) (`remove` also runs `change`; `download` fetches the LaMa, Restormer and GFPGAN archives from `AOK_MODELS_URL`). `AOK_SELFTEST_LIVE=1` adds checks that ask Apple Maps and Wikipedia themselves (`places`). `-extendTest -fixBlur <image> <out.png> [focus|shake|none] [faces]` runs Fix Blur on one picture (with `SHAKE=<pixels>`, on a copy shaken first, to compare with the original).

**Full screen (F)** hides the toolbar with the window's own `NSToolbar.isVisible`, not SwiftUI's `.toolbar(.hidden, for: .windowToolbar)`: on macOS 27 the SwiftUI modifier empties the toolbar but keeps its height, which would leave a blank band across the top of the screen. The self-test covers the model's side; the window's side (really going full screen, a window that was already full screen, F during a slideshow, the pointer at the top of the screen) is checked by hand in the macOS 15 VM, where plain keys like F pass through VNC.

`-debugKeys <folder>` (Debug builds) checks the keyboard shortcuts: it presses them as if typed and checks what each did (rotating, rating, Rename, the filmstrip, holding M, ⌘↓, Option on the Rotate button), checks that no two menu items share keys, writes `keytest.txt` and pictures of the toolbar to the folder, and quits. It brings its window forward, so run it in the macOS 15 VM (open it with a copy of a picture; the rating keys write to the file), and click its window if it opens behind another. VNC passes neither ⌘ nor ⌥, which is why it's done this way: menu shortcuts are sent as system keyboard events through the app's own queue, after bringing SwiftUI's menus up to date as a real key press does.
