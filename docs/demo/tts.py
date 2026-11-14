# Narration → per-segment WAVs + segments.json (durations). Uses kokoro-onnx (local neural TTS).
import json, sys, os, soundfile as sf
from kokoro_onnx import Kokoro
here = os.path.dirname(os.path.abspath(__file__)); out = os.path.join(here, "build"); os.makedirs(out, exist_ok=True)
model = sys.argv[1] if len(sys.argv) > 1 else "/tmp/kokoro"
k = Kokoro(os.path.join(model, "kokoro-v1.0.onnx"), os.path.join(model, "voices-v1.0.bin"))
segs = []
for s in json.load(open(os.path.join(here, "narration.json"))):
    audio, sr = k.create(s["text"], voice=os.environ.get("VOICE", "am_michael"), speed=1.0, lang="en-us")
    f = os.path.join(out, f"{s['id']}.wav"); sf.write(f, audio, sr)
    segs.append({"id": s["id"], "file": f, "duration": round(len(audio) / sr, 2)}); print(s["id"], segs[-1]["duration"])
json.dump(segs, open(os.path.join(out, "segments.json"), "w"), indent=1)
print("total", round(sum(x["duration"] for x in segs), 1))
