---
description: Show an image or video in Crow's Artifacts panel — pass the file path as the argument
---

Make the image or video at `$ARGUMENTS` visible in Crow's Artifacts panel (in
the session detail pane):

1. If the `CROW_ARTIFACTS_DIR` environment variable is empty, this isn't a Crow
   session — tell the user and stop.
2. Otherwise copy `$ARGUMENTS` into `$CROW_ARTIFACTS_DIR` (create the directory
   if needed), keeping a clear filename and its own extension (e.g.
   `diagram.png`, `demo.mp4`): the extension decides whether Crow shows an
   image or plays a video.
3. Confirm the filename and that it now shows in Crow's Artifacts panel.

Supported types: PNG, JPG, GIF, WEBP, SVG images and MP4, WEBM, MOV videos. The
directory is ephemeral and lives outside the git worktree.
