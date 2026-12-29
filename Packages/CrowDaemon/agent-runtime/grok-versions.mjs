// The Grok Build versions Crow drives (crow#2042): the oldest of each major,
// which are the two the probe ran (crow#2040). In a file of its own, with no
// imports, so that scripts/build-agent-runtime.sh can read it before the
// packages are installed. crowd's host check uses these floors too.

export const GROK_VERSION_FLOORS = Object.freeze(['1.0.122', '2.0.31']);
