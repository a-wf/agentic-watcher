#!/usr/bin/env python3
"""Package the rebound v5 raster-cutout dog for the existing painted renderer.

Continues the v4 runtime packager, but consumes v5's pretransformed layers
directly. Reads only the approved pack; never paints, rebuilds or overwrites art.
Requires the already available Pillow, NumPy and OpenCV environment.

  python3 pet2-5/build_dog_atlas_runtime.py PACK_DIR OUTPUT_DIR
  node macos/CopilotAgentsMonitoring/scripts/import-pet25d-assets.mjs OUTPUT_DIR dog

The output is four classic data scripts accepted by the existing importer.
Turn remains a separate action nested in walk.js, not part of walk-to-sit.
"""
import argparse
import base64
import hashlib
import io
import json
from pathlib import Path

import cv2
import numpy as np
from PIL import Image

CANVAS = 900
FRAME_TEXTURE = 384
CUTOUT = "dog-v5"
SCHEMA = "pet25d-dog-atlas-rig-v5-rebound"


def read_rgba(path):
    return np.asarray(Image.open(path).convert("RGBA"))


def warp(image, matrix, floor=None):
    rgba = image.astype(np.float32) / 255.0
    alpha = rgba[..., 3]
    premul = rgba[..., :3] * alpha[..., None]
    p = cv2.warpAffine(premul, matrix, (CANVAS, CANVAS), flags=cv2.INTER_CUBIC)
    a = cv2.warpAffine(alpha, matrix, (CANVAS, CANVAS), flags=cv2.INTER_CUBIC)
    a = np.clip(a, 0, 1)
    if floor is not None:
        a[floor + 1:, :] = 0
        p[floor + 1:, :, :] = 0
    rgb = np.divide(p, np.maximum(a[..., None], 1e-6), out=np.zeros_like(p), where=a[..., None] > 1e-6)
    return Image.fromarray((np.dstack((np.clip(rgb, 0, 1), a)) * 255).round().astype(np.uint8), "RGBA")


def webp(image, maximum=None):
    image = image.copy()
    if maximum:
        image.thumbnail((maximum, maximum), Image.Resampling.LANCZOS)
    buf = io.BytesIO()
    image.save(buf, "WEBP", lossless=True, quality=100, method=6)
    return "data:image/webp;base64," + base64.b64encode(buf.getvalue()).decode("ascii")


def layer(name, image, bone):
    if image.size != (CANVAS, CANVAS) or not image.getchannel("A").getbbox():
        raise ValueError(f"{name}: expected a nonempty pretransformed 900px layer")
    # No crop, resize, mask or local transform: this is the supplied full
    # canvas at (0,0). Lossless encoding keeps its painted RGBA content.
    return {
        "name": name, "tex": webp(image),
        "box": [0, 0, CANVAS, CANVAS],
        "verts": [0, 0, CANVAS, 0, CANVAS, CANVAS, 0, CANVAS],
        "uvs": [0, 0, 1, 0, 1, 1, 0, 1], "tris": [0, 1, 2, 0, 2, 3],
        "bi": [bone, 0, 0, 0] * 4, "bw": [1, 0, 0, 0] * 4,
    }


def frame_count(action):
    return action["frames"][1] - action["frames"][0] + 1


def rig_for(pack, manifest, mode, provenance, common):
    action = manifest["actions"]["AN_Dog2D_Type" if mode == "type" else "AN_Dog2D_Idle_BreatheTail"]
    period = frame_count(action) / action["fps"]
    bones, layers = [], []
    for part in sorted(manifest["poses"][mode], key=lambda p: p["z"]):
        name, pivot = part["name"], part["worldPivot"]
        motion = action["motion"]["layers"][name]
        if motion["pivot"] != pivot or motion["restDeg"] != 0:
            raise ValueError(f"{mode}/{name}: expected zero-rest motion at the world pivot")
        anim = None
        if motion["amplitudeDeg"]:
            anim = {"type": "dogCutoutRotate", "amp": motion["amplitudeDeg"],
                    "period": motion["periodSec"], "phase": motion["phaseRad"], "limits": motion["limitsDeg"]}
        image = Image.open(pack / part["layer"]).convert("RGBA")
        layers.append(layer(name, image, len(bones)))
        bones.append({"name": name, "head": pivot, "tail": pivot, "parent": -1, "anim": anim})
    bounds = Image.open(pack / action["neutral"]).convert("RGBA").getchannel("A").getbbox()
    return {
        "key": "dog_front" if mode == "idle" else "dog_type",
        "cutout": CUTOUT, "fps": action["fps"], "period": period, "provenance": provenance,
        "state": mode, "facing": 1, "w": CANVAS, "h": CANVAS,
        "ground": [common["groundX"], common["groundY"]], "height": bounds[3] - bounds[1],
        "headPx": common["headPx"], "bboxCx": (bounds[0] + bounds[2]) / 2,
        "shadow": common["shadow"], "bones": bones,
        "layers": layers, "eyes": [], "legs": {}, "walk": None,
    }


