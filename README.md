<p align="center"><img src="Screenshots/icon.png" width="160" alt="AOK-ImageTool icon"></p>

# AOK-ImageTool

A fast, keyboard-first photo viewer and editor for the Mac: browse a folder with the arrow keys, pick the keepers,
edit without touching the original, extend a photo past its edges, remove objects, shadows and reflections, fix blur, cut out subjects, and use
Apple's on-device intelligence, on files or on your Photos library. Your pictures never leave your Mac.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Screenshots/viewer-dark.jpg">
    <img src="Screenshots/viewer-light.jpg" width="860" alt="AOK-ImageTool showing a photo of a mountain lake, with the folder sidebar on the left and a filmstrip of the folder below.">
  </picture>
</p>

- **Fast browsing.** Arrow keys step through a folder, with the next images decoded ahead of time. Every format macOS
  reads, including HEIC, AVIF, JPEG XL, WebP, 30+ camera RAW formats, PDF and SVG, with HDR shown in HDR. F shows the
  picture alone on the whole screen, and S plays a slideshow. As many windows as you like (⌘N, ⌘` between them), each
  on its own folder or the same one, and they come back next time.
- **Pick the keepers.** P, X and U pick, reject and unflag (as Finder color labels); 1–5 rate with stars (half
  stars too), written into the file's XMP (a sidecar for RAW) so Lightroom and Bridge see them; filter, sort by
  rating or Apple's judgment of the best shots, find duplicates and similar photos.
- **Edit without fear.** Light, color, detail and filters (Pencil Sketch and Colored Pencil among them), crop and straighten (by the degree or tenth of a degree, or
  Auto, which levels it by all its straight lines and the horizon), and Photos' Vertical and Horizontal sliders, which make a building's leaning
  sides upright. Corners squares up a framed picture, a page or a sign photographed from one side: drag four
  handles onto its corners, and its true shape is worked out from them and the lens. Copy one picture's edits and paste them onto a whole shoot (⇧⌘C, ⇧⌘V), or save a
  look as a preset and put it on any picture with a click. Nothing touches the picture until you Save, every change
  can be undone, and unsaved edits survive quitting.
- **Adjust one object on its own:** click a person or thing and its light, color and detail change by themselves,
  fading into the rest of the photo at its edges.
- **Select exactly what you mean:** click objects to select them, see the selection outlined (or on its own), and
  paint in what a click missed or paint out what it shouldn't have taken; then cut it out, copy it, or adjust it.
- **Live Photos stay live.** A LIVE badge plays the motion with your edits on it; Save edits the still and its movie
  together, and they stay a pair Photos recognizes (edits made for one picture, such as removed objects, make it a
  still: you're asked). Choose a new key photo from the motion, as in Photos. Rename,
  Move, Copy and Trash take the movie along.
- **Your Photos library too.** Open the whole library like a folder (⇧⌘L), its albums as folders in the sidebar, or
  pick photos to open (Live Photos stay live). Edit them here, and Save sends the edit back as a Photos edit you can
  revert, synced by iCloud Photos. Or use Photos' Image ▸ Edit With, or import photos
  into a folder as ordinary files (a Live Photo as its still and its movie).
- **Extend a photo** past its edges, to 16:9 or any frame: continue its own texture, or **Generate** new content with
  an image model that runs on your Mac. Mark a sample area to choose what the new area is made of.
- **Fix blur:** take soft focus or camera shake out of a photo, and restore blurry faces, with models that run on
  your Mac.
- **Remove objects:** paint over a passer-by, a sign or a power line, click it or circle it, and it's filled in from
  what's around it, with LaMa (a model made for this) running on your Mac.
- **Remove shadows:** click a building's or a tree's shadow lying across a photo and it's lifted: what's in it is
  redrawn as it would look in the sun, worked out from the photo's own shade and sunlight. Paint over a shadow a
  click doesn't find. No model needed.
  A shadow across a face (the far side of a face in hard sun, a hat brim's over the eyes) is lifted too: click
  the face, or paint over its shaded part.
- **Remove reflections:** paint over a window or a glass case and what the glass reflected (your hand or phone, the
  street behind you) is taken off, with DSIT (a model made for this) running on your Mac. Only what you paint changes, with a soft edge.
  For a reflection brighter than the scene, which the model takes for the scene, click or paint the reflection itself
  and the light it adds is taken off, measured against what's round it.
- **New images from a description:** “a lighthouse on a rocky coast at sunset”, painted on your Mac in the shape you
  choose; pick from four previews and it's finished at full size (or make it an illustration with Image Playground).
- **White balance:** click something that should be white or gray and the color cast is gone; or Auto, or correct
  for the light (indoor lamps, shade, fluorescent).
- **One color at a time:** make the blues deeper, the greens less yellow or one red jacket quieter: Saturation,
  Brightness and Hue for each of eight colors, and an eyedropper to find which color a thing is.
- **Clone & heal:** ⌥-click clean skin, sky or grass and paint it over a blemish, a wire or a bare patch; Heal
  blends it into the color and light where it goes.
- **Combine pictures:** put the subject of one photo, its background removed for you, into another; move and size
  it, match its lighting, add a soft shadow, and erase any of the old background that came along.
- **Stitch pictures:** join overlapping photos taken from one spot into one wide or tall picture. They're lined up and
  leveled for you; keep it flat, so straight lines stay straight, or wrap a wide view; crop the ragged edges, or fill
  them as Extend does, inside a frame you can draw in.
- **Change objects:** click a shirt and say “blue”, or “a red plaid flannel shirt”: colors change in place keeping
  their shading, anything more is painted in by the generative model, on your Mac.
- **Copies that stack.** Black & White (with darkroom filters and toning), Colorize, Fix Blur, Upscale with AI (animated
  GIFs too), Extend, Remove and Change Objects, Remove Shadows and Reflections, Clone & Heal, Adjust Objects, Combine, Stitch and Reimagine save new copies,
  stacked with the original in the filmstrip so a folder stays tidy, and Undo takes a copy back. (Settings can have
  most of them change the image itself instead.)
- **Paste a picture** (⌘V) from anywhere as a new image in the folder.
- **Apple Intelligence** where your Mac has it: describe a photo (alt text, keywords, a file name, saved into the file's
  metadata if you like), ask about it, search
  a folder by what's in the pictures or the text in them, remove backgrounds and generate new ones.
- **A full guide** inside the app (Help ▸ AOK-ImageTool Guide, ⌘?).

## Screenshots

Extend a square photo to 16:9, with new content generated on this Mac:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Screenshots/extend-dark.jpg">
    <img src="Screenshots/extend-light.jpg" width="760" alt="The Crop tool extending a square photo of a red fox to 16:9, with Fill set to Generate and the new area generated on both sides; below the picture are the Straighten, Vertical and Horizontal sliders and the Sample Area button.">
  </picture>
</p>

Click a boat and it's gone, filled in from what was behind it; or change its color, or heal what's around it:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Screenshots/remove-dark.jpg">
    <img src="Screenshots/remove-light.jpg" width="760" alt="Remove Objects on a photo of a sailboat at sunset: the boat is outlined, ready to be removed.">
  </picture>
</p>

Describe a picture, and it's painted on your Mac; keep the ones you like:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Screenshots/newimage-dark.jpg">
    <img src="Screenshots/newimage-light.jpg" width="760" alt="The New Image sheet with four previews of a lighthouse on a rocky coast at sunset.">
  </picture>
</p>

Describe a photo, ask about it, and fix it in one click:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Screenshots/intelligence-dark.jpg">
    <img src="Screenshots/intelligence-light.jpg" width="760" alt="The Intelligence panel with a title, caption and keywords describing a photo of a red fox.">
  </picture>
</p>

Copies stack with their original; spread a stack out to see them all:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Screenshots/stacks-dark.jpg">
    <img src="Screenshots/stacks-light.jpg" width="760" alt="A black and white copy of a photo of sunflowers, with its stack spread out in the filmstrip: the black and white copy, an upscaled copy and the original.">
  </picture>
</p>

The grid, for culling a whole folder:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Screenshots/grid-dark.jpg">
    <img src="Screenshots/grid-light.jpg" width="760" alt="Grid view of a folder of photos, with green pick and red reject flags on some of them.">
  </picture>
</p>

The photos in these pictures were generated for this project; none of them shows a real person or place.

## Install

1. [Download AOK-ImageTool](https://github.com/emkey1/AOK-ImageTool/releases/latest/download/AOK-ImageTool.dmg)
   (always the latest version; the [releases page](https://github.com/emkey1/AOK-ImageTool/releases/latest) has the notes).
2. Open it and drag **AOK-ImageTool** to **Applications**.
3. Open AOK-ImageTool and open a folder of pictures (⌘O), or drop pictures on its icon.

Requires macOS 15 (Sequoia) or later, on a Mac with Apple silicon or an Intel processor. AOK-ImageTool offers new
versions itself (AOK-ImageTool ▸ Check for Updates…).

**What each macOS can do.** Everything except the following works on macOS 15: Image Playground needs 15.1 and Apple
Intelligence; describing and asking about photos need macOS 26 and Apple Intelligence; Upscale with AI needs macOS 26.
The Guide has the details.

**On an Intel Mac.** The [optional image models](#the-optional-image-models) and Apple Intelligence need Apple silicon,
and the upscaler in macOS behind Upscale with AI is made for it. On an Intel Mac the app leaves those out or says what
they need; everything else works.

## The optional image models

Some features use image models that run on your Mac but aren't built into the app, because they're large. The app
offers to download each one the first time you use the feature, or you can get them in **Settings ▸ Editing**. They
need a Mac with Apple silicon:

- **Generate** (New Image from Description, Extend, Generate a Background, Stitch Pictures' generated fill, and
  painting in Remove and Change Objects)
  uses [Stable Diffusion 1.5 Inpainting](https://huggingface.co/stable-diffusion-v1-5/stable-diffusion-inpainting),
  about 2 GB. Its license, [CreativeML Open RAIL-M](https://huggingface.co/spaces/CompVis/stable-diffusion-license),
  limits how the model may be used, so the app asks you to accept it first.
- **Colorize** uses [DDColor](https://github.com/piddnad/DDColor), about 425 MB, under the Apache 2.0 license.
- **Erase** (Remove Objects) uses [LaMa](https://github.com/advimman/lama), about 190 MB, under the Apache 2.0 license.
- **Remove Reflections** uses DSIT when painting over the glass, from [XReflection](https://github.com/hainuo-wang/XReflection), about 610 MB, under
  the Apache 2.0 license.
- **Fix Blur** uses [Restormer](https://github.com/swz30/Restormer), about 100 MB, under the MIT license, for focus and
  camera shake, and [GFPGAN](https://github.com/TencentARC/GFPGAN), about 315 MB, under the Apache 2.0 license with the
  exceptions in the notices below, for faces.

All are converted to Core ML and hosted on this repository's releases; the app checks each download against a
fingerprint before installing it. See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## Privacy

Descriptions, questions, search, background removal, upscaling, colorizing, sharpening, retouching and generated
pictures all run on your Mac.
The app goes online only to download the models when you ask for them, to check for updates (once a day, or
never if you turn it off in Settings), and for a photo's location: the map in Info and the name of the place come
from Apple Maps, and descriptions can read Wikipedia's notes on places nearby if you turn that on. Only the
coordinates are sent; Settings ▸ Intelligence ▸ Places turns off the place names and Wikipedia (the Info panel's map
still comes from Apple Maps).

## Build from source

Requires Xcode 27. Open `ImageViewer.xcodeproj` and press ⌘R. [DEVELOPMENT.md](DEVELOPMENT.md) covers the project
layout, the self-test, how generated fills are made, the models and the release process.

## License

MIT. See [LICENSE](LICENSE). The optional models have their own licenses; see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

AOK-ImageTool is an independent project and is not affiliated with or endorsed by Apple.
