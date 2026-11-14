# Mux the Playwright recording + per-segment narration into docs/demo/mandate-hook-demo.mp4 (H.264 + AAC).
# Any action time that runs past a segment's narration is fast-forwarded (FF×) so the video stays ~5 minutes.
import json, os, subprocess
here = os.path.dirname(os.path.abspath(__file__)); b = os.path.join(here, "build")
m = json.load(open(os.path.join(b, "marks.json"))); segs = {s["id"]: s for s in json.load(open(os.path.join(b, "segments.json")))}
FF, PAD = 4.0, 0.8
total = float(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", m["video"]]))
marks = m["marks"]; bounds = [(x["id"], x["at"], (marks[i + 1]["at"] if i + 1 < len(marks) else total)) for i, x in enumerate(marks)]
vf, labels, audio, t_new = [], [], [], 0.0
# keep anything recorded before the first mark (page boot) at 1×
pieces = [(0.0, bounds[0][1], 1.0)] if bounds[0][1] > 0.05 else []
starts = {}
for sid, a, e in bounds:
    if sid == "end": continue
    narr = segs.get(sid, {}).get("duration", 0)
    cut = min(e, a + narr + PAD)
    starts[sid] = None
    pieces.append((a, cut, 1.0, sid))
    if e - cut > 0.3: pieces.append((cut, e, FF))
for i, p in enumerate(pieces):
    a, e, sp = p[0], p[1], p[2]
    if len(p) == 4: starts[p[3]] = t_new
    vf.append(f"[0:v]trim=start={a:.3f}:end={e:.3f},setpts=(PTS-STARTPTS)/{sp}[v{i}]"); labels.append(f"[v{i}]")
    t_new += (e - a) / sp
vf.append(f"{''.join(labels)}concat=n={len(labels)}:v=1:a=0,fps=30,format=yuv420p[v]")
inputs = ["-i", m["video"]]; amix = []
for j, (sid, t) in enumerate((k, v) for k, v in starts.items() if v is not None and k in segs):
    inputs += ["-i", segs[sid]["file"]]; ms = int(t * 1000)
    vf.append(f"[{j + 1}:a]aresample=48000,adelay={ms}|{ms}[a{j}]"); amix.append(f"[a{j}]")
vf.append(f"{''.join(amix)}amix=inputs={len(amix)}:normalize=0:duration=longest,apad=whole_dur={t_new:.2f},loudnorm=I=-16:TP=-1.5[a]")
out = os.path.join(here, "mandate-hook-demo.mp4")
cmd = ["ffmpeg", "-y", "-loglevel", "error", *inputs, "-filter_complex", ";".join(vf), "-map", "[v]", "-map", "[a]",
       "-c:v", "libx264", "-preset", "medium", "-crf", "24", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "160k", "-ar", "48000", "-ac", "2",
       "-t", f"{t_new:.2f}", "-movflags", "+faststart", out]
subprocess.run(cmd, check=True)
print(out, round(t_new, 1), "s")
