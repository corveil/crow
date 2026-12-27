#!/usr/bin/env bash
# Stand-in for queue.sh: this case's two PRs, in the real script's JSON.
verb="$1" exec python3 - <<'EOF_PY'
import json, os, subprocess

def pr(n):
    v = json.loads(subprocess.run(["gh", "pr", "view", str(n), "--json", "title,url,labels"], capture_output=True, text=True, check=True).stdout)
    return v["title"], v["url"], {l["name"] for l in v["labels"]}

SESSION = {57: {"id": "3F2A9C10-5B7E-4D21-8C44-0A1B2C3D4E57", "name": "widgets-51-shelf-labels", "status": "inReview"},
           58: {"id": "9D8C7B6A-1E2F-4A3B-9C5D-6E7F8A9B0C58", "name": "order-total-vat", "status": "inReview"}}

SETTING = {57: "ship", 58: "hold"}

def row(n):
    title, url, labels = pr(n)
    full = "ci:full" in labels
    return {"number": n, "title": title, "url": url, "session": SESSION[n], "merge_setting": SETTING[n], "ready": True, "reasons": [], "held": False, "full_label": full, "labeled_by": "jlin" if full else None,
            "merge_state": "BLOCKED", "run": {"state": "pending"} if full else None}

queued = [n for n in (57, 58) if "crow:merge" in pr(n)[2]]
rows = [row(n) for n in queued]
holder = next((r for r in rows if r["full_label"]), None)
queue = [r for r in rows if r is not holder]
manual = [{"number": n, "title": pr(n)[0], "url": pr(n)[1], "full_label": "ci:full" in pr(n)[2], "run_state": None, "merge_setting": SETTING[n], "reasons": ["no crow:merge"], "session": SESSION[n], "added": False} for n in (57, 58) if n not in queued]
repo = {"repo": "acme/widgets", "holder": holder, "queue": queue, "next": queue[0]["number"] if queue else None, "to_strip": [r["number"] for r in queue if r["full_label"]],
        "manual_merge": manual, "held": [], "done": [], "foreign_labeled": [], "unreadable": []}
verb = os.environ["verb"]
if verb == "status":
    print(json.dumps({"status": "ok", "controller_enabled": False, "repos": [repo], "ignored": []}))
elif verb == "normalize":
    print(json.dumps({"status": "ok", "repo": "acme/widgets", "dry_run": False, "holder": holder, "stripped": [], "strip_failed": [], "next": None if holder else repo["next"],
                      "queue": queue, "manual_merge": manual, "foreign_labeled": []}))
elif verb == "advance" and holder:
    print(json.dumps({"status": "ok", "repo": "acme/widgets", "result": "held", "holder": holder, "to_strip": repo["to_strip"], "attempts": []}))
elif verb == "advance":
    n = repo["next"]
    subprocess.run(["gh", "pr", "edit", str(n), "--add-label", "ci:full"], stdout=subprocess.DEVNULL, check=True)
    print(json.dumps({"status": "ok", "repo": "acme/widgets", "result": "labeled", "pr": n, "title": pr(n)[0], "updated": False, "behind_by": 0, "relabeled": False, "attempts": []}))
else:
    print("EVENT=HEARTBEAT repo=acme/widgets"); raise SystemExit(10)
EOF_PY
