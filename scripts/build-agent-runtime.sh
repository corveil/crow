#!/usr/bin/env bash
# Build the Agent SDK runtime sidecar into crowd's resources (crow#1615).
#
#   bash scripts/build-agent-runtime.sh [--require]
#
# Reads Packages/CrowDaemon/agent-runtime/ and writes, all gitignored, into
# Packages/CrowDaemon/Sources/CrowDaemon/Resources/agent-runtime/:
#
#   agent-runtime.mjs         sidecar.mjs and the SDK, bundled into one ESM file
#   agent-runner.mjs          runner.mjs, the detached runner (crow#1618), bundled
#                             the same way
#   versions.json             protocol, runner_protocol, sdk_version,
#                             claude_code_version, node_min, codex_min,
#                             opencode_min, grok_min, antigravity_min, and
#                             harnesses (what the built runner's --check lists)
#   THIRD_PARTY_LICENSES/     the licence file of every third-party package in
#                             the bundle, copied from node_modules
#
# The folder's committed README.md keeps `swift build` working without npm.
#
# Without npm (or node), or when `npm ci` fails (offline), this prints one
# warning and exits 0, so `make daemon` still builds a crowd, which then keeps
# the bundle it had or reports "bundle missing". With --require
# (scripts/package-release.sh) it fails instead.
#
# The build fails when a bundled package has no licence file, or when any output
# file is Mach-O: the bundle must stay plain JavaScript, so release signing
# (macos-sign-notarize.sh, which signs Mach-O only) never has to know about it.
#
# It then runs both bundles it built, with stdin closed, and fails unless the
# first line is the hello with this build's protocol and SDK version (the
# sidecar as a stdio session, the runner with --check). A node older than node_min can't prove
# anything: that skips the run with a warning, or fails under --require.
#
# Env overrides (tests): AGENT_RUNTIME_SRC, AGENT_RUNTIME_OUT.
#
# bash 3.2 compatible (macOS /bin/bash).
set -euo pipefail

# is_macho / list_machos: the same Mach-O test release signing uses.
# shellcheck source=macos-sign-notarize.sh disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/macos-sign-notarize.sh"

AGENT_RUNTIME_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT_RUNTIME_SRC="${AGENT_RUNTIME_SRC:-$AGENT_RUNTIME_ROOT/Packages/CrowDaemon/agent-runtime}"
AGENT_RUNTIME_OUT="${AGENT_RUNTIME_OUT:-$AGENT_RUNTIME_ROOT/Packages/CrowDaemon/Sources/CrowDaemon/Resources/agent-runtime}"
AGENT_RUNTIME_SDK="@anthropic-ai/claude-agent-sdk"
# The generated names. Everything else in the output folder (README.md) is
# committed and left alone.
AGENT_RUNTIME_GENERATED="agent-runtime.mjs agent-runner.mjs versions.json THIRD_PARTY_LICENSES"
# 1 under --require: a node too old to run the bundle fails the build.
AGENT_RUNTIME_REQUIRE=0

agent_runtime_have_tools() {
  command -v npm >/dev/null 2>&1 && command -v node >/dev/null 2>&1
}

# `npm ci` wipes node_modules every time, so a `make daemon` loop would
# reinstall on every build. Skip it while node_modules matches the lockfile.
agent_runtime_install() {
  local src=$1
  local stamp="$src/node_modules/.crow-package-lock"
  if [ -f "$stamp" ] && cmp -s "$stamp" "$src/package-lock.json" \
    && [ -x "$src/node_modules/.bin/esbuild" ]; then
    echo "agent-runtime: node_modules matches package-lock.json; skipping npm ci"
    return 0
  fi
  echo "==> npm ci (agent-runtime)"
  # Explicit returns: the caller tests this function, which turns `set -e` off.
  ( cd "$src" && npm ci --no-audit --no-fund --omit=optional ) || return 1
  cp "$src/package-lock.json" "$stamp" || return 1
}

# Print one field of an installed package's package.json.
agent_runtime_package_field() {
  local package_json=$1 field=$2
  node -e '
    const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const v = process.argv[2].split(".").reduce((o, k) => (o == null ? o : o[k]), p);
    if (v == null || v === "") { console.error("missing " + process.argv[2] + " in " + process.argv[1]); process.exit(1); }
    process.stdout.write(String(v));
  ' "$package_json" "$field"
}

