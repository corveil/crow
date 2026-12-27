# Releases

Crow keeps one **record** per release and one **recipe** per repo ([ADR 0046](adr/0046-one-record-per-release-and-a-recipe-per-repo.md), part of [#2013](https://github.com/corveil/crow/issues/2013)). So far they only record: nothing here tags, approves or deploys. The verbs are in the [CLI guide](cli-reference.md#release-commands).

## The record

A record is one repo, one version, one commit, named `owner/name@version`. The version is the tag as it will be pushed.

```bash
crow release plan --release acme/api@v0.6.0
```

`plan` fetches `origin` in your local clone, pins the tip of the default branch (or `--commit`), finds the last tag, and lists every pull request and direct commit since. The last tag is the nearest one `origin` has that is named the same way: `v0.6.0` looks for `v` and a digit, `web-v1.0` for `web-v` and a digit. With no such tag, pass `--since`. A tag on the commit itself counts, so `v0.6.0` on the commit of `v0.6.0-rc.1` lists nothing and says so: pass `--since` with the last final release to see everything in it.

Run it again to list the changes again. The commit stays pinned unless you pass another `--commit` with `--move`. A start you chose with `--since` stays too, until you pass another one. A start Crow found is looked up again, and a warning says when it moved, as it does once a release candidate is tagged.

`origin`'s branches and tags decide, as they are now. A branch deleted there is gone, although your clone may still have its ref.

A release is **blocked** while `blockers` isn't empty:

| `kind` | Set by | Ends when |
|---|---|---|
| `hold` | `crow release hold` | `crow release clear --id h1` |
| `question` | `crow release ask` | `crow release clear --id q1 --note "<answer>"` |
| `after` | `crow release order --after <release>` | that release is live |

A hold blocks the whole release, also when it names one change: a pinned commit can't leave a change out.

## The recipe

A recipe is a JSON file that says how a repo releases. Every field:

```json
{
  "tag_starts": [
    {"workflow": "deploy.yml", "does": "Builds the image and deploys it to production"}
  ],
  "deploy": {"kind": "github_job", "workflow": "deploy.yml", "job": "Deploy to production"},
  "live": [
    {"kind": "version_url", "url": "https://api.example.com/version", "field": "build.version", "reports": "version"}
  ],
  "known_red": [
    {"workflow": "deploy.yml", "job": "Smoke test", "why": "Needs a VPN the runner doesn't have"}
  ],
  "publish": null,
  "lane": "acme-prod"
}
```

| Field | What it says |
|---|---|
| `tag_starts` | Every workflow a tag starts, and what it does. `[]`: a tag starts nothing. |
| `deploy` | The job that deploys, a `github_job`. A release is judged by this job, not by the color of the run. |
| `live` | How to tell which version is live: any of the three kinds. `[]` when only a command can tell; the session's agent then looks. |
| `known_red` | Jobs that are red on a good release, and why. Never the deploy job. |
| `publish` | For a repo with no deploy: the `release_files` a release has. |
| `lane` | The production system the repo deploys to, by the same name in every repo that shares it. One deploy at a time per lane. Needed with `deploy`. |

A recipe has a `deploy` or a `publish`, not both. It has neither only when a tag starts nothing.

There are three kinds of check:

| `kind` | Fields |
|---|---|
| `github_job` | `workflow` (a file in `.github/workflows`), `job` (the name GitHub shows) |
| `version_url` | `url` (`https`, no user name or password), `field` (the dotted path in a JSON answer; leave it out when the answer is plain text), `reports` (`version`, the default, or `commit`) |
| `release_files` | `files`: names on the GitHub release. `{version}` is the version without its leading `v`, `{tag}` the tag |

Anything else is refused with a reason, including a shell command and a field Crow doesn't know.

This repo has no deploy. Its recipe:

```json
{
  "tag_starts": [{"workflow": "release.yml", "does": "Tests, builds and signs Crow, and makes the GitHub release"}],
  "publish": {
    "kind": "release_files",
    "files": [
      "crow-{version}-macos-universal.tar.gz", "crow-{version}-macos-universal.tar.gz.sha256",
      "crow-{version}-macos-universal.zip", "crow-{version}-macos-universal.zip.sha256",
      "Crow-{version}-macos.app.zip", "Crow-{version}-macos.app.zip.sha256"
    ]
  }
}
```

Save one with `crow release recipe set --repo acme/api --file recipe.json`. It is a **draft** until the operator approves it, which [#2018](https://github.com/corveil/crow/issues/2018) adds. Each change is a new version and a draft again. A record keeps the version it was planned with, and shows the newest one beside it.

## The files

| Path | What |
|---|---|
| `~/Library/Application Support/crow/releases/records/<owner>/<name>/<version>.json` | One release |
| `~/Library/Application Support/crow/releases/recipes/<owner>/<name>.json` | One repo's recipe, every version |

A file that can't be read is moved to `….json.corrupt`. `crow release list` shows it under `unreadable`, and every command on that release or recipe says where it is. Repair the file and take off `.corrupt`, or delete it to start over. Crow won't start over by itself, because the record may say that a tag was already pushed.
