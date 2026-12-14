# Painted dog — rebound v5 cutout integration

The candidate dog uses the cat's existing WebGL2 textured-part path and
Canvas2D flipbooks, scheduler, native bridge and transparent panel. It is a
**2D rigid raster cutout**, not a Blender deformation rig. Cat assets and its
legacy motion/transition defaults are not replaced. Other species retain
their procedural renderer.

Implementation is a candidate; **v5 app playback and final visual acceptance
are not verified**. The user rejected v4's source anatomy. Earlier test
results, including the v4 cadence fix, do not establish acceptance of v5.
Main owns the final remaining tester invocation, reviews and replacement of
the existing manual-test app; the implementer performs none of those stages.

## Authoritative source and provenance

The self-contained rebound source pack (`PACK` below) is:

```
/Users/a-wf/.copilot/session-state/f3ef7f60-5355-4421-9943-db875e3a393d/files/dog-cat-pipeline.X7RoIL/dog-cutout-2d/atlas-rig-v5-rebound/
```

Read its `README.md`, `dog_atlas_rig.json`, `source_registration.json` and
`evidence/overview.png` for the artist's source contract and previews.
The approved pack uses:

- User component atlas `Gemini_Generated_Image_nyera2nyera2nyer.jpeg`,
  SHA-256 `493171209864cb703ffb762bd28328c7b5d36fe96bee5d403f4bee14b7ef3ede`.
- Original identity reference
  `pet2-5/Gemini_Generated_Image_ripnsjripnsjripn (5).png`,
  SHA-256 `5029e9eb7013224083e4f0c096042ece47cdcdb8298d9fc506f98a495d1c970b`.
- Original walk/turn sheets
  `pet2-5/walk/Gemini_Generated_Image_18p5ky18p5ky18p5.jpeg` and
  `pet2-5/walk/Gemini_Generated_Image_vciu2fvciu2fvciu.jpeg`.
- Original keyed components from v1, rebound into newly masked and positioned
  layers. **No repaired v4 hind-leg cap, v4 body placement, portrait slice or
  duplicated paw overlay is used.** The original portrait is a comparison
  reference only. Walk/turn source sprites and registration are retained.

`provenance` on the two runtime rigs records the manifest's pack-relative
`sha256` inventory, a separate manifest fingerprint, source policy, external
source names/digests and encoder settings. All supplied input fingerprints
are checked by the packager. The source-art builders **`PACK/build.py` and
`PACK/motion.py` must be included in reviewer scope**, along with
`PACK/dog_atlas_rig.json` and `PACK/source_registration.json`. They remain
session-scoped and are not executed or changed during runtime packaging.

The packer also retains the exact per-source registration matrices
on walk/turn data; they are **already baked into the runtime textures** and
must not be applied a second time.

No art generation, Blender execution, external service or license replacement
is part of this integration. The earlier guide
`dog-hunyuan-local.a2desU/anatomical-guides-verified/dog_guide_rigged.blend`
and `pet2-5/build_dog_guide_verified.py` are historical, unused by v5; their
Hunyuan license restrictions, including no use to improve another AI model,
remain unchanged. The earlier generated turn/sit sheet
`image-689ebb53118896de.png` (SHA-256
`813e1caa36d825adae9a17bee0a8caf09cb9b832e57f4b5b04c0fbffd3539d24`) and
keyboard-entry sheet `image-639ed288d52d60ab.png` (SHA-256
`8535904c8adcc349936fc75152b1e3ad4da03ba403a39ace67da6b5a94ccbfc4`) are
superseded, not v5 inputs. Their generator did not identify its provider/model.
Repository MIT and existing bundled third-party notices remain untouched.

## Packaging

`pet2-5/build_dog_atlas_runtime.py` adapts the existing packer to schema
`pet25d-dog-atlas-rig-v5-rebound`; it does not retain the rejected v4 rig
assembler. It reads, never overwrites or rebuilds, the source pack.

- Pose layers are the supplied **900×900 PNGs at (0,0)** in ascending z,
  encoded to lossless WebP without resizing, cropping, masking or transforming.
  Each layer has one independent bone at its declared world pivot.
- Base walk/turn alone receive their supplied affine matrix once, in
  premultiplied cubic space, then rows below 820 are cleared. Historical
  display-scale multipliers are not applied in addition.
- Transition sequences use the manifest's explicit ordered paths as complete
  composites. No registration, clipping, bone transform or blending is
  applied. Flipbook textures are sampled to 384×384 and losslessly encoded
  as WebP; this is not a claim of source-pixel parity after resampling.
