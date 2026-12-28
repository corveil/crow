import CrowCLILib

// `make docs` runs this instead of `crow generate-docs`. It is the same command,
// but it lives in this package, so it links the CrowCLILib that the CrowCLI tests
// already compiled. Building `crow` compiles that library again for the root
// package. Not shipped: nothing in the root package depends on it.
GenerateDocs.main()
