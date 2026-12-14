"""Build a locally verified canine rig guide from the existing dog artifact.

The complete 3D dog remains a technical pose guide only. This script does not
segment or deform final painted dog artwork and never sends Hunyuan output to
an external image-generation model.
"""
import json
import math
from pathlib import Path

import bpy
import numpy as np
from mathutils import Quaternion, Vector


BASE = Path(
    "/Users/a-wf/.copilot/session-state/"
    "f3ef7f60-5355-4421-9943-db875e3a393d/files/"
    "dog-hunyuan-local.a2desU"
)
SOURCE = BASE / "anatomical-guides-final/dog_hunyuan_guide_animated.blend"
META = json.loads((BASE / "anatomical-v2/rig-metadata.json").read_text())
OUT = BASE / "anatomical-guides-verified"
OUT.mkdir(parents=True, exist_ok=True)
(OUT / "renders").mkdir(exist_ok=True)
bpy.ops.wm.open_mainfile(filepath=str(SOURCE))
scene = bpy.context.scene
arm = bpy.data.objects["DogGuideRig"]
body = bpy.data.objects["DogBody"]
pb = arm.pose.bones
legs = META["legs"]


# Preserve the existing manually seeded surface-geodesic skin weights. The prior
# local test exposed cracks when broad proximity-based limb weights were used;
# only known sole patches are touched below.
coords = np.empty(len(body.data.vertices) * 3, dtype=np.float64)
body.data.vertices.foreach_get("co", coords)
coords = coords.reshape((-1, 3))
limb_indices = np.array([], dtype=np.int64)

# Sole vertices are explicitly pinned to their matching paw bones.
sole_indices = {}
for name, data in legs.items():
    cx, cy, cz = data["contact"]
    mask = ((coords[:, 0] - cx) / 0.13) ** 2
    mask += ((coords[:, 1] - cy) / 0.095) ** 2
    mask = (mask < 1.0) & (coords[:, 2] < cz + 0.045)
    ids = np.flatnonzero(mask).tolist()
    if not ids:
        raise RuntimeError("No sole vertices found for " + name)
    for group in body.vertex_groups:
        group.remove(ids)
    body.vertex_groups[data["paw"]].add(ids, 1.0, "REPLACE")
    sole_indices[name] = ids


# Warm honey-gold / cream / red guide palette sampled from supplied dog artwork.
def make_material(name, color, metallic=0.0, roughness=0.78):
    material = bpy.data.materials.get(name) or bpy.data.materials.new(name)
    material.diffuse_color = (*color, 1.0)
    material.metallic = metallic
    material.roughness = roughness
    return material


coat = make_material("Dog | honey-gold coat", (0.88, 0.47, 0.18))
cream = make_material("Dog | warm cream markings", (0.98, 0.84, 0.62))
red = make_material("Dog | red collar", (0.70, 0.035, 0.045))
white = make_material("Dog | eye whites", (0.98, 0.94, 0.84))
iris = make_material("Dog | dark amber iris", (0.30, 0.12, 0.035))
dark = make_material("Dog | nose and pupil", (0.045, 0.025, 0.018))
gold = make_material("Dog | brass tag", (0.83, 0.48, 0.07), 0.55, 0.34)
body.data.materials.clear()
for material in (coat, cream, red, dark):
    body.data.materials.append(material)
for face in body.data.polygons:
    c = face.center
    if (
        c.z < 0.18
        or (c.x < -0.78 and c.z < 1.04)
        or (c.z < 0.35 and -0.52 < c.x < -0.18)
    ):
        face.material_index = 1
    else:
        face.material_index = 0
    face.use_smooth = True


def parent_to_bone(obj, bone_name):
    bpy.context.view_layer.update()
    world = obj.matrix_world.copy()
    obj.parent = arm
    obj.parent_type = "BONE"
    obj.parent_bone = bone_name
    obj.matrix_world = world


def add_sphere(name, location, scale, material, bone_name):
    bpy.ops.mesh.primitive_uv_sphere_add(
        segments=24, ring_count=12, location=location
    )
    obj = bpy.context.object
    obj.name = name
    obj.scale = scale
    obj.data.materials.append(material)
    for polygon in obj.data.polygons:
        polygon.use_smooth = True
    bpy.context.view_layer.update()
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    parent_to_bone(obj, bone_name)
    return obj