def sequence(pack, action):
    paths = action["sequence"]
    if len(paths) != frame_count(action):
        raise ValueError("transition sequence length differs from action duration")
    # These are complete registered composites, including props below groundY.
    # Only texture sampling changes; never crop, register, pose or blend them.
    return [webp(Image.open(pack / path).convert("RGBA"), FRAME_TEXTURE) for path in paths]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pack", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    manifest_path = args.pack / "dog_atlas_rig.json"
    manifest = json.loads(manifest_path.read_text())
    if manifest["schema"] != SCHEMA or manifest["rest"] != {
        "origin": [0, 0], "scale": 1, "rotationDeg": 0, "translation": [0, 0],
        "pretransformed": True, "pivotField": "worldPivot", "drawOrder": "ascending z",
    }:
        raise ValueError("expected the v5 rebound pack with pretransformed zero-rest layers")
    if manifest["canvas"]["width"] != CANVAS or manifest["canvas"]["height"] != CANVAS:
        raise ValueError("expected a 900px logical canvas")
    # Packaging integrity only: verify the supplied relative source fingerprints,
    # including the source-art builders. Never execute those builders here.
    for relative, expected in manifest["sha256"].items():
        path = (args.pack / relative).resolve()
        if args.pack.resolve() not in path.parents:
            raise ValueError(f"source input escapes the pack: {relative}")
        if hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError(f"source input differs from v5 manifest: {relative}")
    if args.output.resolve() == args.pack.resolve() or args.pack.resolve() in args.output.resolve().parents:
        raise ValueError("output must be outside the authoritative source pack")
    args.output.mkdir(parents=True, exist_ok=True)
    provenance = {
        "schema": SCHEMA, "revision": manifest["revision"],
        "sourcePolicy": manifest["sourcePolicy"], "sources": manifest["sources"],
        "files": {**manifest["sha256"], "dog_atlas_rig.json": hashlib.sha256(manifest_path.read_bytes()).hexdigest()},
        "packager": "pet2-5/build_dog_atlas_runtime.py",
        "layerTexturePx": CANVAS, "frameTexturePx": FRAME_TEXTURE, "webpLossless": True,
    }
    normal = manifest["poseScaleNormalization"]["perFrameRegistrationMatrices"]
    ground = manifest["canvas"]["groundY"]
    head = next(p for p in manifest["poses"]["idle"] if p["name"] == "head")
    head_bounds = Image.open(args.pack / head["layer"]).convert("RGBA").getchannel("A").getbbox()
    idle_bounds = Image.open(args.pack / "idle.png").convert("RGBA").getchannel("A").getbbox()
    # One display calibration for every dog action, measured from the new idle
    # head layer. Do not normalize the idle/type bodies or their contact planes.
    common = {"cutout": CUTOUT, "w": CANVAS, "h": CANVAS,
              "groundX": manifest["poseScaleNormalization"]["commonSilhouetteCenterX"], "groundY": ground,
              "headPx": head_bounds[2] - head_bounds[0], "shadow": (idle_bounds[2] - idle_bounds[0]) / 4,
              "facing": -1}

    def registered(action, matrices):
        if len(action["sprites"]) != len(matrices):
            raise ValueError("sprite and registration matrix counts differ")
        return [
            webp(warp(read_rgba(args.pack / path),
                      np.asarray(matrix, dtype=np.float32), floor=ground), FRAME_TEXTURE)
            for path, matrix in zip(action["sprites"], matrices)
        ]

    actions = manifest["actions"]
    walk_action, turn_action = actions["AN_Dog2D_Walk"], actions["AN_Dog2D_Turn"]
    turn = dict(common, fps=turn_action["fps"], exposureFrames=turn_action["exposureFrames"],
                fullTurn=True, registration=normal["turn"], frames=registered(turn_action, normal["turn"]))
    walk = dict(common, period=frame_count(walk_action) / walk_action["fps"], fps=walk_action["fps"],
                exposureFrames=walk_action["exposureFrames"], speed=100, turn=turn,
                registration=normal["walk"], frames=registered(walk_action, normal["walk"]))
    trans_action, type_action = actions["AN_Dog2D_WalkToSit"], actions["AN_Dog2D_IdleToType"]
    trans = dict(common, fps=trans_action["fps"], seatCx=common["groundX"],
                 frames=sequence(args.pack, trans_action))
    totype = dict(common, facing=1, fps=type_action["fps"],
                  frames=sequence(args.pack, type_action))
    rigs = {"dog_front": rig_for(args.pack, manifest, "idle", provenance, common),
            "dog_type": rig_for(args.pack, manifest, "type", provenance, common)}
    for name, global_name, data in (
        ("rigs.js", "PET_RIGS", rigs), ("walk.js", "DOG_WALK", walk),
        ("trans.js", "DOG_TRANS", trans), ("totype.js", "DOG_TOTYPE", totype),
    ):
        output = args.output / name
        output.write_text(f"window.{global_name} = " + json.dumps(data, separators=(",", ":")) + ";\n")
        print(f"{output}: {output.stat().st_size} bytes")
    print("Walk speed 100 logical px/s remains an estimate; independent playback acceptance is required.")
    print(f"Shared display head width: {common['headPx']} logical px; idle source alpha bounds: {idle_bounds}.")


if __name__ == "__main__":
    main()
