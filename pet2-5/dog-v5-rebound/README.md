# painted-dog-c1 — rebound static masters and dependent transitions

Inspect `evidence/overview.png` (idle above type, black/checker at 320 and 191). These are source previews, not Watcher captures. `idle.png` and `type.png` are transparent 900-square masters. The matching ORAs contain positioned layers with alpha baked in. `inspection-only/` is scratch material, not a build input or deliverable for packaging.

Run `arch -x86_64 /usr/local/bin/python3 -B build.py` here with Pillow 10.2, NumPy and OpenCV 4.11. `assets/components` holds nine original keyed PNGs copied from v1, not repaired variants, paw overlays or portrait slices. The portrait was used for visual comparison only. `assets/walk`, `assets/turn` and registration matrices are retained from v4. `source_registration.json` identifies the original external art by name and digest; no external file is needed for rebuild. Edit `build.py` (bindings) and `motion.py` (motion and output); rebuilding rewrites generated masters, transitions, masks, manifest, layers, ORAs and previews. Manifest `sha256` keys are pack-relative paths for runtime inputs, masters, registration and builders. Fingerprint the manifest separately.

## Packager contract

Use `dog_atlas_rig.json` → `poses[mode]` in ascending z, normal source-over. Each `layer` is already masked and transformed, at (0,0) on the logical canvas. Use these directly for exact rest poses; do **not** apply transforms or masks again. Animate only deltas about each `worldPivot`. No inherited v4 rest angles.

Back to front: tail → far (L toes) → far_fold (L upper hind) → near_toes (R toes) → body → haunch (R upper hind, covering hip) → [keyboard → mouse in type only] → foreleg_L → foreleg_R → head including bib. Both forelegs are whole foreground layers. No separate paw pass. Lock props. Left/right are screen directions.

For source reconstruction: local pixel pivot to world pivot, uniform scale and clockwise degrees with y down. Before transforming, non-prop alpha = min(original, GaussianBlur(1.4, MinFilter(7, original))); multiply by the indicated local grayscale mask / 255 when present. Warp premultiplied using Pillow bicubic. Masks differ by pose, notably `far_fold`. The two parts of each rear leg are separately posed; the standing shins are omitted, not stretched. The chest overlaps the far fold and the collar overlaps both shoulders.

Idle forefeet meet groundY 820; tucked toes sit higher. Type uses a higher seated plane behind the props, with the keyboard's front lip extending below 820. Do not normalize height or force four-foot contact.

## Motion — 24 fps

- Schema `pet25d-dog-atlas-rig-v5-rebound`. `actions` uses inclusive 1-based frame counts, zero-based PNG names. Idle/type `motion.layers` specifies clockwise sinusoidal deltas in degrees about world pivots, t in seconds. All rest angles are zero; pin the resting body, split hind layers, props and idle forelegs. Head/tail move subtly, type paws rotate in opposition. No bob, no additional oscillation, no inherited pre-rotation. These are proposed bounds, not engine-tested limits.
- Base walk and turn only: apply `poseScaleNormalization.perFrameRegistrationMatrices` **once** to raw sprites, premultiplied cubic, clear rows >820. Do not additionally apply historical display multipliers. Separate base exposures remain 3 and 4 ticks respectively.
- `assets/transitions/walk_to_sit/`: 00–11 are walk 00 then turn 00, 01, 02, three ticks each, registered as above. Enter on walk 00, also resume there in reverse. 12–31 are atlas poses. Right foreleg supports throughout this segment; left lands first, far then near hind toes arc inward as the hip descends. Local head scale .62→.68; no whole-dog zoom. Frame 31 equals idle.
- `assets/transitions/idle_to_type/`: 00 equals idle, 11 equals type. Both forelegs lift over the arriving desk; hindquarters move together to the type plane (-90 px), not a fixed ground lock. The props slide up from below and stop before the final contact. Both sequences are already complete 900×900 composites. Play in `sequence` order or reversed, without bone transforms, clipping, registration, frame blending or simultaneous neutral layers.
- `evidence/{walk_to_sit,idle_to_type}_191_{black,checker}.png` contains every forward frame. Matching GIFs include reverse playback; the encoder may combine identical exposures. They are visual evidence only, never clip inputs.

The rigid atlas leaves a diagonal coat boundary across the belly and a more side-on right haunch than the portrait. The mouse paw rotates with the foreleg rather than flexing at the wrist. The change of drawing at 11→12 remains visible in muzzle direction, coat, tail and paw shapes. No numerical paw-lock claim or Watcher playback acceptance.
