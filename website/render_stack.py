"""Generate the three hero layers. Run with Blender 5.3 in background mode."""

import math
import sys
from pathlib import Path

import bpy
from mathutils import Vector

args = sys.argv[sys.argv.index("--") + 1 :]
out = Path(args[0]).resolve()
out.mkdir(parents=True, exist_ok=True)
quality = "draft" not in args
bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.render.engine = "CYCLES"
scene.cycles.samples = 42 if quality else 7
scene.cycles.max_bounces = 9
scene.cycles.use_denoising = True
scene.render.resolution_x = 1040 if quality else 640
scene.render.resolution_y = 676 if quality else 416
scene.render.resolution_percentage = 100
scene.render.film_transparent = True
scene.render.image_settings.file_format = "WEBP" if quality else "PNG"
scene.render.image_settings.quality = 85
scene.render.image_settings.color_mode = "RGBA"
scene.view_settings.view_transform = "Khronos PBR Neutral"
scene.view_settings.look = "None"
scene.world = bpy.data.worlds.new("Studio")
scene.world.color = (0.035, 0.035, 0.045)


def material(name, color, metal=0.0, rough=0.3, glass=0, glow=0):
    mat = bpy.data.materials.new(name)
    mat.use_nodes = True
    inputs = mat.node_tree.nodes.get("Principled BSDF").inputs
    inputs["Base Color"].default_value = (*color, 1)
    inputs["Metallic"].default_value = metal
    inputs["Roughness"].default_value = rough
    inputs["Transmission Weight"].default_value = glass
    inputs["Emission Color"].default_value = (*color, 1)
    inputs["Emission Strength"].default_value = glow
    return mat


alu = material("Titanium", (0.40, 0.42, 0.45), 0.98, 0.21)
nickel = material("Edge", (0.52, 0.56, 0.61), 0.99, 0.12)
dark = material("Graphite", (0.063, 0.067, 0.073), 0.83, 0.26)
ceramic = material("Black ceramic", (0.017, 0.019, 0.023), 0.46, 0.32)
glass = material("Smoked glass", (0.18, 0.20, 0.22), 0.25, 0.17, 0.68)
copper = material("Copper", (1, 0.155, 0.005), 0.72, 0.20)
resin = material("Amber", (1, 0.23, 0.005), 0.28, 0.15, 0.76, 0.19)
light = material("Pulse", (1, 0.12, 0.001), 0.08, 0.19, 0, 0.52)
logo = material("Mark", (1, 0.235, 0.006), 0.41, 0.195, 0.22, 0.47)
led = material("Filament", (1, 0.26, 0.002), 0.06, 0.13, 0, 1.12)
layers = {"sender": [], "operation": [], "receiver": []}


def mesh(name, points, faces, mat, bevel=0):
    geom = bpy.data.meshes.new(name)
    geom.from_pydata(points, [], faces)
    geom.update()
    ob = bpy.data.objects.new(name, geom)
    scene.collection.objects.link(ob)
    layers[layer].append(ob)
    geom.materials.append(mat)
    if bevel:
        modifier = ob.modifiers.new("Rounding", "BEVEL")
        modifier.width = bevel
        modifier.segments = 5
        modifier.harden_normals = True
        ob.modifiers.new("Normals", "WEIGHTED_NORMAL")
    return ob


def extrude(name, path, z, thickness, mat, bevel=0.01):
    n = len(path)
    points = [
        (x, y, h) for h in [z - thickness / 2, z + thickness / 2] for x, y in path
    ]
    faces = [list(reversed(range(n))), list(range(n, n * 2))]
    faces.extend((i, (i + 1) % n, n + (i + 1) % n, n + i) for i in range(n))
    return mesh(name, points, faces, mat, bevel)


def slab(z, size, radius, thickness, mat, bevel=0.015):
    pts = []
    for i in range(4):
        angle = (i + 0.5) * math.pi / 2
        r = (size / 2 - radius) * math.sqrt(2)
        for j in range(25):
            a = (i + j / 24) * math.pi / 2
            pts.append(
                (
                    r * math.cos(angle) + radius * math.cos(a),
                    r * math.sin(angle) + radius * math.sin(a),
                )
            )
    obj = extrude(mat.name, pts, z, thickness, mat, bevel)
    for p in obj.data.polygons[2:]:
        p.use_smooth = True
    return obj


def array(name, positions, dims, mat):
    vertices, faces = [], []
    a, b, c = (x / 2 for x in dims)
    for x, y, z in positions:
        offset = len(vertices)
        vertices.extend(
            (x + u, y + v, z + w)
            for w in [-c, c]
            for u, v in [(-a, -b), (a, -b), (a, b), (-a, b)]
        )
        faces.extend(
            tuple(offset + i for i in f)
            for f in [
                (3, 2, 1, 0),
                (4, 5, 6, 7),
                (0, 1, 5, 4),
                (1, 2, 6, 5),
                (2, 3, 7, 6),
                (3, 0, 4, 7),
            ]
        )
    return mesh(name, vertices, faces, mat)


