// Images on disk (crow#1631 and the SDK view's previews): what an image's
// bytes are, and the session's copy of an image the agent opened.
//
// A tool call that opened an image carries a reference to it, never its bytes
// (`AgentRuntimeItem.images`). The bytes go to the session's artifact folder,
// where `GET /artifacts/<session>/<name>` serves them: the one folder crowd
// serves, so the agent's reads never widen what a browser can fetch.
//
// Node built-ins only, like every file the runner loads before a start.

import { createHash } from 'node:crypto';
import { closeSync, constants, fstatSync, lstatSync, mkdirSync, openSync, readFileSync, writeFileSync } from 'node:fs';
import { isAbsolute, join } from 'node:path';

/** A PNG, JPEG, GIF or WebP from its first bytes, else null. The file's name says nothing. */
export function sniffImageType(bytes) {
  const at = (i, list) => list.every((b, k) => bytes[i + k] === b);
  if (!bytes || bytes.length < 3) return null;
  if (bytes.length >= 8 && at(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return 'image/png';
  if (at(0, [0xff, 0xd8, 0xff])) return 'image/jpeg';
  if (bytes.length >= 6 && (at(0, [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]) || at(0, [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]))) return 'image/gif';
  if (bytes.length >= 12 && at(0, [0x52, 0x49, 0x46, 0x46]) && at(8, [0x57, 0x45, 0x42, 0x50])) return 'image/webp';
  return null;
}

/** The largest image kept for a preview, as crowd's upload route caps a file. */
export const MAX_VIEWED_IMAGE_BYTES = 10 * 1024 * 1024;

const EXTENSIONS = { 'image/png': 'png', 'image/jpeg': 'jpg', 'image/gif': 'gif', 'image/webp': 'webp' };

// A regular file's bytes, or null. Opened without blocking, so a FIFO the
// agent named can't hang the runner, and measured on the open file.
function readImageFile(path) {
  const fd = openSync(path, constants.O_RDONLY | (constants.O_NONBLOCK || 0));
  try {
    const info = fstatSync(fd);
    return info.isFile() && info.size <= MAX_VIEWED_IMAGE_BYTES ? readFileSync(fd) : null;
  } finally {
    closeSync(fd);
  }
}

/**
 * Keeps images the agent opened in `dir`, the session's artifact folder:
 * `save({data})` (base64) or `save({path})` (absolute) → the contract's image
 * reference, or null when it isn't a PNG, JPEG, GIF or WebP, is too large, or
 * can't be read or written. A preview is a convenience: it never fails a call.
 *
 * The name is the content's (`viewed-<sha256 prefix>.<ext>`), so an image
 * opened twice is kept once, and one rewritten since keeps both looks.
 * `Artifacts.isViewedImage` knows the name, to leave these out of the
 * Artifacts strip: keep the two alike.
 */
export function viewedImageSaver(dir) {
  if (typeof dir !== 'string' || !isAbsolute(dir)) return () => null;
  return ({ data, path } = {}) => {
    try {
      let bytes = null;
      if (typeof data === 'string' && data) {
        if (data.length <= 4 * Math.ceil(MAX_VIEWED_IMAGE_BYTES / 3)) bytes = Buffer.from(data, 'base64');
      } else if (typeof path === 'string' && isAbsolute(path)) bytes = readImageFile(path);
      const mediaType = bytes && sniffImageType(bytes);
      if (!mediaType) return null;
      const sha256 = createHash('sha256').update(bytes).digest('hex');
      const name = `viewed-${sha256.slice(0, 32)}.${EXTENSIONS[mediaType]}`;
      mkdirSync(dir, { recursive: true });
      // The agent can write here too: don't follow a link it put in the way.
      if (!lstatSync(dir).isDirectory()) return null;
      try {
        writeFileSync(join(dir, name), bytes, { flag: 'wx' });
      } catch (e) {
        if (!e || e.code !== 'EEXIST') throw e; // kept already
      }
      return { media_type: mediaType, byte_length: bytes.length, sha256, name };
    } catch (_) {
      return null;
    }
  };
}

/** A tool item's `images` for `saved` references: undefined, not empty, when there is none. */
export function imageRefs(saved) {
  const seen = new Set();
  const refs = saved.filter((r) => r && !seen.has(r.name) && seen.add(r.name));
  return refs.length ? refs : undefined;
}
