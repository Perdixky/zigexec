"""Generate the chip mesh or three fallback images in Blender 5.3 background mode."""

import gzip
import math
import struct
import sys
from pathlib import Path

import bpy
from mathutils import Vector

args = sys.argv[sys.argv.index("--") + 1 :]
out = Path(args[0]).resolve()
out.mkdir(parents=True, exist_ok=True)
quality = "draft" not in args
web = "mesh" in args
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


def material(name, color, metal=0.0, rough=0.3, glow=0):
    mat = bpy.data.materials.new(name)
    inputs = mat.node_tree.nodes.get("Principled BSDF").inputs
    inputs["Base Color"].default_value = (*color, 1)
    inputs["Metallic"].default_value = metal
    inputs["Roughness"].default_value = rough
    inputs["Emission Color"].default_value = (*color, 1)
    inputs["Emission Strength"].default_value = glow
    return mat


silicon = material("Silicon", (0.034, 0.049, 0.11), 0.81, 0.18, 0.32)
titanium = material("Titanium", (0.24, 0.26, 0.29), 0.9, 0.34)
nickel = material("Nickel", (0.53, 0.57, 0.62), 0.95, 0.19)
dark = material("Graphite", (0.046, 0.05, 0.058), 0.75, 0.25)
ceramic = material("Black ceramic", (0.011, 0.014, 0.019), 0.45, 0.33)
board = material("Solder mask", (0.014, 0.065, 0.062), 0.57, 0.25, 0.26)
trace = material("Substrate traces", (0.057, 0.21, 0.18), 0.61, 0.24, 0.31)
gold = material("Gold", (1, 0.51, 0.106), 0.88, 0.27, 0.105)
copper = material("Copper", (1, 0.255, 0.035), 0.78, 0.23, 0.33)
amber = material("Amber", (1, 0.205, 0.006), 0.56, 0.24, 0.59)
ink = material("Etch", (0.57, 0.60, 0.63), 0.35, 0.45, 0.42)
layers = {"lid": [], "die": [], "substrate": []}
centers = {"substrate": -1.185, "die": 0, "lid": 1.155}
instances = {}
patterns = {"substrate": [], "die": []}
pattern_faces = set()
PAD_PITCH = 0.095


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
        modifier.segments = 2 if web else 5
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


def array(name, positions, dims, mat, *, pads=False):
    vertices, faces = [], []
    a, b, c = (x / 2 for x in dims)
    for x, y, z in positions:
        if web and pads:
            patterns[layer].append((z + c, mat, x - a, y - b, 2 * a, 2 * b))
            continue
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
    if vertices:
        return mesh(name, vertices, faces, mat)


def sides(edge):
    # Rotate one edge counterclockwise around the package.
    for _ in range(4):
        yield from edge
        edge = [(-y, x) for x, y in edge]


def outline(r, cut):
    return list(sides([(-r + cut, -r), (r - cut, -r)]))


def pin_grid():
    # A single mesh for all turned pins, including shoulders and tapered tips.
    profile = [
        (0.019, -1.54),
        (0.039, -1.485),
        (0.039, -1.215),
        (0.066, -1.19),
        (0.066, -1.148),
    ]
    ring = [
        (math.cos(i * math.tau / 12), math.sin(i * math.tau / 12)) for i in range(12)
    ]
    verts, faces = [], []
    grid = [(i * 0.216, j * 0.216, 0) for i in range(-9, 10) for j in range(-9, 10) if (i, j) != (9, 9)]
    for u, v, _ in ([(0, 0, 0)] if web else grid):
        for row, (r, z) in enumerate(profile):
            k = len(verts)
            verts.extend((u + r * x, v + r * y, z) for x, y in ring)
            if row == 0:
                faces.append(list(reversed(range(k, k + 12))))
            else:
                for a in range(12):
                    b = (a + 1) % 12
                    faces.append((k + a - 12, k + b - 12, k + b, k + a))
    pins = mesh("Pin grid", verts, faces, gold)
    if web:
        instances[pins] = grid
    for face in pins.data.polygons:
        face.use_smooth = len(face.vertices) == 4


