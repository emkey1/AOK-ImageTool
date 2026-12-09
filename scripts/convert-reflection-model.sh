#!/bin/zsh
# Builds the Core ML model behind Intelligence ▸ Remove Reflections: DSIT (dual-stream interactive transformers,
# from the XReflection toolbox, github.com/hainuo-wang/XReflection, Apache 2.0 by its README).
#
#   scripts/convert-reflection-model.sh <work folder> [--install]
#
# Needs Xcode (for coremlcompiler), about 6 GB free in the work folder, a Mac with plenty of memory (it peaks at
# about 16 GB; on a 24 GB Mac with other apps open it ran out), and a network connection: it downloads
# Python packages (into a virtual environment inside the work folder), the model's layer definitions, and its
# weights (2.5 GB; their server drops HTTP/2 partway, so they come over HTTP/1.1). The result is
# <work folder>/out/Reflections.mlmodelc, which you install in AOK-ImageTool ▸ Settings ▸ Editing ▸ Remove
# Reflections ▸ More ▸ Install from Folder… (choose the out folder), or pass --install. The work folder can be
# deleted afterwards.
#
# DSIT looks at a 768 × 768 square, in half precision (on the GPU it matches PyTorch within 2/255; the app doesn't
# use the Neural Engine). Its checkpoint holds the whole network, the Swin-L prior included, so nothing else is
# fetched.
set -euo pipefail

