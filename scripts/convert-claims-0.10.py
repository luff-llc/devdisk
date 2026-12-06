#!/usr/bin/env python3
# Run once per machine after upgrading to devdisk 0.10 (and pressroom 0.2): turns the claims
# devdisk 0.9 kept in ~/.local/state/devdisk/leases.json into Pressroom leases with `devdisk claim`,
# keeping each claim's owner, scope and remaining time. Expired claims and missing paths are skipped.
import json, os, subprocess, sys, datetime
path = os.path.expanduser("~/.local/state/devdisk/leases.json")
now = datetime.datetime.now(datetime.timezone.utc)
def ts(v):
    if isinstance(v, (int, float)):  # Swift Date default: seconds since 2001
        return datetime.datetime(2001,1,1,tzinfo=datetime.timezone.utc) + datetime.timedelta(seconds=v)
    return datetime.datetime.fromisoformat(v.replace("Z","+00:00"))
done = kept = 0
for l in json.load(open(path)):
    if not l["kind"].startswith("claim:"): continue
    left = int((ts(l["expiresAt"]) - now).total_seconds())
    if left <= 60 or not os.path.exists(l["id"]): continue
    args = ["devdisk","claim",l["id"],"--kind",l["kind"][6:],"--owner",l["owner"],"--ttl",f"{left}s"]
    if l.get("scope"): args += ["--scope", l["scope"]]
    r = subprocess.run(args, capture_output=True, text=True)
    if r.returncode == 0: done += 1
    else: kept += 1; print("FAILED", l["id"], r.stdout.strip(), r.stderr.strip(), file=sys.stderr)
print(f"converted {done}, failed {kept}")
