---
name: crow-show-image
description: >-
  Surface an image or video you've generated (a diagram, chart, screenshot,
  rendered figure, or rendered clip) in Crow's Artifacts panel so the user can
  see it inline. Use whenever you produce a visual artifact worth showing.
---

# Crow: Show Image

Make an image or video you've generated visible in Crow's Artifacts panel (in
the session detail), so the user sees it inline instead of just a file path.

## When to use

Use this when you've produced something the user should see — a diagram you
drew, a chart, a screenshot, a rendered figure, or a video you rendered (a
screen recording, a demo, a film). Skip it for throwaway or intermediate files
the user didn't ask about.

Only works inside a Crow session, where `CROW_ARTIFACTS_DIR` is set.

## How

1. Confirm you're in a Crow session — `CROW_ARTIFACTS_DIR` must be non-empty.
   If it's unset, there's no Crow panel to show it in; skip this.
2. Copy the file into that directory (create it if needed), with a clear
   name. Keep the file's own extension: Crow decides from it whether to show
   an image or play a video, so a video saved as `.png` won't play.

   ```bash
   mkdir -p "$CROW_ARTIFACTS_DIR" && cp <file> "$CROW_ARTIFACTS_DIR/<name>.<ext>"
   # e.g. cp diagram.png "$CROW_ARTIFACTS_DIR/architecture.png"
   #      cp render/film.mp4 "$CROW_ARTIFACTS_DIR/launch-film.mp4"
   ```

3. Tell the user it's viewable in Crow's Artifacts panel. A video plays there
   with seeking when they click its tile.

Supported: PNG, JPG, GIF, WEBP, SVG images and MP4, WEBM, MOV videos. The
directory is ephemeral (cleared on restart) and lives outside the git worktree,
so it never pollutes commits.
