# Try Thorn alongside your current package manager

Start with `thorn run` to avoid changing your PATH. Use Linux x86-64 or an Apple Silicon Mac. The Mac build requires macOS 26 or newer. Windows and Intel Macs aren't supported by this release.

## First run

[Install Thorn](README.md#install), then try:

```sh
thorn --version                 # thorn 0.3.5
thorn registry update
thorn info jq
thorn run jq -- jq -n '6 * 7'   # 42
thorn run ripgrep -- rg --version
```

Pick a tool you don't already have in `~/.local/bin`. Thorn won't overwrite another program there.

```sh
export PATH="$HOME/.local/bin:$PATH"
thorn install fd
thorn list
fd --version
thorn uninstall fd
```

`thorn rollback` restores your previous Thorn profile. `thorn gc` previews unused builds; `thorn gc --apply` removes them. Run `thorn registry update` to refresh available recipes. `thorn upgrade` updates the direct install; use `brew upgrade anomalyco/tap/thorn` for Homebrew.

## Good first packages

| Package names | Commands |
| --- | --- |
| `jq`, `yq`, `fd`, `bat`, `just`, `fzf`, `gh`, `uv` | Same name |
| `ripgrep`, `bottom`, `tealdeer` | `rg`, `btm`, `tldr` |
| `zoxide`, `hyperfine`, `delta`, `dust`, `direnv`, `lazygit` | Same name |
| `node@22`, `go`, `scc`, `shellcheck`, `starship` | `node`, `go`, `scc`, `shellcheck`, `starship` |

On Linux, also try `git`, `python`, `postgres` and `sqlite` (`sqlite3`). Most packages still target Linux. Apple Silicon often uses a pinned upstream distribution where Linux builds from source. Check `thorn info NAME`. `node` includes npm.

A Linux cache hit can skip the compiler entirely. A miss can download toolchains and compile locally. Run once with `THORN_VERBOSE=1` to see the steps. `THORN_OFFLINE=1` uses only what's already on this computer. `THORN_CACHE=0` skips remote cache requests.

## If something breaks

[Open a Thorn issue](https://github.com/anomalyco/thorn/issues/new) with the command, what you expected, what happened, `thorn --version`, `uname -sm`, and relevant verbose output. Leave out private recipe content and credentials. For a private package, report it internally.

To stop using Thorn, uninstall the packages you added, then run `brew uninstall thorn` or remove the direct install's `~/.local/bin/thorn` link and `~/.local/share/thorn-cli` directory. Existing tools installed by other package managers are independent.
