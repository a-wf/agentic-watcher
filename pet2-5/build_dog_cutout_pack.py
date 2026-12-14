"""PROTOTYPE ONLY: assess transparent 2D dog pose assets from original art.

No Hunyuan output, generated candidates, or external image models are read or
used. This does not build a skeletal rig and must not be treated as a final
asset pack: see ASSESSMENT_BLOCKED.md in its output directory.
"""
import json
from pathlib import Path

import cv2
import numpy as np
from PIL import Image


ROOT = Path("/Users/a-wf/Desktop/agentic-watcher")
SOURCE = ROOT / "pet2-5/Gemini_Generated_Image_ripnsjripnsjripn (5).png"
WALK_SOURCE = ROOT / "pet2-5/walk/Gemini_Generated_Image_18p5ky18p5ky18p5.jpeg"
TURN_SOURCE = ROOT / "pet2-5/walk/Gemini_Generated_Image_vciu2fvciu2fvciu.jpeg"
OUT = Path(
    "/Users/a-wf/.copilot/session-state/"
    "f3ef7f60-5355-4421-9943-db875e3a393d/files/"
    "dog-cat-pipeline.X7RoIL/dog-cutout-2d"
)


def soft_alpha(mask):
    inside = cv2.distanceTransform(mask.astype(np.uint8), cv2.DIST_L2, 3)
    outside = cv2.distanceTransform((~mask).astype(np.uint8), cv2.DIST_L2, 3)
    signed = inside - outside
    return np.clip((signed + 1.2) / 2.4, 0, 1)


def grabcut_crop(rgb, box, rough_poly):
    x0, y0, x1, y1 = box
    crop = rgb[y0:y1, x0:x1].copy()
    h, w = crop.shape[:2]
    rough = np.zeros((h, w), np.uint8)
    poly = np.array(
        [[x - x0, y - y0] for x, y in rough_poly], dtype=np.int32
    )
    cv2.fillPoly(rough, [poly], 1)
    mask = np.zeros((h, w), np.uint8)
    bgd = np.zeros((1, 65), np.float64)
    fgd = np.zeros((1, 65), np.float64)
    cv2.grabCut(
        crop, mask, (3, 3, w - 6, h - 6), bgd, fgd, 8, cv2.GC_INIT_WITH_RECT
    )
    fg = np.isin(mask, (cv2.GC_FGD, cv2.GC_PR_FGD))
    count, labels, stats, _ = cv2.connectedComponentsWithStats(
        fg.astype(np.uint8), 8
    )
    keep = np.zeros_like(fg)
    for i in range(1, count):
        if stats[i, cv2.CC_STAT_AREA] >= 100:
            keep |= labels == i
    alpha = soft_alpha(keep)
    rgba = np.dstack((crop, (alpha * 255).round().astype(np.uint8)))
    ys, xs = np.nonzero(alpha > 0.035)
    if not len(xs):
        raise RuntimeError(f"GrabCut produced an empty cutout for {box}")
    margin = 4
    bx0, by0 = max(0, xs.min() - margin), max(0, ys.min() - margin)
    bx1, by1 = min(w, xs.max() + margin + 1), min(h, ys.max() + margin + 1)
    return Image.fromarray(rgba[by0:by1, bx0:bx1], "RGBA"), {
        "crop_xyxy": [x0, y0, x1, y1],
        "visible_xyxy_local": [int(bx0), int(by0), int(bx1), int(by1)],
        "alpha_coverage": float(np.mean(alpha > 0.5)),
    }


def key_green(rgb):
    rgb = rgb.astype(np.float32)
    r, g, b = rgb.transpose(2, 0, 1)
    dominance = np.maximum(0, g - np.maximum(r, b))
    alpha = np.clip(1 - dominance / 235.0, 0, 1)
    alpha[alpha < 0.035] = 0
    safe = np.maximum(alpha, 0.06)
    foreground = np.clip(
        (rgb - (1 - alpha[..., None]) * np.array([0, 255, 0])) / safe[..., None],
        0,
        255,
    )
    foreground[..., 1] = np.minimum(
        foreground[..., 1], np.maximum(foreground[..., 0], foreground[..., 2]) + 3
    )
    foreground[alpha == 0] = 0
    return np.dstack((foreground, alpha * 255)).round().astype(np.uint8)


def bounds_alpha(rgba, threshold=12):
    ys, xs = np.nonzero(rgba[..., 3] > threshold)
    if not len(xs):
        raise RuntimeError("empty keyed sprite")
    return int(xs.min()), int(ys.min()), int(xs.max() + 1), int(ys.max() + 1)