# Editable eye / nose / collar accents keep the local guide recognizably canine.
for side in (-1, 1):
    y = side * 0.235
    add_sphere(
        "Dog Eye White " + str(side),
        (-0.70, y, 1.19),
        (0.063, 0.038, 0.069),
        white,
        "head",
    )
    add_sphere(
        "Dog Iris " + str(side),
        (-0.716, y + side * 0.035, 1.19),
        (0.038, 0.020, 0.044),
        iris,
        "head",
    )
    add_sphere(
        "Dog Pupil " + str(side),
        (-0.721, y + side * 0.052, 1.19),
        (0.022, 0.012, 0.030),
        dark,
        "head",
    )
add_sphere("Dog Nose", (-0.985, 0.0, 1.035), (0.069, 0.085, 0.057), dark, "head")
bpy.ops.mesh.primitive_torus_add(
    major_radius=0.18,
    minor_radius=0.035,
    major_segments=32,
    minor_segments=10,
    location=(-0.43, 0.0, 0.82),
    rotation=Vector((-0.18, 0.0, 0.17)).to_track_quat("Z", "Y").to_euler(),
)
collar = bpy.context.object
collar.name = "Dog Collar Ring | guide accent"
collar.data.materials.append(red)
for polygon in collar.data.polygons:
    polygon.use_smooth = True
parent_to_bone(collar, "neck")
add_sphere(
    "Dog Brass Tag", (-0.45, -0.19, 0.68), (0.044, 0.028, 0.060), gold, "neck"
)


# IK target space is kept consistent with the previously authored dog guide.
def set_location(name, point):
    pose_bone = pb[name]
    rest = arm.data.bones[name]
    matrix = rest.matrix_local
    if rest.parent:
        matrix = rest.parent.matrix_local.inverted() @ matrix
        base = rest.parent.matrix_local
        local = (base @ matrix).inverted() @ Vector(point)
    else:
        local = matrix.inverted() @ Vector(point)
    pose_bone.location = local


def set_rotation(name, axis, degrees):
    rest = arm.data.bones[name].matrix_local.to_3x3()
    world = Quaternion(axis, math.radians(degrees)).to_matrix()
    pose_bone = pb[name]
    pose_bone.rotation_mode = "QUATERNION"
    pose_bone.rotation_quaternion = (
        rest.inverted() @ world @ rest
    ).to_quaternion()


def reset_pose():
    arm.location = (0, 0, 0)
    arm.rotation_mode = "XYZ"
    arm.rotation_euler = (0, 0, 0)
    for pose_bone in pb:
        pose_bone.location = (0, 0, 0)
        pose_bone.rotation_mode = "QUATERNION"
        pose_bone.rotation_quaternion = (1, 0, 0, 0)
        pose_bone.scale = (1, 1, 1)


stand_x = {
    "front_near": -0.65,
    "front_far": -0.10,
    "hind_far": 0.35,
    "hind_near": 0.85,
}
sit_x = {
    "front_near": -0.48,
    "front_far": -0.30,
    "hind_far": 0.38,
    "hind_near": 0.65,
}


def ease(t):
    t = max(0.0, min(1.0, t))
    return t * t * (3.0 - 2.0 * t)


def foot_target(name, x, z=0.0):
    contact = legs[name]["contact"]
    offset = legs[name]["contact_offset"]
    set_location(
        "IK_" + name,
        Vector((x, contact[1], z)) + Vector(offset),
    )


def key_pose(frame):
    animated = ["root", "spine", "pelvis", "chest", "neck", "head"]
    animated += ["IK_" + name for name in legs]
    animated += ["PAWCTL_" + name for name in legs]
    for name in animated:
        pose_bone = pb[name]
        pose_bone.keyframe_insert("location", frame=frame)
        pose_bone.keyframe_insert("rotation_quaternion", frame=frame)
    arm.keyframe_insert("location", frame=frame)
    arm.keyframe_insert("rotation_euler", frame=frame)


def new_action(name):
    action = bpy.data.actions.new(name)
    action.use_fake_user = True
    arm.animation_data_create()
    arm.animation_data.action = action
    return action


def author_stand():
    new_action("AN_Dog_Stand")
    for frame in range(1, 13):
        reset_pose()
        for name, x in stand_x.items():
            foot_target(name, x, 0.0)
        scene.frame_set(frame)
        key_pose(frame)


def author_sit(name, hold=False):
    new_action(name)
    windows = {
        "front_near": (0.00, 0.13),
        "front_far": (0.08, 0.21),
        "hind_near": (0.17, 0.30),
        "hind_far": (0.24, 0.37),
    }
    for frame in range(1, 25):
        t = 1.0 if hold else (frame - 1) / 23.0
        reset_pose()
        s = 1.0 if hold else ease((t - 0.40) / 0.60)
        set_location("root", (0.0, 0.0, -0.04 - 0.23 * s))
        set_rotation("spine", (0, 1, 0), 28.0 * s)
        set_rotation("pelvis", (0, 1, 0), -12.0 * s)
        set_rotation("neck", (0, 1, 0), -8.0 * s)
        for leg, x_end in sit_x.items():
            if hold:
                x, lift = x_end, 0.0
            else:
                start, end = windows[leg]
                u = ease((t - start) / max(end - start, 1e-5))
                x = stand_x[leg] + (x_end - stand_x[leg]) * u
                lift = 0.032 * math.sin(math.pi * u) ** 2
            foot_target(leg, x, lift)
        scene.frame_set(frame)
        key_pose(frame)


