"""`crow release` for the fake `crow`: one repo's records, kept in crow.json.

Like the real one it has no verb that tags, approves or deploys. A case plants a
record under `[crow.releases.v1.4.0]`; what it leaves out is filled in here. What
is in a release comes from the case's git remote, so a push shows at once.
"""
import copy, re, subprocess


def run(argv, db, repo, remote):
    """(JSON to print, or None, and an error)."""
    git = lambda *a: subprocess.run(["git", "--git-dir", remote, *a], capture_output=True, text=True).stdout.strip()
    opts, words, i = {}, [], 0
    while i < len(argv):
        a = argv[i]
        if a.startswith("--") and "=" in a:
            k, v = a.split("=", 1); opts.setdefault(k, []).append(v)
        elif a.startswith("--") and a not in ("--remove", "--move") and i + 1 < len(argv):
            i += 1; opts.setdefault(a, []).append(argv[i])
        elif a.startswith("--"):
            opts[a] = [True]
        else:
            words.append(a)
        i += 1
    opt = lambda k, d=None: opts.get(k, [d])[-1]
    records, on = db.setdefault("releases", {}), bool((db.get("flags") or {}).get("release.approvals"))
    head = git("rev-parse", "refs/heads/main")
    now = "2026-12-22T18:00:00Z"

    def changes(since, commit):
        out = []
        for line in git("log", "--first-parent", "--reverse", "--format=%H\x1f%s\x1f%cI", f"{since}..{commit}").splitlines():
            sha, title, at = line.split("\x1f")
            m = re.search(r" \(#(\d+)\)$", title)
            out.append({"id": f"#{m[1]}" if m else sha[:12], "pr": int(m[1]) if m else None, "title": title[:m.start()] if m else title, "commits": [sha], "merged_at": at,
                        "url": f"https://github.com/{repo}/pull/{m[1]}" if m else None})
        return out

    def last_tag():
        return (git("tag", "--sort=-v:refname", "--list", "v*").splitlines() or [""])[0]

    def full(version):
        r = records[version]
        r.setdefault("commit", head); r.setdefault("since", last_tag())
        for k in ("holds", "questions", "after", "reads", "tests", "notes", "given"):
            r.setdefault(k, [])
        for k in ("session", "page", "stopped", "live"):
            r.setdefault(k, None)
        r.setdefault("recipe", {"version": 1, "status": "draft"}); r.setdefault("watch", {"state": "planned", "detail": "Not tagged yet", "red_jobs": []})
        r.setdefault("changes", changes(r["since"], r["commit"]))
        return r

    def shown(version):
        """The record as `crow release show` prints it, with what the card offers."""
        r = copy.deepcopy(full(version))
        given = r.pop("given")
        for x in r["reads"]:
            x.setdefault("approval", "a-reads" if "reads" in given else None)
        for t in r["tests"]:
            t.setdefault("approval", None)
        locks = (["The recipe isn't approved"] if r["recipe"]["status"] == "draft" else []) + [f"On hold: {h['reason']}" for h in r["holds"] if not h.get("cleared")] \
            + [f"Not answered: {q['question']}" for q in r["questions"] if not q.get("cleared")] + ["A check failed"] * any(n["kind"] == "check" and n.get("result") == "failed" for n in r["notes"]) \
            + ["No checks yet"] * (not any(n["kind"] == "check" for n in r["notes"])) + [f"Baseline missing: {n['name']}" for n in r["notes"] if n["kind"] == "baseline" and n.get("result") == "missing"]
        r.update(id=f"{repo}@{version}", repo=repo, version=version, since_commit=git("rev-parse", f"{r['since']}^{{commit}}"), blockers=[x for x in locks if x.startswith(("On hold", "Not answered"))])
        offers = [{"kind": "recipe", "title": "Approve the recipe", "locks": []}] * (r["recipe"]["status"] == "draft") + [{"kind": "reads", "title": f"Approve {len(r['reads'])} read-only checks", "locks": []}] * bool([x for x in r["reads"] if not x["approval"]]) \
            + [{"kind": "tag", "title": f"Tag and deploy {version}", "locks": locks}] + [{"kind": "tests", "title": t["title"], "locks": []} for t in r["tests"] if t.get("does") and not t["approval"]]
        r["card"] = {"headline": "Not ready to tag" if locks else "Ready to tag", "approvals": {"offers": offers, "given": [{"kind": k, "state": "In force"} for k in given], "stopped": None} if on else None}
        return r

    verb = words[1] if len(words) > 1 else ""
    if verb == "recipe":
        if words[2:3] == ["set"]:
            db["recipe"] = {"version": (db.get("recipe") or {}).get("version", 0) + 1, "status": "draft", "saved": True}
        return (db["recipe"], None) if db.get("recipe") else (None, f"{repo} has no recipe yet. Write one and save it with `crow release recipe set`.")
    if verb == "list":
        rows = [shown(v) for v in records]
        return {"releases": [{**{k: r[k] for k in ("id", "repo", "version", "commit", "since", "blockers", "session", "page")}, "state": r["watch"]["state"], "headline": r["card"]["headline"],
                              "waits_on_you": on, "change_count": len(r["changes"]), "live_at": (r["live"] or {}).get("at")} for r in rows], "unreadable": []}, None
    if verb == "urls":
        return {"urls": [], "unreadable": []}, None
    if verb == "changes":
        since, commit = opt("--since") or last_tag(), git("rev-parse", (opt("--commit") or "main") + "^{commit}")
        return {"repo": repo, "commit": commit, "since": since, "since_commit": git("rev-parse", since + "^{commit}"), "changes": changes(since, commit), "warnings": []}, None
    version = (opt("--release") or "").partition("@")[2]
    if not version or not opt("--release").startswith(repo + "@"):
        return None, "--release is owner/name@version"
    if verb == "plan":
        records.setdefault(version, {**({"recipe": {k: db["recipe"][k] for k in ("version", "status")}} if db.get("recipe") else {})})
        r = full(version)
        if opt("--move"):
            r.update(commit=git("rev-parse", (opt("--commit") or "main") + "^{commit}"), given=[]); r["changes"] = changes(r["since"], r["commit"])
        r.update({k: opt("--" + k) for k in ("session", "page") if opt("--" + k)})
        r["reads"] += [{"check": c} for c in opts.get("--read", [])]
        return {"release": shown(version), "warnings": []}, None
    if version not in records:
        return None, f"no release {repo}@{version}: plan it with `crow release plan`"
    r = full(version)
    change = opt("--change")
    if change and not change.startswith("#") and change.isdigit():
        change = "#" + change
    if change and change not in [c["id"] for c in r["changes"]]:
        return None, f"{change} isn't in this release"
    if verb == "hold":
        r["holds"].append({"id": f"h{len(r['holds']) + 1}", "change": change, "reason": opt("--reason"), "at": now, "cleared": None})
    elif verb == "ask":
        r["questions"].append({"id": f"q{len(r['questions']) + 1}", "change": change, "question": opt("--question"), "at": now, "cleared": None})
    elif verb == "clear":
        for x in r["holds"] + r["questions"]:
            if x["id"] == opt("--id"):
                x["cleared"] = {"at": now, "note": opt("--note")}
    elif verb == "order":
        r["after"].append(opt("--after"))
    elif verb == "add-read":
        r["reads"].append({"check": opt("--check"), "added_after_plan": True})
    elif verb == "note":
        kind, name = opt("--kind"), opt("--name")
        rows, key = (r["tests"], "title") if kind == "test" else (r["notes"], "name")
        old = next((x for x in rows if x[key] == name and (kind == "test" or x["kind"] == kind)), None)
        new = {key: name, "result": opt("--result"), "note": opt("--note"), **({"does": opt("--does"), "effects": opts.get("--effect", [])} if kind == "test" else {"kind": kind, "commit": r["commit"]})}
        if old:
            rows.remove(old)
        if not opt("--remove"):
            rows.append(new)
    elif verb not in ("show", "watch"):
        return None, f"Unexpected argument '{verb}'\nUsage: crow release <plan|changes|hold|ask|clear|order|watch|add-read|note|urls|list|show|recipe>"
    return {"release": shown(version)}, None