def save_checker_preview(asset_path, output_path):
    rgba = Image.open(asset_path).convert("RGBA")
    background = Image.new("RGBA", rgba.size, (35, 38, 42, 255))
    draw = __import__("PIL.ImageDraw", fromlist=["ImageDraw"]).Draw(background)
    tile = 24
    for y in range(0, rgba.height, tile):
        for x in range(0, rgba.width, tile):
            if (x // tile + y // tile) % 2:
                draw.rectangle((x, y, x + tile - 1, y + tile - 1), fill=(150, 153, 158, 255))
    Image.alpha_composite(background, rgba).save(output_path)


def save_aligned_frames(sheet_path, out_dir, grid, alignment, target_height=248):
    sheet = np.asarray(Image.open(sheet_path).convert("RGB"))
    h, w = sheet.shape[:2]
    columns, rows = grid
    if alignment == "turn":
        alpha = key_green(sheet)[..., 3]
        occupied = np.count_nonzero(alpha > 128, axis=0) > 4
        runs = np.flatnonzero(np.diff(np.r_[False, occupied, False].astype(int)))
        pairs = list(zip(runs[::2], runs[1::2]))
        if len(pairs) != columns:
            raise RuntimeError(f"expected {columns} turn figures, got {pairs}")
        edges = [0] + [
            round((a[1] + b[0]) / 2) for a, b in zip(pairs, pairs[1:])
        ] + [w]
    else:
        edges = [round(i * w / columns) for i in range(columns + 1)]
    cell_h = h // rows
    raw = []
    for i in range(columns * rows):
        row, col = divmod(i, columns)
        cell = sheet[row * cell_h:(row + 1) * cell_h, edges[col]:edges[col + 1]]
        keyed = key_green(cell)
        x0, y0, x1, y1 = bounds_alpha(keyed)
        raw.append((keyed, (x0, y0, x1, y1)))
    first_h = raw[0][1][3] - raw[0][1][1]
    scale = target_height / first_h
    out_dir.mkdir(parents=True, exist_ok=True)
    canvas_w, canvas_h, baseline = 448, 352, 322
    frames, records = [], []
    walk_left_anchor = None
    for i, (rgba, bbox) in enumerate(raw):
        x0, y0, x1, y1 = bbox
        image = Image.fromarray(rgba[y0:y1, x0:x1], "RGBA")
        resized = image.resize(
            (round(image.width * scale), round(image.height * scale)),
            Image.Resampling.LANCZOS,
        )
        a = np.asarray(resized)
        x0, y0, x1, y1 = bounds_alpha(a)
        top = baseline - y1
        if alignment == "walk":
            if walk_left_anchor is None:
                walk_left_anchor = round(canvas_w * 0.24)
            left = walk_left_anchor
        else:
            left = round((canvas_w - resized.width) / 2)
        canvas = Image.new("RGBA", (canvas_w, canvas_h))
        canvas.alpha_composite(resized, (left, top))
        if left + x0 < 0 or left + x1 > canvas_w or top + y0 < 0 or top + y1 > canvas_h:
            raise RuntimeError(f"{alignment} frame {i} clips at the common canvas")
        path = out_dir / f"frame_{i:02d}.png"
        canvas.save(path)
        frames.append(path)
        records.append({
            "frame": i,
            "source_cell_xyxy": [edges[i % columns], (i // columns) * cell_h,
                                 edges[(i % columns) + 1], (i // columns + 1) * cell_h],
            "source_bounds": list(bbox),
            "canvas_xy": [left, top],
            "scale": round(scale, 5),
            "ground_y": baseline,
        })
    return records


def main():
    (OUT / "assets" / "poses").mkdir(parents=True, exist_ok=True)
    src = np.asarray(Image.open(SOURCE).convert("RGB"))
    # Hand-bounded individual poses in the user-provided turnaround collage.
    poses = {
        "typing_scene": ((420, 40, 1390, 970), [
            (455, 205), (470, 111), (535, 82), (678, 67), (837, 79),
            (1018, 118), (1161, 285), (1247, 485), (1330, 713),
            (1334, 918), (614, 924), (449, 871), (447, 603),
        ]),
        "idle_front": ((55, 1020, 420, 1560), [
            (77, 1167), (93, 1095), (157, 1054), (254, 1050),
            (350, 1085), (390, 1180), (402, 1463), (370, 1534),
            (99, 1530), (68, 1450),
        ]),
        "turn_side": ((410, 1020, 960, 1580), [
            (420, 1160), (466, 1070), (586, 1040), (713, 1050),
            (804, 1128), (892, 1260), (930, 1434), (872, 1532),
            (476, 1545), (420, 1460),
        ]),
        "turn_back": ((930, 1020, 1305, 1580), [
            (952, 1150), (1010, 1070), (1110, 1040), (1210, 1080),
            (1270, 1195), (1280, 1450), (1230, 1535), (980, 1534),
            (944, 1450),
        ]),
        "turn_threequarter": ((1280, 1020, 1735, 1585), [
            (1300, 1150), (1340, 1070), (1450, 1040), (1570, 1052),
            (1685, 1140), (1718, 1350), (1698, 1500), (1640, 1540),
            (1350, 1540), (1300, 1450),
        ]),
    }
    manifest = {
        "source_art": str(SOURCE),
        "source_sha256": __import__("hashlib").sha256(SOURCE.read_bytes()).hexdigest(),
        "source_policy": "original user art only; no Hunyuan assets or external image models",
        "poses": {},
        "walk_frames": [],
        "turn_frames": [],
    }
    for name, (box, polygon) in poses.items():
        cutout, details = grabcut_crop(src, box, polygon)
        path = OUT / "assets" / "poses" / f"{name}.png"
        cutout.save(path)
        details["asset"] = str(path)
        manifest["poses"][name] = details
    manifest["walk_frames"] = save_aligned_frames(
        WALK_SOURCE, OUT / "assets" / "walk", (4, 2), "walk"
    )
    manifest["turn_frames"] = save_aligned_frames(
        TURN_SOURCE, OUT / "assets" / "turn", (6, 1), "turn"
    )
    inspection = OUT / "inspection"
    inspection.mkdir(exist_ok=True)
    for name in ("typing_scene", "idle_front", "turn_side"):
        save_checker_preview(
            OUT / "assets" / "poses" / f"{name}.png",
            inspection / f"{name}_checker.png",
        )
    save_checker_preview(
        OUT / "assets" / "walk" / "frame_00.png", inspection / "walk_frame_00_checker.png"
    )
    save_checker_preview(
        OUT / "assets" / "turn" / "frame_00.png", inspection / "turn_frame_00_checker.png"
    )
    (OUT / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print("assets written to", OUT)
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