layer = "receiver"
slab(-1.32, 3.94, 0.29, 0.14, dark, 0.05)
slab(-1.232, 3.99, 0.31, 0.04, nickel)
slab(-1.11, 4, 0.32, 0.21, ceramic, 0.03)
slab(-0.993, 4, 0.32, 0.04, alu)
slab(-0.96, 3.91, 0.28, 0.035, dark)
slab(-0.927, 3.72, 0.23, 0.042, ceramic)
array(
    "Contact grid",
    ((i * 0.075, j * 0.075, -0.897) for i in range(-23, 24) for j in range(-23, 24)),
    (0.034, 0.034, 0.036),
    alu,
)
array(
    "Heatsink",
    ((i * 0.05, -2, -1.111) for i in range(-32, 33)),
    (0.024, 0.025, 0.147),
    alu,
)
array(
    "Heatsink",
    ((2, i * 0.05, -1.111) for i in range(-32, 33)),
    (0.025, 0.024, 0.147),
    alu,
)
layer = "operation"
slab(-0.12, 3.93, 0.29, 0.057, copper, 0.02)
slab(0, 3.99, 0.31, 0.225, resin, 0.045)
slab(0.003, 3.8, 0.22, 0.045, light)
slab(0.107, 3.92, 0.285, 0.02, led, 0.009)
slab(0.127, 3.88, 0.265, 0.029, copper, 0.014)
slab(0.156, 3.75, 0.21, 0.037, dark)
array(
    "Contacts",
    ((i * 0.075, j * 0.075, 0.18) for i in range(-23, 24) for j in range(-23, 24)),
    (0.028, 0.028, 0.022),
    copper,
)
layer = "sender"
slab(0.98, 3.9, 0.28, 0.085, dark, 0.035)
slab(1.028, 3.944, 0.297, 0.028, alu, 0.012)
slab(1.093, 4, 0.33, 0.12, dark, 0.032)
slab(1.166, 4, 0.33, 0.032, nickel, 0.012)
slab(1.20, 3.97, 0.31, 0.049, ceramic)
slab(1.261, 4, 0.33, 0.11, glass, 0.037)
array(
    "Indicators",
    ((i * 0.083 + 1.21, -2.002, 1.095) for i in range(4)),
    (0.043, 0.004, 0.037),
    led,
)
# Raised zigexec monogram.
for points in [
    [(9, 2), (39, 2), (33, 10), (3, 10)],
    [(15, 13), (30, 13), (17, 23), (2, 23)],
    [(7, 26), (37, 26), (31, 34), (1, 34)],
]:
    shape = [((x - 20) * 0.065, (18 - y) * 0.065) for x, y in reversed(points)]
    extrude("Backing", shape, 1.335, 0.037, copper, 0.014).rotation_euler.z = 0.12
    extrude("Monogram", shape, 1.391, 0.081, logo, 0.024).rotation_euler.z = 0.12


def aim(ob, position, target=(0, 0, 0)):
    ob.location = position
    ob.rotation_euler = (
        (Vector(target) - Vector(position)).to_track_quat("-Z", "Y").to_euler()
    )


def strip(x, y, z, width, h, power, color=(1, 1, 1), target=(0, 0, 0)):
    source = bpy.data.lights.new("Softbox", "AREA")
    source.shape = "RECTANGLE"
    source.energy = power
    source.color = color
    source.size = width
    source.size_y = h
    obj = bpy.data.objects.new("Light", source)
    scene.collection.objects.link(obj)
    aim(obj, (x, y, z), target)


strip(-5, -2, 6, 5, 1, 430)
strip(3, 5, 4, 1.6, 6, 660, (0.84, 0.89, 1))
strip(-5.3, 4.6, 4, 2, 6, 49)
strip(5, -3, 1.4, 1, 5, 170)
strip(1, -6, 2, 3, 0.35, 150)
strip(0, -3.5, -1.5, 4, 1, 42)
strip(-5, 3, 1, 0.48, 5, 324)
strip(4, 1, 0, 0.14, 2, 32, (1, 0.17, 0.025))
strip(-2, -3, 0, 0.14, 2, 36, (1, 0.12, 0.01))
bpy.ops.object.camera_add()
cam = bpy.context.object
scene.camera = cam
cam.data.type = "ORTHO"
cam.data.ortho_scale = 5.92
for name, height in [("sender", 1.175), ("operation", 0), ("receiver", -1.13)]:
    for key, objects in layers.items():
        for obj in objects:
            obj.visible_camera = key == name
    aim(cam, (5.8, -8, 5.85 + height), (0, 0, height))
    scene.render.filepath = str(out / name)
    bpy.ops.render.render(write_still=True)
