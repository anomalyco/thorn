# Library first

Implement package operations in the Blood library under `src/` and expose typed results and errors. Keep argument parsing, environment defaults, terminal formatting and process replacement in `cli/`. The CLI and embedders must use the same engine; never shell out to Thorn to implement a library call.

When changing an operation, check it through both its CLI path and an independent Blood host. `tests/library.sh` compiles a consumer without the CLI sources. See [LIBRARY.md](LIBRARY.md) for the host contract.