# The minimum Node, from this package's own `engines.node` (">=18.14.0").
agent_runtime_node_min() {
  local engines
  engines="$(agent_runtime_package_field "$1/package.json" engines.node)"
  case "$engines" in
    ">="[0-9]*.[0-9]*.[0-9]*) printf '%s' "${engines#>=}" ;;
    *) echo "ERROR: engines.node must read >=X.Y.Z (got: $engines)" >&2; return 1 ;;
  esac
}

# PROTOCOL_VERSION, read from bridge.mjs (which imports only node built-ins).
agent_runtime_protocol() {
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const m = await import(pathToFileURL(process.argv[1]).href);
    if (!Number.isInteger(m.PROTOCOL_VERSION)) { console.error("bridge.mjs exports no integer PROTOCOL_VERSION"); process.exit(1); }
    process.stdout.write(String(m.PROTOCOL_VERSION));
  ' "$1/bridge.mjs"
}

# RUNNER_PROTOCOL_VERSION, the runner socket protocol's (runner-core.mjs).
agent_runtime_runner_protocol() {
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const m = await import(pathToFileURL(process.argv[1]).href);
    if (!Number.isInteger(m.RUNNER_PROTOCOL_VERSION)) { console.error("runner-core.mjs exports no integer RUNNER_PROTOCOL_VERSION"); process.exit(1); }
    process.stdout.write(String(m.RUNNER_PROTOCOL_VERSION));
  ' "$1/runner-core.mjs"
}

# CODEX_VERSION_FLOOR, the oldest Codex the app-server client accepts
# (codex-app-server.mjs, crow#1872; it imports only node built-ins and
# claude-process.mjs). crowd's host check uses it when it is higher than its own.
agent_runtime_codex_min() {
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const m = await import(pathToFileURL(process.argv[1]).href);
    if (!/^[0-9]+\.[0-9]+\.[0-9]+$/.test(m.CODEX_VERSION_FLOOR || "")) { console.error("codex-app-server.mjs exports no X.Y.Z CODEX_VERSION_FLOOR"); process.exit(1); }
    process.stdout.write(m.CODEX_VERSION_FLOOR);
  ' "$1/codex-app-server.mjs"
}

# OPENCODE_VERSION_FLOOR, the oldest OpenCode the runner's server client accepts
# (opencode-server.mjs, crow#2036), used the same way.
agent_runtime_opencode_min() {
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const m = await import(pathToFileURL(process.argv[1]).href);
    if (!/^[0-9]+\.[0-9]+\.[0-9]+$/.test(m.OPENCODE_VERSION_FLOOR || "")) { console.error("opencode-server.mjs exports no X.Y.Z OPENCODE_VERSION_FLOOR"); process.exit(1); }
    process.stdout.write(m.OPENCODE_VERSION_FLOOR);
  ' "$1/opencode-server.mjs"
}

# GROK_VERSION_FLOORS, the oldest Grok Build of each major the runner accepts
# (grok-versions.mjs, crow#2042), as a JSON array.
agent_runtime_grok_min() {
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const m = await import(pathToFileURL(process.argv[1]).href);
    const v = m.GROK_VERSION_FLOORS;
    if (!Array.isArray(v) || !v.length || !v.every((x) => /^[0-9]+\.[0-9]+\.[0-9]+$/.test(x))) { console.error("grok-versions.mjs exports no X.Y.Z GROK_VERSION_FLOORS"); process.exit(1); }
    process.stdout.write(JSON.stringify(v));
  ' "$1/grok-versions.mjs"
}

# ANTIGRAVITY_VERSION_FLOOR, the oldest Antigravity the runner accepts
# (antigravity-versions.mjs, crow#2044).
agent_runtime_antigravity_min() {
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const m = await import(pathToFileURL(process.argv[1]).href);
    const v = m.ANTIGRAVITY_VERSION_FLOOR;
    if (!/^[0-9]+\.[0-9]+\.[0-9]+$/.test(v || "")) { console.error("antigravity-versions.mjs exports no X.Y.Z ANTIGRAVITY_VERSION_FLOOR"); process.exit(1); }
    process.stdout.write(v);
  ' "$1/antigravity-versions.mjs"
}

