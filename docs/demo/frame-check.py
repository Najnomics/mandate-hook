# Verify the demo is a live recording: extract one frame every 5 s and measure how much consecutive frames differ.
import json, os, subprocess, sys, glob
import numpy as np
from PIL import Image
here = os.path.dirname(os.path.abspath(__file__)); b = os.path.join(here, "build"); fd = os.path.join(b, "frames")
os.makedirs(fd, exist_ok=True); [os.remove(f) for f in glob.glob(os.path.join(fd, "*.png"))]
video = os.path.join(here, "mandate-hook-demo.mp4")
subprocess.run(["ffmpeg", "-loglevel", "error", "-i", video, "-vf", "fps=1/5", os.path.join(fd, "f%03d.png")], check=True)
tl = json.load(open(os.path.join(b, "timeline.json")))
demo = [s for s in tl if s["id"] not in ("intro", "architecture", "results", "closing")]
d0, d1 = demo[0]["start"], tl[[s["id"] for s in tl].index("results")]["start"]
frames = sorted(glob.glob(os.path.join(fd, "*.png")))
rows, same = [], 0
prev = None
for i, f in enumerate(frames):
    t = i * 5.0  # fps=1/5 → frame i covers t = 5 i (first frame at 0)
    a = np.asarray(Image.open(f).convert("L"), dtype=np.int16)
    if prev is not None:
        diff = np.abs(a - prev); changed = float((diff > 12).mean() * 100)
        seg = next((s["id"] for s in reversed(tl) if s["start"] <= t), "?")
        rows.append({"t": t, "segment": seg, "changed_pct": round(changed, 2), "demo": d0 <= t < d1})
        if d0 <= t < d1 and changed < 0.05: same += 1
    prev = a
demo_rows = [r for r in rows if r["demo"]]
print(f"frames {len(frames)}, demo-section pairs {len(demo_rows)}, identical-looking pairs (<0.05% pixels changed): {same}")
print("min/median changed % in demo:", min(r["changed_pct"] for r in demo_rows), sorted(r["changed_pct"] for r in demo_rows)[len(demo_rows) // 2])
json.dump(rows, open(os.path.join(b, "frame-check.json"), "w"), indent=1)
for r in rows: print(r)
sys.exit(1 if same else 0)
