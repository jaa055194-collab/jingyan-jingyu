"""Budget-fitted per-zone interior GLB export for jingyu_street3d_web.

Reuses the established pipeline of D:/jingyu-blender/scripts/export_glb.py (Blender master
sample_flat.blend, per-mesh decimation and texture downscale, one GLB per zone + shell) but with
explicit budget knobs so the output fits the WebView interior budget.

  blender-headless.cmd --factory-startup --python-exit-code 1 --python build-interior-glb.py \
      -- <outDir> <triPerMesh> <textureMax> [zonesCsv]

Writes <outDir>/shell.glb, <outDir>/<zone>.glb, <outDir>/asset-report.json and
<outDir>/anchors-blender.json. Does NOT save the master .blend. Exterior is intentionally excluded
(the street page draws its own exterior).
"""
import bpy
import sys
import os
import json
from mathutils import Vector

BLEND = r"D:\jingyu-blender\blend\sample_flat.blend"
OUT = sys.argv[sys.argv.index("--") + 1]
TRI = int(sys.argv[sys.argv.index("--") + 2])
TEX = int(sys.argv[sys.argv.index("--") + 3])
ONLY = (sys.argv[sys.argv.index("--") + 4].split(",") if len(sys.argv) > sys.argv.index("--") + 4 else [])

ZONES = {
 "ldk": (-12.5, 2.5, -1, 8), "corridor": (-12.5, 2.5, -2.5, -1),
 "bed2": (-12.5, -7.5, -8, -2.5), "study": (-7.5, -3, -8, -2.5),
 "guestbath": (-3, 0, -8, -2.5), "laundry": (0, 2.5, -8, -2.5),
 "master": (2.5, 9, -8, -1.5), "masterbath": (9, 12.5, -8, -4.5),
 "closet": (9, 12.5, -4.5, -1.5), "gallery": (2.5, 12.5, -1.5, 4),
 "foyer": (8.5, 12.5, 4, 8), "tea": (2.5, 8.5, 4, 8),
}
FURN_COLLS = {"Furniture", "Kitchen", "Assets", "Decor"}
SHELL_COLLS = {"Shell", "Glazing", "Doors"}

bpy.ops.wm.open_mainfile(filepath=BLEND)
os.makedirs(OUT, exist_ok=True)


def center(o):
    bb = [o.matrix_world @ Vector(c) for c in o.bound_box]
    return Vector((sum(v.x for v in bb) / 8, sum(v.y for v in bb) / 8, sum(v.z for v in bb) / 8))


def decimate_and_shrink():
    seen = set()
    for me in [o.data for o in bpy.data.objects if o.type == "MESH"]:
        if me.name in seen:
            continue
        seen.add(me.name)
        tris = sum(len(p.vertices) - 2 for p in me.polygons)
        if tris <= TRI:
            continue
        users = [o for o in bpy.data.objects if o.type == "MESH" and o.data == me]
        mc = me.copy()
        tmp = bpy.data.objects.new("dec_tmp", mc)
        bpy.context.scene.collection.objects.link(tmp)
        m = tmp.modifiers.new("Dec", "DECIMATE")
        m.ratio = TRI / tris
        bpy.context.view_layer.objects.active = tmp
        bpy.ops.object.modifier_apply(modifier=m.name)
        for o in users:
            o.data = mc
        bpy.data.objects.remove(tmp, do_unlink=True)
    for img in bpy.data.images:
        if img.source != "FILE" or not img.size[0]:
            continue
        if max(img.size) > TEX:
            img.scale(TEX, TEX)


def export(name, objs):
    for o in bpy.data.objects:
        o.select_set(False)
    for o in objs:
        o.select_set(True)
    if not objs:
        print("EMPTY", name)
        return None
    bpy.context.view_layer.objects.active = objs[0]
    path = os.path.join(OUT, name + ".glb")
    bpy.ops.export_scene.gltf(filepath=path, export_format="GLB", use_selection=True,
                              export_apply=True, export_yup=True, export_cameras=False,
                              export_lights=False, export_image_format="AUTO",
                              export_materials="EXPORT")
    size = os.path.getsize(path)
    print("EXPORTED", path, size)
    return {"file": name + ".glb", "bytes": size,
            "objects": len(objs), "tris": sum(sum(len(p.vertices) - 2 for p in o.data.polygons) for o in objs)}


decimate_and_shrink()
report = {"triPerMesh": TRI, "textureMax": TEX, "files": []}
shell = [o for o in bpy.data.objects if o.type == "MESH" and any(c.name in SHELL_COLLS for c in o.users_collection)]
r = export("shell", shell)
if r:
    report["files"].append({**r, "zone": "shell"})
for zn, (x0, x1, y0, y1) in ZONES.items():
    if ONLY and zn not in ONLY:
        continue
    objs = []
    for o in bpy.data.objects:
        if o.type != "MESH":
            continue
        if not any(c.name in FURN_COLLS for c in o.users_collection):
            continue
        c = center(o)
        if x0 <= c.x <= x1 and y0 <= c.y <= y1:
            objs.append(o)
    r = export(zn, objs)
    if r:
        report["files"].append({**r, "zone": zn})
report["totalBytes"] = sum(f["bytes"] for f in report["files"])
with open(os.path.join(OUT, "asset-report.json"), "w", encoding="utf-8") as f:
    json.dump(report, f, ensure_ascii=False, indent=1)
with open(os.path.join(OUT, "anchors-blender.json"), "w", encoding="utf-8") as f:
    json.dump({"zones": ZONES}, f, ensure_ascii=False, indent=1)
print("DONE tri=%s tex=%s total=%s MB" % (TRI, TEX, round(report["totalBytes"] / 1048576, 2)))
