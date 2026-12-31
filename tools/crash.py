"""Коротко печатает отчёт о падении: причину и стек упавшего потока."""
import json, sys
text = open(sys.argv[1]).read().split("\n", 1)[1]
r = json.loads(text)
print("ПАДЕНИЕ", r.get("exception"), r.get("termination"), r.get("asi"))
images = r["usedImages"]
frames = r.get("lastExceptionBacktrace") or r["threads"][r["faultingThread"]]["frames"]
for f in frames[:30]:
    print("  error:", images[f["imageIndex"]].get("name"), f.get("symbol"), f.get("sourceFile", ""), f.get("sourceLine", ""))