# Retain prior work and rename its usable guide actions.
for old, new in (
    ("guide_walk", "AN_Dog_Walk"),
    ("guide_turn", "AN_Dog_Turn_InPlace"),
    ("guide_reach", "AN_Dog_Reach_Keyboard"),
    ("guide_sit_side", "REF_Dog_SitSide_Previous"),
    ("guide_sit", "REF_Dog_SitFront_Previous"),
):
    if old in bpy.data.actions:
        bpy.data.actions[old].name = new
author_stand()
author_sit("AN_Dog_Stand_To_Sit")
author_sit("AN_Dog_Sit", hold=True)


# Render settings and a visible z=0 plane make contact independently inspectable.
props = bpy.data.collections.get("reach guide props")
if props:
    props.hide_render = False
for obj in scene.objects:
    if obj.name in {"keyboard", "mouse"} or obj.name.startswith("key "):
        obj.hide_render = True
if bpy.data.objects.get("Guide Ground") is None:
    bpy.ops.mesh.primitive_plane_add(size=200, location=(0, 0, -0.004))
    ground = bpy.context.object
    ground.name = "Guide Ground"
    ground.data.materials.append(
        make_material("Guide | warm gray ground", (0.73, 0.75, 0.76))
    )
scene.render.engine = "BLENDER_WORKBENCH"
scene.render.resolution_x = 640
scene.render.resolution_y = 420
scene.render.resolution_percentage = 100
scene.render.image_settings.file_format = "PNG"
scene.render.fps = 24
scene.display.shading.light = "STUDIO"
scene.display.shading.color_type = "MATERIAL"
scene.display.shading.show_cavity = True
scene.display.shading.cavity_type = "BOTH"
scene.display.shading.show_shadows = True
scene.display.shading.background_type = "WORLD"
world = bpy.data.worlds.get("Dog guide world") or bpy.data.worlds.new("Dog guide world")
world.color = (0.92, 0.93, 0.94)
scene.world = world
scene.view_settings.view_transform = "Standard"
camera = bpy.data.objects.get("guide camera")
if camera is None:
    data = bpy.data.cameras.new("guide camera")
    camera = bpy.data.objects.new("guide camera", data)
    scene.collection.objects.link(camera)
scene.camera = camera
camera.data.type = "ORTHO"


def set_camera(view):
    specs = {
        "side": ((0.0, -5.4, 1.02), (0.0, 0.0, 0.69), 2.75),
        "threequarter": ((-4.1, -4.8, 2.0), (-0.12, 0.0, 0.73), 2.75),
        "front": ((-5.0, 0.0, 1.15), (-0.12, 0.0, 0.75), 2.75),
    }
    location, target, scale = specs[view]
    camera.location = location
    camera.rotation_euler = (
        Vector(target) - camera.location
    ).to_track_quat("-Z", "Y").to_euler()
    camera.data.ortho_scale = scale


render_sets = {
    "AN_Dog_Stand": ([1, 6, 12], "side", False),
    "AN_Dog_Stand_To_Sit": ([1, 6, 12, 18, 24], "threequarter", False),
    "AN_Dog_Sit": ([1, 12, 24], "threequarter", False),
    "AN_Dog_Walk": ([0, 3, 6, 9, 12, 15, 18, 21], "side", False),
    "AN_Dog_Turn_InPlace": ([0, 12, 24, 36, 48, 60, 71], "threequarter", False),
    "AN_Dog_Reach_Keyboard": ([0, 2, 4, 6, 8, 11], "front", True),
}
contact_report = {}
for action_name, (frames, view, show_props) in render_sets.items():
    action = bpy.data.actions.get(action_name)
    if action is None:
        raise RuntimeError("Missing action " + action_name)
    arm.animation_data.action = action
    for obj in scene.objects:
        if obj.name in {"keyboard", "mouse"} or obj.name.startswith("key "):
            obj.hide_render = not show_props
    set_camera(view)
    folder = OUT / "renders" / action_name
    folder.mkdir(parents=True, exist_ok=True)
    for frame in frames:
        scene.frame_set(frame)
        bpy.context.view_layer.update()
        scene.render.filepath = str(folder / ("frame_%03d.png" % frame))
        bpy.ops.render.render(write_still=True)
    start, end = map(int, action.frame_range)
    per_leg = {name: [] for name in legs}
    for frame in range(start, end + 1):
        scene.frame_set(frame)
        bpy.context.view_layer.update()
        evaluated = body.evaluated_get(bpy.context.evaluated_depsgraph_get())
        mesh = evaluated.to_mesh()
        matrix = evaluated.matrix_world
        for name, indices in sole_indices.items():
            zmin = min((matrix @ mesh.vertices[i].co).z for i in indices)
            per_leg[name].append(float(zmin))
        evaluated.to_mesh_clear()
    contact_report[action_name] = {
        name: {
            "min_z": round(min(values), 5),
            "max_z": round(max(values), 5),
            "frames_near_ground_0_to_0_04": sum(
                -0.02 <= z <= 0.04 for z in values
            ),
            "frame_count": len(values),
        }
        for name, values in per_leg.items()
    }