- Zero-rest rotational motion is copied from `actions.*.motion.layers`.
  Pinned parts have no animation. No root bob or inherited v4 rest offsets.

Using an **existing** Python environment with Pillow, NumPy and OpenCV:

```sh
# From repository root; output must be outside the authoritative source pack.
arch -x86_64 python3 pet2-5/build_dog_atlas_runtime.py "$PACK" "$OUT"
node macos/CopilotAgentsMonitoring/scripts/import-pet25d-assets.mjs "$OUT" dog
```

The output directory is the source pack's sibling `v5-runtime-staging/`
(`rigs.js`, `walk.js`, `trans.js`, `totype.js`). The v4 source and staging
remain unchanged as history, not current runtime inputs.

The existing importer produces only these four allowlisted ES modules under
`macos/CopilotAgentsMonitoring/Sources/CopilotAgentsMonitoring/Resources/Pet3D/`:

| Resource | Imported bytes | Contents |
| --- | ---: | --- |
| `pet25d-dog-rigs.js` | 1926996 | `dog_front`, `dog_type`, pretransformed layers and provenance |
| `pet25d-dog-walk.js` | 1424016 | Eight registered walk sprites and separate nested six-sprite turn |
| `pet25d-dog-trans.js` | 2881023 | All 32 v5 WalkToSit frames |
| `pet25d-dog-totype.js` | 1457478 | All 12 v5 IdleToType frames |

No additional resource path, CSP relaxation or network access is required.
To retain lossless artwork, dog-only file caps in the importer and native
manifest are now 2 MiB (rigs), 1.5 MiB (walk), 3 MiB (trans) and 1.5 MiB
(totype), with a 12 MiB total payload cap. Other species' per-file caps and
third-party hash pins are unchanged. Final WebKit coverage must include
startup time, decoding and resource teardown for these larger textures.

## Runtime entry points and behavior

- Native `Pet3DSpecies.dog.rendersPainted` selects the existing painted
  **420×220 CSS-point panel**. Selecting Dog in the experimental pet UI
  activates the candidate; no separate preview app or feature flag is needed.
- `pet-boot.js` loads the four dog modules, registering the nested turn as
  **`dog_turn`**, alongside `dog_walk`, `dog_trans`, `dog_totype`.
- `loadRigs` / `spriteRig` in `pet25d.js` retain the **`dog-v5`** cutout contract,
  FPS, exposure and full-turn metadata. Incomplete/unsupported packs fail
  closed, as do image decode/WebGL failures; the existing native error/Retry
  path remains authoritative, not a silent substitution of old dog artwork.
  Species not in `PET25D_SPECIES` still use `pet3d.js`.
- `Pet.boneAnim` handles only the tagged dog's `dogCutoutRotate`: the
  manifest's clockwise sine delta in degrees about each world pivot. Both
  actions sample at 24fps and loop over two seconds; typing forelegs use
  their supplied opposed one-second periods. One unaccelerated action clock
  supplies t in seconds; activity pulses do not override these v5 bounds/timing.
- The rest matrices are identity. Body, split rear legs, props and idle
  forelegs stay pinned. Head/tail and typing forelegs have only their tiny
  declared rotations. The entire foreground forelegs draw after props;
  there is **no extra paw pass**, root bob, eye or blink layer.
- `Pet.renderCutoutTransition` draws **one pose at a time**, with no alpha
  cross-dissolve or global scale ramp. Walk-to-sit and turn first complete the
  current walk cycle to frame zero using the same captured walk blend for
  sprite cadence and root speed, clamped to panel margins. Preparation takes
  the remaining cycle fraction divided by that cadence; zero blend skips
  preparation rather than waiting indefinitely. Mesh-to-clip changes settle
  part deltas to neutral for 0.1s.
  Live actions restart at their authored neutral endpoint.
- Walk exposes eight sprites for three action frames each: 24fps / 3 =
  eight sprite changes/s, a one-second loop. The independent full turn plays
  all six sprites once at 24fps / 4 = six changes/s, then changes direction;
  it does not mirror the sit clip's midpoint.
- WalkToSit runs 32 frames at 24fps (1⅓s): indices 00–11 are registered
  walk00, turn00/01/02 exposed for three ticks each; indices 12–31 are the
  new atlas poses. Standing uses the reverse and resumes on walk00.
  IdleToType runs 12 frames at 24fps (0.5s), reversed for TypeToIdle.
  Walk↔Type still routes through Idle; queued requests finish their current
  clip first.