def substrate():
    extrude("Laminate", outline(2.07, 0.11), -1.105, 0.116, ceramic, 0.012)
    extrude("Buried copper", outline(2.07, 0.11), -1.044, 0.014, copper, 0.004)
    extrude("Substrate", outline(2.07, 0.11), -0.995, 0.088, board, 0.013)
    extrude("Pad frame", outline(1.62, 0.065), -0.946, 0.014, gold, 0.005)
    interposer = extrude("Silicon interposer", outline(1.60, 0.06), -0.93, 0.023, silicon, 0.007)
    pattern_faces.add(interposer)
    array(
        "Landing pads",
        (
            (i * PAD_PITCH, j * PAD_PITCH, -0.916)
            for i in range(-16, 17)
            for j in range(-16, 17)
            if i and j
        ),
        (0.043, 0.043, 0.014),
        gold,
        pads=True,
    )
    # Populate the perimeter with small passive components and fan-out traces.
    for side in range(4):
        angle = side * math.pi / 2
        lines = [(i * 0.04, -1.81, -0.95) for i in range(-40, 41) if i % 9 != 0]
        array("Traces", lines, (0.012, 0.39, 0.005), trace).rotation_euler.z = angle
        sockets = [i * 0.126 for i in range(-12, 13) if abs(i) not in (4, 5, 10)]
        array(
            "Capacitors",
            [(x, -1.836, -0.91) for x in sockets],
            (0.085, 0.155, 0.072),
            dark,
        ).rotation_euler.z = angle
        array(
            "Terminations",
            [(x, y, -0.91) for x in sockets for y in [-1.936, -1.736]],
            (0.089, 0.058, 0.076),
            nickel,
        ).rotation_euler.z = angle
        array(
            "Vias",
            [(i * 0.087, -2.011, -0.95) for i in range(-19, 20)],
            (0.032, 0.031, 0.006),
            gold,
        ).rotation_euler.z = angle
        array(
            "Test pads",
            [(x, y, -0.95) for x in [1.77, 1.9] for y in [1.77, 1.9]],
            (0.084, 0.084, 0.01),
            gold,
        ).rotation_euler.z = angle
    pin_grid()


def lid():
    # Stamped retention tabs under a raised, chamfered heat spreader.
    left = [
        (-1.68, -1.87),
        (-1.24, -1.87),
        (-1.24, -1.56),
        (-0.77, -1.56),
        (-0.77, -1.87),
    ]
    contour = list(sides(left + [(-x, y) for x, y in reversed(left)]))
    extrude("Seal", contour, 0.99, 0.076, ceramic, 0.022)
    extrude("Flange", contour, 1.084, 0.128, nickel, 0.021)
    extrude("Shoulder", outline(1.636, 0.255), 1.164, 0.092, dark, 0.028)
    extrude("Rim", outline(1.614, 0.243), 1.212, 0.068, nickel, 0.027)
    extrude("Heat spreader", outline(1.59, 0.233), 1.26, 0.081, titanium, 0.034)
    for i in range(4):
        array(
            "Tab details",
            [(x, -1.762, 1.148) for x in [-1.497, 1.497]],
            (0.166, 0.045, 0.005),
            dark,
        ).rotation_euler.z = i * math.pi / 2
    # Enamel monogram and laser-etched package markings.
    for points in [
        [(9, 2), (39, 2), (33, 10), (3, 10)],
        [(15, 13), (30, 13), (17, 23), (2, 23)],
        [(7, 26), (37, 26), (31, 34), (1, 34)],
    ]:
        shape = [
            ((x - 20) * 0.055, (18 - y) * 0.055 + 0.13) for x, y in reversed(points)
        ]
        extrude("Inlay", shape, 1.307, 0.018, copper, 0.007)
        extrude("Monogram", shape, 1.327, 0.028, amber, 0.01)
    bpy.ops.object.text_add(location=(-1.28, -1.324, 1.301))
    text = bpy.context.object
    layers[layer].append(text)
    text.data.body = "ZIGEXEC"
    text.data.size = 0.194
    text.data.space_character = 1.18
    text.data.materials.append(ink)
    array(
        "Lot code",
        [(0.67 + i * 0.021, -1.253, 1.302) for i in range(29) if i % 7 not in (1, 5)],
        (0.012, 0.142, 0.002),
        ink,
    )
    extrude(
        "Index", [(1.158, 1.37), (1.37, 1.158), (1.37, 1.37)], 1.302, 0.003, ink, 0.001
    )