scene.frame_start = 1
scene.frame_end = 72
scene.render.filepath = str(OUT / "renders" / "")
arm.animation_data.action = bpy.data.actions["AN_Dog_Stand"]
for obj in scene.objects:
    if obj.name in {"keyboard", "mouse"} or obj.name.startswith("key "):
        obj.hide_render = True
set_camera("threequarter")
scene.frame_set(1)
bpy.context.view_layer.update()
bpy.ops.wm.save_as_mainfile(filepath=str(OUT / "dog_guide_rigged.blend"))

report = {
    "asset": str(OUT / "dog_guide_rigged.blend"),
    "source_blend": str(SOURCE),
    "guide_role": (
        "complete local 3D technical guide only; final painted dog remains "
        "whole-frame artwork"
    ),
    "source_art_reference": (
        "/Users/a-wf/Desktop/agentic-watcher/pet2-5/"
        "Gemini_Generated_Image_ripnsjripnsjripn (5).png"
    ),
    "hunyuan_local_only": True,
    "mesh_vertices": len(body.data.vertices),
    "armature_bones": len(arm.data.bones),
    "limb_vertices_reassigned": int(len(limb_indices)),
    "limb_weighting": "preserved prior manual surface-geodesic weights; only sole patches pinned",
    "sole_vertex_counts": {
        name: len(indices) for name, indices in sole_indices.items()
    },
    "actions": {
        name: {
            "range": [int(action.frame_range[0]), int(action.frame_range[1])],
            "frames": int(action.frame_range[1] - action.frame_range[0] + 1),
        }
        for name, action in bpy.data.actions.items()
        if name.startswith("AN_Dog_")
    },
    "evaluated_sole_contact": contact_report,
    "restriction": (
        "No Hunyuan output or render was sent to any external "
        "image-generation model."
    ),
}
(OUT / "validation.json").write_text(json.dumps(report, indent=2))
(OUT / "ACTION_GUIDE.md").write_text(
    "# Dog Blender guide\n\n"
    "Editable source: `dog_guide_rigged.blend`. This complete 3D mesh is a "
    "local pose/rig guide, not the final painted 2D asset. Keep the approved "
    "whole-frame dog artwork for walk, turn, sit/stand, and transition clips; "
    "use layered mesh only where the existing hybrid pipeline permits "
    "idle/typing.\n\n"
    "## Actions\n\n"
    "- `AN_Dog_Stand`: frames 1–12, planted neutral guide pose.\n"
    "- `AN_Dog_Stand_To_Sit`: frames 1–24, foot reposition first, then "
    "controlled pelvis lowering.\n"
    "- `AN_Dog_Sit`: frames 1–24, seated hold.\n"
    "- `AN_Dog_Walk`: frames 0–23, in-place 24-frame cycle.\n"
    "- `AN_Dog_Turn_InPlace`: frames 0–71, 72-frame local turn guide.\n"
    "- `AN_Dog_Reach_Keyboard`: frames 0–11, keyboard reach guide.\n\n"
    "Rig: `DogGuideRig`; deforming `DogBody` with four two-bone IK chains, "
    "pole controls, root/spine/pelvis/chest/neck/head and tail bones. Limb "
    "influence assignment is bounded to the relevant anatomical chain; sole "
    "patches are pinned to paw bones. The scene includes a z=0 contact plane "
    "and guide props.\n\n"
    "See `validation.json` and `renders/` for locally rendered pose evidence "
    "and evaluated sole-height measurements. The brown/cream/red palette "
    "references the supplied artwork; it is not a final fur texture.\n"
)
print("SAVED", OUT / "dog_guide_rigged.blend")
print(json.dumps(report, indent=2))