- Held state freezes dog transition progress and live-part clocks. Reduce
  Motion shows neutral parts and switches pose without running the cutout
  sequence; a running sequence resolves to its target. No blink substitute
  is invented. Hop/hearts still work outside Reduce Motion; eye-, ear- and
  tilt-only cues have no added artwork/motion. Sprite and part hops use the
  same vertical offset.

All dog resources share a **900×900** logical canvas and `[460,820]` anchor.
`headPx` is derived once from the new idle head layer's nonzero-alpha bounds
and shared by every action: the packaged value is **422 logical px**.
The existing engine's scale at 420×220 is `66/422 ≈ 0.15640`, making the full
logical canvas about **140.8 CSS px**, subject to its common width cap.
No per-pose height normalization
or v4 `311` calibration is retained. The ground line remains y=202.4 CSS px.
Do not use v4's 819px silhouette or four equal foot contacts as targets.

V5 idle forefeet meet 820 while tucked hind toes sit higher. Typing places
the seated plane 90 logical px higher, with the keyboard lip below 820;
neither layers nor complete transition frames are clipped to that line.
Preserve those authored proportions and planes at 1×/2× DPR and narrow
widths. The artist's **191px source sheets are inspection references**, not a
claim that the whole canvas must have that size in the native head-scaled panel.

## Independent acceptance handoff

No tests, build, app launch, screenshots or runtime validation were performed
by the implementer. The tester owns all playback, coverage and acceptance.
Existing dog tests may still target v4: replace old schema, component names,
`headPx:311`, root-bob, rest-angle and four-foot-ground assumptions. Retain
the independently reproduced cadence regression (phase .5, blend .5,
period 1s, elapsed .3s → phase .65 → frame 5), zero-blend handling, independent
`dog_turn` coverage and cat assertions. The last tester invocation belongs
to main; do not start another round automatically.

Suggested focused commands (repository root):

```sh
node --test macos/CopilotAgentsMonitoring/Tests/Pet3DRendererTests/pet25d.test.mjs \
  macos/CopilotAgentsMonitoring/Tests/Pet3DRendererTests/pet25d-dog.test.mjs
cd macos/CopilotAgentsMonitoring
swift test --filter 'Pet3D(Resource)?Tests'
# Logged-in macOS desktop session required:
PET3D_WEBKIT_SMOKE=1 swift test --filter Pet3DResourceTests
```

Required focused coverage:

1. Actual bundled bytes, decoded WebP images, offline allowlist and load
   failure; start/switch dog→cat→procedural species and back; dispose,
   context loss and Retry, without affecting the separate desktop pet.
2. Rest-pose parity against `PACK/idle.png` and `PACK/type.png`: compose the
   runtime layers at zero motion in ascending z, with no inherited masks,
   offsets, duplicate paws or clipping. Allow only documented raster sampling
   differences when comparing flipbook endpoints. Inspect the actual native
   panel too; source-level parity alone is not final visual acceptance.
   Check declared motion limits, pinned rear/body/props, idle forefeet and the
   raised typing plane rather than requiring four-foot ground lock.
3. Walk loop and independent turn in both directions near both margins;
   WalkToSit indices 11→12 (painted/articulated handoff), 30→31→live Idle,
   reverse standing, IdleToType 0/11 handoffs and reverse, Walk↔Type and
   rapid queued mode requests. Check scale, eye alignment, paw ground and
   absence of ghost silhouettes at the actual panel size. Assert supplied
   endpoint fingerprints (WalkToSit31 = idle, IdleToType00/11 = idle/type).
   Inspect, but do not claim perfect parity at, WalkToSit11→12.
4. Hold/release during both preparation and clip playback, Reduce Motion
   before/during transitions, hidden/inactive pause, click hop across a
   sprite/part handoff, finite in-bounds hit geometry and transparent corners.
5. Regress existing cat timing, IK, eye overlays, fade/U-turn behavior and
   procedural-species routing.

Remaining acceptance risks, not engineering blockers: the pack provides no
measured travel speed (`100` logical px/s is the saved staging estimate).
The diagonal belly seam, side-on right haunch and rigid mouse wrist remain.
WalkToSit11→12 changes the muzzle/tail/paw drawing visibly; there is no
perfect-parity or numerical paw-lock claim. Lossless source-layer textures
and resampled flipbook textures need native/Retina comparison at handoff.
There is no blink art. Only independent tests, review and the user's actual
app inspection can establish acceptance.

Main alone may replace the already-authorized manual-test candidate at
`/Users/a-wf/Applications/Agentic Watcher Dog Test/Agentic Watcher.app`;
this is not a request to install, release, publish or create another app.
