# Mux the continuous Playwright recording + per-segment narration into docs/demo/mandate-hook-demo.mp4 (H.264 + AAC).
# Each narration segment is one continuous slice of the live recording. If the live actions ran longer than the
# narration, the slice is played uniformly faster (never more than 2x); if shorter, its last frame is held.
import json, os, subprocess
here = os.path.dirname(os.path.abspath(__file__)); b = os.path.join(here, "build")
m = json.load(open(os.path.join(b, "marks.json"))); segs = {s["id"]: s for s in json.load(open(os.path.join(b, "segments.json")))}
MAXF, PAD = 2.0, 1.0
total = float(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", m["video"]]))
marks = m["marks"]; bounds = [(x["id"], x["at"], (marks[i + 1]["at"] if i + 1 < len(marks) else total)) for i, x in enumerate(marks)]
vf, labels, t_new, starts, report = [], [], 0.0, {}, []
for i, (sid, a, e) in enumerate(bounds):
    if sid == "end": continue
    narr = segs.get(sid, {}).get("duration", 0)
    L = e - a
    f = min(MAXF, max(1.0, L / (narr + PAD))) if narr else 1.0
    out_len = L / f
    hold = max(0.0, narr + PAD - out_len)
    starts[sid] = t_new
    vf.append(f"[0:v]trim=start={a:.3f}:end={e:.3f},setpts=(PTS-STARTPTS)/{f:.4f}" + (f",tpad=stop_mode=clone:stop_duration={hold:.2f}" if hold > 0.01 else "") + f"[v{i}]")
    labels.append(f"[v{i}]"); t_new += out_len + hold
    report.append({"id": sid, "start": round(t_new - out_len - hold, 2), "live": round(L, 1), "narration": narr, "speed": round(f, 2), "hold": round(hold, 1)})
for r in report: print(r)
json.dump(report, open(os.path.join(b, "timeline.json"), "w"), indent=1)
vf.append(f"{''.join(labels)}concat=n={len(labels)}:v=1:a=0,fps=30,format=yuv420p[v]")
inputs = ["-i", m["video"]]; amix = []
for j, (sid, t) in enumerate((k, v) for k, v in starts.items() if k in segs):
    inputs += ["-i", segs[sid]["file"]]; ms = int(t * 1000)
    vf.append(f"[{j + 1}:a]aresample=48000,adelay={ms}|{ms}[a{j}]"); amix.append(f"[a{j}]")
vf.append(f"{''.join(amix)}amix=inputs={len(amix)}:normalize=0:duration=longest,apad=whole_dur={t_new:.2f},loudnorm=I=-16:TP=-1.5[a]")
out = os.path.join(here, "mandate-hook-demo.mp4")
cmd = ["ffmpeg", "-y", "-loglevel", "error", *inputs, "-filter_complex", ";".join(vf), "-map", "[v]", "-map", "[a]",
       "-c:v", "libx264", "-preset", "medium", "-crf", "23", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "160k", "-ar", "48000", "-ac", "2",
       "-t", f"{t_new:.2f}", "-movflags", "+faststart", out]
subprocess.run(cmd, check=True)
print(out, round(t_new, 1), "s")