def die():
    # The micrograph is schematic. Repeated logic blocks, memory banks and
    # interconnects are drawn as coplanar quads batched by process layer.
    violet = material("Oxide", (0.29, 0.11, 0.31), 0.67, 0.23, 0.57)
    blue = material("Nitride", (0.065, 0.20, 0.42), 0.66, 0.22, 0.57)
    cyan = material("Passivation", (0.065, 0.37, 0.41), 0.62, 0.22, 0.65)
    bronze = material("Metallization", (0.61, 0.163, 0.029), 0.72, 0.25, 0.65)
    extrude("Copper edge", outline(1.748, 0.047), -0.068, 0.045, copper, 0.012)
    extrude("Silicon", outline(1.763, 0.055), 0.005, 0.107, silicon, 0.012)
    extrude("Seal ring", outline(1.75, 0.044), 0.065, 0.024, amber, 0.006)
    face = extrude("Die", outline(1.721, 0.05), 0.078, 0.014, ceramic, 0.005)
    pattern_faces.add(face)
    pads = [
        (x, y, 0.087) for x, y in sides([(i * 0.063, -1.66) for i in range(-25, 26)])
    ]
    array("Bond pads", pads, (0.042, 0.042, 0.012), gold, pads=True)
    planes = {}

    def rect(mat, z, x, y, w, h):
        if web:
            patterns[layer].append((0.087 + 0.002 * z, mat, x, y, w, h))
            return
        points = planes.setdefault(mat, [])
        points.extend(
            (x + u, y + v, 0.087 + 0.002 * z)
            for u, v in [(0, 0), (w, 0), (w, h), (0, h)]
        )

    # Peripheral address lines and a copper bus between the two core banks.
    for i in range(5):
        d = 1.601 - 0.018 * i
        for axis in (-1, 1):
            rect(copper, 0, -d, axis * d, 2 * d, 0.008)
            rect(gold, 0, axis * d, -d, 0.008, 2 * d)
        rect(gold if i % 2 else amber, 0, -1.49, -0.052 + 0.024 * i, 2.98, 0.013)
    palette = [violet, blue, cyan, blue]

    def core(row, col):
        y = -1.49 if row == 0 else 0.09
        x = -1.49 + col * 0.764
        base = palette[(col + row * 2) % 4]
        detail = palette[(col + row * 2 + 1) % 4]
        rect(base, 0, x, y, 0.69, 1.40)
        # Cache banks and local wiring.
        cache = y if row == 0 else y + 0.89
        logic = y + 0.56 if row == 0 else y
        for i in range(3):
            for j in range(2):
                sx, sy = x + i * 0.232, cache + j * 0.26
                rect(silicon, 1, sx, sy, 0.219, 0.245)
                for k in range(9):
                    rect(detail, 2, sx + 0.015 + k * 0.022, sy + 0.014, 0.011, 0.218)
                rect(copper, 2, sx, sy, 0.219, 0.012)

        # Uneven footprints break up the regular banks with logic, registers
        # and routing channels. Mirror each pair around a common bus.
        def block(u, v, w, h, fill, wires, vertical=False):
            sx = x + (u if col % 2 == 0 else 0.69 - u - w)
            sy = logic + (v if row == 0 else 0.84 - v - h)
            rect(fill, 2, sx, sy, w, h)
            if vertical:
                for i in range(1, int(w / 0.018)):
                    rect(wires, 3, sx + i * 0.018, sy + 0.009, 0.008, h - 0.018)
            else:
                for i in range(1, int(h / 0.016)):
                    rect(wires, 3, sx + 0.009, sy + i * 0.016, w - 0.018, 0.007)

        rect(silicon, 1, x, logic, 0.69, 0.84)
        block(0.01, 0.01, 0.16, 0.21, base, blue, True)
        block(0.19, 0.01, 0.30, 0.12, bronze, copper)
        block(0.19, 0.15, 0.30, 0.07, base, detail)
        block(0.01, 0.25, 0.11, 0.27, bronze, base)
        block(0.145, 0.25, 0.345, 0.27, silicon, detail, True)
        rect(
            bronze,
            4,
            x + (0.243 if col % 2 == 0 else 0.297),
            logic + (0.31 if row == 0 else 0.383),
            0.15,
            0.147,
        )
        block(0.01, 0.55, 0.21, 0.27, detail, silicon)
        block(0.25, 0.55, 0.24, 0.27, base, copper, True)
        for j in range(6):
            block(
                0.55,
                0.01 + j * 0.138,
                0.124,
                0.105,
                bronze if j < 2 else silicon,
                detail,
            )
        for i in range(3):
            bus = x + (0.511 + i * 0.012 if col % 2 == 0 else 0.17 - i * 0.012)
            rect(copper, 4, bus, logic, 0.006, 0.84)
            if col != 3:
                rect(
                    copper if i == 1 else base,
                    1,
                    x + 0.704 + i * 0.02,
                    y,
                    0.011,
                    1.40,
                )
        rect(gold, 4, x, logic + (0.529 if row == 0 else 0.295), 0.69, 0.012)
        rect(copper, 4, x, cache + (0.52 if row == 0 else -0.03), 0.69, 0.018)

    for row in range(2):
        for col in range(4):
            core(row, col)

    for mat, points in planes.items():
        faces = [tuple(range(i, i + 4)) for i in range(0, len(points), 4)]
        mesh(mat.name, points, faces, mat)


