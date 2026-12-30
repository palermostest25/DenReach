# Prints the crashed thread from a macOS .ips crash report.
import json, sys
_, body = open(sys.argv[1]).read().split("\n", 1)
d = json.loads(body)
print("exception:", d.get("exception"), d.get("asi"))
t = next((t for t in d["threads"] if t.get("triggered")), d["threads"][0])
for f in t["frames"][:22]:
    print("  ", d["usedImages"][f["imageIndex"]].get("name"), f.get("symbol", hex(f["imageOffset"])), f.get("sourceFile", ""), f.get("sourceLine", ""))
