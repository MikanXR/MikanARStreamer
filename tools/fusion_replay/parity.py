"""Parity of the phone's live fusion against the editor's build of the same take.

usage: parity.py <editor.glb> <editor coverage dir> <phone.ply> <box lo,hi as 6 numbers> <voxel> [subject x,y,z table_y]

Within the box, shrunk by 3 cm so neither mesh's cut edge counts:
- phone -> editor: the share of the phone mesh's area within one voxel of the editor's mesh
- editor -> phone: the share of the editor mesh's area its coverage pass calls seen
  (every corner supported) within one voxel of the phone's mesh
Areas are measured by sampling each mesh about once per square millimetre
(PARITY_DENSITY samples per square metre overrides it, which a room needs) and
distances to the other mesh by its own dense samples.
"""
import json
import os
import struct
import sys

import numpy as np
from scipy.spatial import cKDTree


def read_glb(path):
    data = open(path, "rb").read()
    json_len = struct.unpack_from("<I", data, 12)[0]
    doc = json.loads(data[20:20 + json_len])
    bin_start = 20 + json_len + 8
    primitive = doc["meshes"][0]["primitives"][0]

    def accessor(index):
        acc = doc["accessors"][index]
        view = doc["bufferViews"][acc["bufferView"]]
        offset = bin_start + view.get("byteOffset", 0) + acc.get("byteOffset", 0)
        components = {"SCALAR": 1, "VEC3": 3}[acc["type"]]
        dtype = {5126: "<f4", 5125: "<u4", 5123: "<u2"}[acc["componentType"]]
        return np.frombuffer(data, dtype=dtype, count=acc["count"] * components, offset=offset).reshape(-1, components)

    return accessor(primitive["attributes"]["POSITION"]), accessor(primitive["indices"]).reshape(-1, 3).astype(np.int64)


def read_ply(path):
    data = open(path, "rb").read()
    end = data.index(b"end_header\n") + len(b"end_header\n")
    header = data[:end].decode()
    vertex_count = int(header.split("element vertex ")[1].split("\n")[0])
    face_count = int(header.split("element face ")[1].split("\n")[0])
    vertices = np.frombuffer(data, dtype="<f4", count=vertex_count * 6, offset=end).reshape(-1, 6)[:, :3]
    faces = np.frombuffer(data, dtype=np.dtype([("n", "u1"), ("i", "<u4", 3)]), count=face_count,
                          offset=end + vertex_count * 24)
    return vertices, faces["i"].astype(np.int64)


def sample(vertices, triangles, per_square_metre=float(os.environ.get("PARITY_DENSITY", 1e6)), seed=1):
    a, b, c = (vertices[triangles[:, k]] for k in range(3))
    areas = 0.5 * np.linalg.norm(np.cross(b - a, c - a), axis=1)
    rng = np.random.default_rng(seed)
    counts = rng.poisson(areas * per_square_metre)
    which = np.repeat(np.arange(len(triangles)), counts)
    r1 = np.sqrt(rng.random(len(which)))[:, None]
    r2 = rng.random(len(which))[:, None]
    points = (1 - r1) * a[which] + r1 * (1 - r2) * b[which] + r1 * r2 * c[which]
    return points, which, areas


DENSITY = float(os.environ.get("PARITY_DENSITY", 1e6))


def inside(points, lo, hi):
    return np.all((points >= lo) & (points <= hi), axis=1)


editor_vertices, editor_triangles = read_glb(sys.argv[1])
support = np.load(f"{sys.argv[2]}/support.npy")
phone_vertices, phone_triangles = read_ply(sys.argv[3])
box = np.array([float(v) for v in sys.argv[4].split(",")])
voxel = float(sys.argv[5])
lo, hi = box[:3] + 0.03, box[3:] - 0.03

# The phone mesh covers the whole walk; keep what reaches the box
phone_centroids = phone_vertices[phone_triangles].mean(axis=1)
phone_triangles = phone_triangles[inside(phone_centroids, box[:3] - 0.05, box[3:] + 0.05)]

editor_points, editor_which, _ = sample(editor_vertices, editor_triangles)
phone_points, phone_which, _ = sample(phone_vertices, phone_triangles, seed=2)
editor_tree = cKDTree(editor_points)
phone_tree = cKDTree(phone_points)

seen = np.all(support[editor_triangles] > 0, axis=1)


def report(name, region):
    phone_in = region(phone_points)
    editor_in = region(editor_points) & seen[editor_which]
    phone_distance = editor_tree.query(phone_points[phone_in])[0]
    editor_distance = phone_tree.query(editor_points[editor_in])[0]
    print(f"{name}:")
    print(f"  phone -> editor: {phone_in.sum() / 100 * 1e6 / DENSITY:.1f} cm2 of phone surface, "
          f"{100 * np.mean(phone_distance <= voxel):.1f}% within {voxel * 1000:.0f} mm, "
          f"p50 {np.median(phone_distance) * 1000:.1f} mm p90 {np.percentile(phone_distance, 90) * 1000:.1f} mm")
    print(f"  editor (seen) -> phone: {editor_in.sum() / 100 * 1e6 / DENSITY:.1f} cm2 of seen editor surface, "
          f"{100 * np.mean(editor_distance <= voxel):.1f}% within {voxel * 1000:.0f} mm, "
          f"p50 {np.median(editor_distance) * 1000:.1f} mm p90 {np.percentile(editor_distance, 90) * 1000:.1f} mm")
    unseen = region(editor_points) & ~seen[editor_which]
    print(f"  editor surface its coverage calls unseen (the sign fill's closed backs): {unseen.sum() / 100 * 1e6 / DENSITY:.1f} cm2")


print(f"editor {len(editor_triangles)} triangles, phone {len(phone_triangles)} triangles near the box")
report("box", lambda p: inside(p, lo, hi))
if len(sys.argv) > 6:
    subject = np.array([float(v) for v in sys.argv[6].split(",")])
    table_y = float(sys.argv[7])
    report("can (6 cm of the axis, 1 cm above the table)",
           lambda p: (np.hypot(p[:, 0] - subject[0], p[:, 2] - subject[2]) < 0.06) & (p[:, 1] > table_y + 0.01))