for layer, build in [("substrate", substrate), ("die", die), ("lid", lid)]:
    build()


def surface_bytes(mat):
    inputs = mat.node_tree.nodes.get("Principled BSDF").inputs
    color = inputs["Base Color"].default_value[:3]
    return [round(c ** (1 / 2.2) * 255) for c in color] + [round(inputs["Roughness"].default_value * 255)]


def bake_patterns():
    """Pre-filter the coplanar details before they shrink to subpixel widths."""
    import numpy as np

    # Exactly 16 texels per contact pitch keeps each pad identical. Integrate
    # at 4x per axis to preserve the coverage of even the narrowest wires.
    size, span, samples = 640, 40 * PAD_PITCH, 4
    side = size * samples
    data = bytearray(struct.pack("<4sIf", b"ZXC1", size, span))
    for name, background in [("substrate", silicon), ("die", ceramic)]:
        surface = np.empty((side, side, 4), dtype=np.uint8)
        surface[:] = surface_bytes(background)
        for _, mat, x, y, w, h in sorted(patterns[name], key=lambda rect: rect[0]):
            x0, y0, x1, y1 = [round((p / span + 0.5) * side) for p in (x, y, x + w, y + h)]
            surface[y0:y1, x0:x1] = surface_bytes(mat)
        blocks = surface.reshape(size, samples, size, samples, 4)
        data.extend(blocks.mean(axis=(1, 3)).round().astype(np.uint8).tobytes())
    return data


def export_mesh():
    """Bake bevels, lettering and materials into one interleaved WebGL buffer."""
    deps = bpy.context.evaluated_depsgraph_get()
    batches = {None: bytearray()}
    # Each position is relative to its plate, in 1/10000 Blender units.
    for level, (name, center) in enumerate(centers.items(), -1):
        for obj in layers[name]:
            evaluated = obj.evaluated_get(deps)
            geom = evaluated.to_mesh()
            batch = batches.setdefault(obj if obj in instances else None, bytearray())
            world = evaluated.matrix_world
            rotation = world.to_3x3().inverted().transposed()
            inputs = obj.active_material.node_tree.nodes.get("Principled BSDF").inputs
            surface = surface_bytes(obj.active_material)
            metal = round(inputs["Metallic"].default_value * 127)
            patterned = obj in pattern_faces
            vertices = []
            for loop in geom.loops:
                p = world @ geom.vertices[loop.vertex_index].co
                p.z -= center
                n = (rotation @ loop.normal).normalized()
                # Tag only the flat top. Leave chamfers and sidewalls untextured.
                metal_tag = -metal if patterned and n.z > .999 else metal
                vertices.append(struct.pack(
                    "<4h4b4B", *(round(v * 10000) for v in p), level,
                    *(round(v * 127) for v in n), metal_tag, *surface,
                ))
            for face in geom.loop_triangles:
                for i in face.loops:
                    batch.extend(vertices[i])
            evaluated.to_mesh_clear()
    # Store one copy of repeated parts such as pins plus their grid of offsets.
    data = bake_patterns()
    for obj, batch in batches.items():
        offsets = instances[obj] if obj else [(0, 0, 0)]
        data.extend(struct.pack("<II", len(batch) // 16, len(offsets)))
        data.extend(batch)
        for offset in offsets:
            v = obj.matrix_world.to_3x3() @ Vector(offset) if obj else offset
            data.extend(struct.pack("<3f", *v))
    (out / "chip.bin").write_bytes(gzip.compress(data, mtime=0))


if web:
    export_mesh()
    sys.exit(0)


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
# Raking lights under the package catch the edges of the pins.
strip(-0.6, -4.4, -3.2, 3.5, 1.6, 123, target=(0, 0, -1.35))
strip(4.8, 0.8, -3.4, 3, 1.35, 158, target=(0, 0, -1.35))
bpy.ops.object.camera_add()
cam = bpy.context.object
scene.camera = cam
cam.data.type = "ORTHO"
cam.data.ortho_scale = 6.12
for name, height in centers.items():
    for key, objects in layers.items():
        for obj in objects:
            obj.visible_camera = key == name
    aim(cam, (5.8, -8, 5.85 + height), (0, 0, height))
    scene.render.filepath = str(out / name)
    bpy.ops.render.render(write_still=True)
