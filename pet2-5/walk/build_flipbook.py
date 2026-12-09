#!/usr/bin/env python3
"""Extract the two 4x2 green-screen walk sheets into rig-sized transparent frames."""

import argparse
import base64
import io
import json
from pathlib import Path

import numpy as np
from PIL import Image

SHEETS = {
    "cat": "Gemini_Generated_Image_18p5ky18p5ky18p5 (1).jpeg",
    "dog": "Gemini_Generated_Image_18p5ky18p5ky18p5.jpeg",
}
GROUND_X = {"cat": 600}


def chroma_key(image):
    rgb = np.asarray(image.convert("RGB"), dtype=np.float32)
    r, g, b = rgb.transpose(2, 0, 1)

    # The source background is solid green. Green dominance estimates the
    # background contribution at antialiased fur edges.
    dominance = np.maximum(0, g - np.maximum(r, b))
    alpha = np.clip(1 - dominance / 255, 0, 1)
    alpha[alpha < 0.035] = 0
    safe_alpha = np.maximum(alpha, 0.06)
    background = np.array([0, 255, 0], dtype=np.float32)
    foreground = np.clip(
        (rgb - (1 - alpha[..., None]) * background) / safe_alpha[..., None],
        0,
        255,
    )
    foreground[..., 1] = np.minimum(
        foreground[..., 1], np.maximum(foreground[..., 0], foreground[..., 2]) + 3
    )
    foreground[alpha == 0] = 0
    rgba = np.dstack([foreground, alpha * 255]).round().astype(np.uint8)
    return Image.fromarray(rgba, "RGBA")


def alpha_bounds(image):
    alpha = np.asarray(image.getchannel("A"))
    ys, xs = np.nonzero(alpha > 12)
    if not len(xs):
        raise ValueError("A walk cell contains no visible subject")
    return int(xs.min()), int(ys.min()), int(xs.max() + 1), int(ys.max() + 1)


def encode_webp(image):
    buffer = io.BytesIO()
    image.save(buffer, "WEBP", quality=92, alpha_quality=100, method=6)
    return "data:image/webp;base64," + base64.b64encode(buffer.getvalue()).decode("ascii")


def process_pet(pet, sheet_path, reference_path):
    sheet = Image.open(sheet_path).convert("RGB")
    if sheet.width % 4 or sheet.height % 2:
        raise ValueError(f"{sheet_path.name}: dimensions must divide evenly into a 4x2 grid")

    cell_w, cell_h = sheet.width // 4, sheet.height // 2
    frames, bounds = [], []
    for row in range(2):
        for col in range(4):
            cell = sheet.crop((col * cell_w, row * cell_h, (col + 1) * cell_w, (row + 1) * cell_h))
            frame = chroma_key(cell)
            frames.append(frame)
            bounds.append(alpha_bounds(frame))

    reference = Image.open(reference_path).convert("RGBA")
    ref_alpha = np.asarray(reference.getchannel("A"))
    ry, rx = np.nonzero(ref_alpha > 12)
    if not len(rx):
        raise ValueError(f"{reference_path}: reference has no visible subject")
    ref_box = (int(rx.min()), int(ry.min()), int(rx.max() + 1), int(ry.max() + 1))
    ref_w, ref_h = reference.size
    ref_bottom = ref_box[3]
    ref_body_x_limit = ref_box[0] + (ref_box[2] - ref_box[0]) * 0.6
    ref_body_top = int(ry[rx < ref_body_x_limit].min())

    union = (
        min(box[0] for box in bounds),
        min(box[1] for box in bounds),
        max(box[2] for box in bounds),
        max(box[3] for box in bounds),
    )
    src_body_x_limit = union[0] + (union[2] - union[0]) * 0.6
    src_body_tops = []
    for frame in frames:
        alpha = np.asarray(frame.getchannel("A"))
        y, x = np.nonzero(alpha > 12)
        src_body_tops.append(int(y[x < src_body_x_limit].min()))
    src_body_top = min(src_body_tops)
    src_bottom = union[3]

    scale = min(
        (ref_bottom - ref_body_top) / (src_bottom - src_body_top),
        (ref_w - 8) / (union[2] - union[0]),
    )
    top_extra = max(0, int(np.ceil((src_body_top - union[1]) * scale - ref_body_top)))
    output_h = ref_h + top_extra

    result = []
    for frame in frames:
        subject = frame.crop(union)
        size = (max(1, round(subject.width * scale)), max(1, round(subject.height * scale)))
        subject = subject.resize(size, Image.Resampling.LANCZOS)
        canvas = Image.new("RGBA", (ref_w, output_h))
        x = ref_box[0]
        y = round(ref_body_top + top_extra - (src_body_top - union[1]) * scale)
        canvas.alpha_composite(subject, (x, y))
        result.append(encode_webp(canvas))

    return {
        "width": ref_w,
        "height": output_h,
        "groundX": GROUND_X.get(pet, round((ref_box[0] + ref_box[2]) / 2, 2)),
        "groundY": round(ref_bottom + top_extra, 2),
        "frames": result,
        "scale": round(scale, 4),
        "source_bounds": union,
        "reference_bounds": ref_box,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sheets", type=Path, default=Path(__file__).parent)
    parser.add_argument("--reference-dir", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()

    data = {}
    for pet, name in SHEETS.items():
        sheet = args.sheets / name
        reference = args.reference_dir / f"{pet}_walk.png"
        if not sheet.is_file():
            raise FileNotFoundError(sheet)
        if not reference.is_file():
            raise FileNotFoundError(reference)
        data[pet] = process_pet(pet, sheet, reference)
        print(
            f"{pet}: {len(data[pet]['frames'])} frames, "
            f"canvas {data[pet]['width']}x{data[pet]['height']}, "
            f"scale {data[pet]['scale']}"
        )

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(
        "window.PET_WALK_FRAMES = " + json.dumps(data, separators=(",", ":")) + ";\n",
        encoding="utf-8",
    )
    print(f"wrote {args.out} ({args.out.stat().st_size / 1024:.0f} KB)")


if __name__ == "__main__":
    main()