# The harnesses the built runner starts, as a JSON array, from what
# `<stage>/agent-runner.mjs --check` says (crow#1872): crowd gives a session the
# SDK runtime by default only when its harness is listed. Prints nothing when
# the runner can't say (it fails, or names none, as one older than crow#1872
# does); `versions.json` then has no `harnesses`, which crowd reads as claude.
agent_runtime_runner_harnesses() {
  node -e '
    const { execFileSync } = require("child_process");
    let out = "";
    try {
      out = execFileSync(process.execPath, [process.argv[1], "--check"],
        { encoding: "utf8", timeout: 20000, stdio: ["ignore", "pipe", "ignore"] });
    } catch (_) { process.exit(0); }
    let hello = null;
    try { hello = JSON.parse(out.split("\n")[0]); } catch (_) { process.exit(0); }
    const list = hello && hello.harnesses;
    if (Array.isArray(list) && list.length && list.every((h) => typeof h === "string" && /^[a-z][a-z0-9_-]*$/.test(h))) {
      process.stdout.write(JSON.stringify(list));
    }
  ' "$1/agent-runner.mjs"
}

# One line per third-party package in the bundle: its directory under
# node_modules, from esbuild's metafile. A package nested in another's
# node_modules gets its own line (its own directory and licence).
agent_runtime_bundled_packages() {
  local metafile=$1
  node -e '
    const meta = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const dirs = new Set();
    for (const input of Object.keys(meta.inputs || {})) {
      const m = input.match(/^(.*node_modules\/(?:@[^/]+\/)?[^/]+)\//);
      if (m) dirs.add(m[1]);
    }
    for (const d of [...dirs].sort()) console.log(d);
  ' "$metafile"
}

# The package's licence file, or nothing.
agent_runtime_license_file() {
  local dir=$1 f base
  for f in "$dir"/*; do
    [ -f "$f" ] || continue
    base="$(basename "$f" | tr '[:upper:]' '[:lower:]')"
    case "$base" in
      license|license.*|licence|licence.*|copying|copying.*) printf '%s' "$f"; return 0 ;;
    esac
  done
  return 1
}

# Copy every bundled package's licence into <dest>/THIRD_PARTY_LICENSES/<name>.md
# (a scoped package keeps its scope folder). Fails, naming them, when any
# package has none. Paths in the metafile are relative to <workdir>.
agent_runtime_copy_licenses() {
  local metafile=$1 workdir=$2 dest=$3
  local dir name license missing=""
  mkdir -p "$dest/THIRD_PARTY_LICENSES"
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    name="${dir##*node_modules/}"
    if ! license="$(agent_runtime_license_file "$workdir/$dir")"; then
      missing="$missing $name"
      continue
    fi
    mkdir -p "$(dirname "$dest/THIRD_PARTY_LICENSES/$name")"
    cp "$license" "$dest/THIRD_PARTY_LICENSES/$name.md"
    echo "Licence: $name ($(basename "$license"))"
  done < <(agent_runtime_bundled_packages "$metafile")
  if [ -n "$missing" ]; then
    echo "ERROR: no licence file in bundled package(s):$missing" >&2
    return 1
  fi
}

# Fail when any file in <dir> is Mach-O.
agent_runtime_require_no_macho() {
  local dir=$1 found
  found="$(list_machos "$dir")"
  if [ -n "$found" ]; then
    echo "ERROR: the agent runtime output must hold no Mach-O files:" >&2
    printf '  %s\n' "$found" >&2
    return 1
  fi
}

# Run <stage>/<entry> (agent-runtime.mjs by default) as a stdio session
# (`--cwd`, `--claude`, `--session-id`, stdin closed; agent-runner.mjs with
# `--check`) and check what it says first. esbuild's ESM output can fail at
# run time rather than build time (a bundled dependency's `require()` of a
# non-built-in module), so a bundle that built is not yet one that starts.
# Returns 0 when the first line is the hello with <protocol> and <sdk_version>
# and the process exits 0; 3 when this node is older than <node_min>, so the
# run would prove nothing; 1 otherwise, quoting the error it printed.
agent_runtime_smoke() {
  local stage=$1 protocol=$2 sdk_version=$3 node_min=$4 entry=${5:-agent-runtime.mjs}
  # shellcheck disable=SC2016 # ${...} below is JavaScript, not shell.
  node -e '
    const { spawn } = require("child_process");
    const fs = require("fs"), os = require("os"), path = require("path");
    const [script, protocol, sdk, nodeMin] = process.argv.slice(1);
    const name = path.basename(script);
    const parts = (v) => v.replace(/^v/, "").split(/[.+-]/).slice(0, 3).map(Number);
    const [have, need] = [parts(process.version), parts(nodeMin)];
    const i = have.findIndex((n, k) => n !== need[k]);
    if (i >= 0 && have[i] < need[i]) {
      console.error(`WARNING: Node ${process.version} is older than ${nodeMin}; the built ${name} was not run.`);
      process.exit(3);
    }
    const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "crow-agent-runtime-smoke-"));
    const args = name === "agent-runner.mjs"
      ? ["--check"]
      : ["--cwd", cwd, "--claude", "/nonexistent/claude", "--session-id", "00000000-0000-4000-8000-000000001632"];
    const child = spawn(process.execPath, [script, ...args], { stdio: ["ignore", "pipe", "pipe"] });
    let out = "", err = "";
    child.stdout.on("data", (d) => { out += d; });
    child.stderr.on("data", (d) => { err += d; });
    const done = (why) => {
      clearTimeout(timer);
      fs.rmSync(cwd, { recursive: true, force: true });
      if (!why) return;
      console.error(`ERROR: the built ${name} ${why}`);
      // The line naming the thrown error; node prints its stack after it.
      const lines = err.trim().split("\n").filter(Boolean);
      const thrown = lines.find((l) => /^[A-Za-z]*Error\b/.test(l));
      if (lines.length) console.error(thrown || lines.slice(-5).join("\n"));
      process.exit(1);
    };
    const timer = setTimeout(() => { child.kill("SIGKILL"); done("did not exit within 20 s"); }, 20000);
    child.on("error", (e) => done(`could not start: ${e.message}`));
    child.on("close", (code, signal) => {
      let hello = null;
      try { hello = JSON.parse(out.split("\n")[0]); } catch (_) { hello = null; }
      if (!hello || hello.type !== "hello") {
        return done(code === 0 ? "did not print hello first" : `exited (status ${code ?? signal}) before it said hello`);
      }
      if (hello.protocol !== Number(protocol)) return done(`said protocol ${hello.protocol}; this build is protocol ${protocol}`);
      if (hello.sdk_version !== sdk) return done(`said SDK ${hello.sdk_version}; this build bundles ${sdk}`);
      if (code !== 0) return done(`said hello, then exited (status ${code ?? signal})`);
      done(null);
      console.log(`agent-runtime: ${name} starts on Node ${process.version} and says hello (protocol ${hello.protocol}, SDK ${hello.sdk_version})`);
    });
  ' "$stage/$entry" "$protocol" "$sdk_version" "$node_min"
}

# Bundle into <stage>: agent-runtime.mjs, agent-runner.mjs, versions.json,
# THIRD_PARTY_LICENSES/.
agent_runtime_bundle() {
  local src=$1 stage=$2
  local sdk_json="$src/node_modules/$AGENT_RUNTIME_SDK/package.json"
  local sdk_version claude_code_version node_min protocol runner_protocol codex_min opencode_min grok_min antigravity_min harnesses entry out
  sdk_version="$(agent_runtime_package_field "$sdk_json" version)"
  claude_code_version="$(agent_runtime_package_field "$sdk_json" claudeCodeVersion)"
  node_min="$(agent_runtime_node_min "$src")"
  protocol="$(agent_runtime_protocol "$src")"
  runner_protocol="$(agent_runtime_runner_protocol "$src")"
  codex_min="$(agent_runtime_codex_min "$src")"
  opencode_min="$(agent_runtime_opencode_min "$src")"
  grok_min="$(agent_runtime_grok_min "$src")"
  antigravity_min="$(agent_runtime_antigravity_min "$src")"

  for entry in sidecar.mjs:agent-runtime.mjs runner.mjs:agent-runner.mjs; do
    out="${entry#*:}"
    entry="${entry%%:*}"
    echo "==> esbuild $out (SDK $sdk_version, protocol $protocol)"
    ( cd "$src" && ./node_modules/.bin/esbuild "$entry" \
        --bundle --platform=node --format=esm "--target=node$node_min" \
        "--define:__CROW_AGENT_SDK_VERSION__=\"$sdk_version\"" \
        --log-level=warning \
        "--metafile=$stage/.metafile.json" \
        "--outfile=$stage/$out" )
    # Both bundle the same SDK; the second pass rewrites the same files.
    agent_runtime_copy_licenses "$stage/.metafile.json" "$src" "$stage"
    rm -f "$stage/.metafile.json"
  done

  harnesses="$(agent_runtime_runner_harnesses "$stage")"
  node -e '
    const [protocol, runnerProtocol, sdk, claude, nodeMin, codexMin, opencodeMin, grokMin, antigravityMin, harnesses] = process.argv.slice(1);
    process.stdout.write(JSON.stringify({
      protocol: Number(protocol), runner_protocol: Number(runnerProtocol),
      sdk_version: sdk, claude_code_version: claude, node_min: nodeMin, codex_min: codexMin,
      opencode_min: opencodeMin, grok_min: JSON.parse(grokMin), antigravity_min: antigravityMin,
      harnesses: harnesses ? JSON.parse(harnesses) : undefined,
    }, null, 2) + "\n");
  ' "$protocol" "$runner_protocol" "$sdk_version" "$claude_code_version" "$node_min" "$codex_min" "$opencode_min" "$grok_min" "$antigravity_min" "$harnesses" \
    > "$stage/versions.json"

  agent_runtime_require_no_macho "$stage"

  for entry in agent-runtime.mjs agent-runner.mjs; do
    local smoke=0
    agent_runtime_smoke "$stage" "$protocol" "$sdk_version" "$node_min" "$entry" || smoke=$?
    case "$smoke" in
      0) ;;
      3)
        if [ "$AGENT_RUNTIME_REQUIRE" -eq 1 ]; then
          echo "ERROR: --require needs Node $node_min or newer, to run the bundle it ships" >&2
          return 1
        fi
        ;;
      *) return 1 ;;
    esac
  done
}

# Swap the generated files in <out> for the ones in <stage>.
agent_runtime_install_output() {
  local stage=$1 out=$2 name
  mkdir -p "$out"
  for name in $AGENT_RUNTIME_GENERATED; do
    rm -rf "${out:?}/$name"
    cp -R "$stage/$name" "$out/$name"
  done
}

build_agent_runtime_main() {
  local require=0 arg
  for arg in "$@"; do
    case "$arg" in
      --require) require=1 ;;
      -h|--help) awk 'NR==1 {next} /^#/ {sub(/^# ?/,""); print; next} {exit}' "${BASH_SOURCE[0]}"; return 0 ;;
      *) echo "ERROR: unknown argument: $arg" >&2; return 2 ;;
    esac
  done

  if ! agent_runtime_have_tools; then
    if [ "$require" -eq 1 ]; then
      echo "ERROR: npm and node are required to build the Agent SDK runtime bundle (install Node 18.14 or newer)" >&2
      return 1
    fi
    echo "WARNING: npm not found; skipping the Agent SDK runtime bundle (crowd will report \"bundle missing\"). Install Node 18.14 or newer to build it." >&2
    return 0
  fi

  AGENT_RUNTIME_REQUIRE=$require

  if ! agent_runtime_install "$AGENT_RUNTIME_SRC"; then
    if [ "$require" -eq 1 ]; then
      echo "ERROR: npm ci failed for the Agent SDK runtime" >&2
      return 1
    fi
    echo "WARNING: npm ci failed (offline?); skipping the Agent SDK runtime bundle (crowd keeps the bundle it has, or reports \"bundle missing\"). Run make daemon again once npm can reach its registry." >&2
    return 0
  fi

  local stage
  stage="$(mktemp -d "${TMPDIR:-/tmp}/crow-agent-runtime.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$stage'" EXIT
  agent_runtime_bundle "$AGENT_RUNTIME_SRC" "$stage"
  agent_runtime_install_output "$stage" "$AGENT_RUNTIME_OUT"
  echo "Built $AGENT_RUNTIME_OUT/agent-runtime.mjs"
}

# Sourced by build-agent-runtime_test.sh; skip main in that case.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  build_agent_runtime_main "$@"
fi