[[ $# -ge 1 ]] || { echo "usage: $0 <work folder> [--install]"; exit 2; }
D="${1:A}"
INSTALL="${2:-}"
XREFLECTION_COMMIT="38512e1e9854a497122142d012fce01bfaa93b4d"
DSIT_URL="https://checkpoints.mingjia.li/dsit-26.6959.ckpt"
DSIT_SHA256="878024d08884cde5e0d8bb02dab50a280dc49a27f23b61f62ba4dc6dc62a9534"
log() { echo "[$(date +%H:%M:%S)] $*"; }
mkdir -p "$D/weights" "$D/out" "$D/src"

log "1/5 Python environment"
[[ -x "$D/venv/bin/python" ]] || /usr/bin/python3 -m venv "$D/venv"
"$D/venv/bin/python" -m pip install --quiet --upgrade pip
"$D/venv/bin/python" -m pip install --quiet "coremltools==7.2" "torch==2.2.0" "torchvision==0.17.0" "timm==0.9.16" "numpy<2"

log "2/5 Layer definitions (XReflection @ ${XREFLECTION_COMMIT:0:8})"
for f in dsit_arch.py swin_det.py; do
    [[ -s "$D/src/$f" ]] || curl -sS -L --fail -o "$D/src/$f" \
        "https://raw.githubusercontent.com/hainuo-wang/XReflection/$XREFLECTION_COMMIT/xreflection/archs/$f"
done

log "3/5 Weights (2.5 GB)"
W="$D/weights/dsit-26.6959.ckpt"
if [[ ! -s "$W" || "$(shasum -a 256 "$W" | cut -d' ' -f1)" != "$DSIT_SHA256" ]]; then
    for try in 1 2 3 4 5; do
        # (The server doesn't resume a download, so each try starts over.)
        rm -f "$W"
        curl -sS -L --fail --http1.1 -o "$W" "$DSIT_URL" && break
        log "the download stopped; trying again ($try of 5)"
    done
fi
[[ "$(shasum -a 256 "$W" | cut -d' ' -f1)" == "$DSIT_SHA256" ]] || { log "the weights don't match their checksum"; exit 1; }

log "4/5 Converting to Core ML"
cat > "$D/convert.py" <<'PY'
import sys, types, importlib.util, torch, torch.nn as nn, coremltools as ct
src, weights, out = sys.argv[1], sys.argv[2], sys.argv[3]
side = 768

# DSIT's own layer definitions, without the rest of XReflection (only its registry and a path helper).
class Registry:
    def register(self, *a, **k): return lambda c: c
for name in ["xreflection", "xreflection.utils", "xreflection.utils.registry", "xreflection.archs", "xreflection.models",
             "xreflection.models.model_zoo"]:
    sys.modules[name] = types.ModuleType(name)
sys.modules["xreflection.utils.registry"].ARCH_REGISTRY = Registry()
sys.modules["xreflection.models.model_zoo"].prepare_model_path = lambda p: p
def load(name, file):
    spec = importlib.util.spec_from_file_location(name, f"{src}/{file}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module
swin = load("xreflection.archs.swin_det", "swin_det.py")
# The Swin-L prior, made empty (its weights are in DSIT's checkpoint).
swin.swin_large_384_det = lambda path=None: swin.SwinTransformer(pretrain_img_size=384, embed_dim=192, depths=[2, 2, 18, 2],
                                                                 num_heads=[6, 12, 24, 48], window_size=12, out_indices=[1, 2, 3],
                                                                 pretrained=None)
dsit = load("xreflection.archs.dsit_arch", "dsit_arch.py")
dsit.swin_large_384_det = swin.swin_large_384_det

# The 2-D layer norm as plain arithmetic (it's an autograd Function, which tracing doesn't follow); the same sums.
def layer_norm_2d(self, x):
    mu = x.mean(1, keepdim=True)
    var = (x - mu).pow(2).mean(1, keepdim=True)
    return self.weight.view(1, -1, 1, 1) * ((x - mu) / (var + self.eps).sqrt()) + self.bias.view(1, -1, 1, 1)
dsit.LayerNorm2d.forward = layer_norm_2d

net = dsit.DSIT(pretrained_models={}, input_resolution=(384, 384), window_size=12, enc_blk_nums=[12, 8, 4, 2, 2],
                dec_blk_nums=[2, 2, 2, 2, 2])
net.eval()   # (DSIT's own train() returns nothing, so this can't be chained.)
state = torch.load(f"{weights}/dsit-26.6959.ckpt", map_location="cpu")["state_dict"]
net.load_state_dict({k[len("net_g."):]: v for k, v in state.items() if k.startswith("net_g.")}, strict=True)
del state

class Glass(nn.Module):
    """The scene behind the glass, 8-bit in and out: `image` RGB 0...1 (Core ML scales it). DSIT returns the
    transmission first, then the reflection and a residual, which aren't needed."""
    def __init__(self, net):
        super().__init__(); self.net = net
    def forward(self, image):
        return torch.clamp(self.net(image)[0] * 255, 0, 255)

with torch.no_grad():
    traced = torch.jit.trace(Glass(net).eval(), torch.rand(1, 3, side, side))
ml = ct.convert(traced, convert_to="mlprogram", compute_precision=ct.precision.FLOAT16, minimum_deployment_target=ct.target.macOS13,
                inputs=[ct.ImageType(name="image", shape=(1, 3, side, side), scale=1 / 255.0)], outputs=[ct.ImageType(name="output")])
ml.short_description = "DSIT: removes reflections in glass (768 x 768). Apache-2.0, github.com/hainuo-wang/XReflection"
ml.save(f"{out}/Reflections.mlpackage")
PY
rm -rf "$D/out/Reflections.mlpackage"
(cd "$D/out" && "$D/venv/bin/python" -I "$D/convert.py" "$D/src" "$D/weights" "$D/out" > "$D/convert.log" 2>&1) \
    || { log "conversion failed:"; tail -30 "$D/convert.log"; exit 1; }

log "5/5 Compiling"
rm -rf "$D/out/Reflections.mlmodelc"
xcrun coremlcompiler compile "$D/out/Reflections.mlpackage" "$D/out" >/dev/null
if [[ "$INSTALL" == "--install" ]]; then
    DEST="$HOME/Library/Application Support/com.oneopa.AOK-ImageTool/Models/Reflections"
    mkdir -p "$DEST"
    rm -rf "$DEST/Reflections.mlmodelc"
    cp -cR "$D/out/Reflections.mlmodelc" "$DEST/"
    log "Installed in $DEST"
else
    log "Done: in Settings ▸ Editing ▸ Remove Reflections ▸ More ▸ Install from Folder…, choose $D/out"
fi
