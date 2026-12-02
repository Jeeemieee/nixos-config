# VSCodium

`modules/dev/editors/vscode.nix` defines the reusable `homeManager.vscode` module (the name is kept from its VS Code origin); the workstation profile imports it for `jeeemieee` on every host. Start it from the application menu or with `codium`.

Everything it manages is declared in that file and **read-only** at runtime:

- `settings.json` is a symlink into the Nix store. Telemetry is off, the AI/Copilot UI is disabled, and the theme is Dark Modern. Changes made in the settings UI cannot be saved
- Extensions come only from Nix and are fixed: Nix (`nix-ide`, with `nil` supplied as its language server), Python (`ms-python.python` and debugpy), basedpyright as the only Python language server (`python.languageServer` is `None`, type checking `standard`), Jupyter (with its four companion extensions), C/C++ through clangd (`vscode-clangd`), CodeLLDB (`vscode-lldb`) for debugging, CMake Tools, direnv (`mkhl.direnv`), LaTeX Workshop (builds with `latexmk` from the TeX Live of `homeManager.tex`; its viewer opens every PDF), Code Spell Checker set to British English, and OCP CAD Viewer 4.2.0 for CadQuery models (pinned from the Marketplace; a project needs `uv add ocp-vscode==4.2.0`). The extensions directory is read-only, so installing from the Marketplace fails by design
- VSCodium and its extensions never update themselves; versions change only when `flake.lock` does

To change anything, edit `vscode.nix`, then check, commit and switch on the workstation as [UPKEEP.md](UPKEEP.md) describes. Restart VSCodium. The editor stack is free software; `mimir-config` and `odin-config` reject unfree extensions. Other unfree software is limited to an explicit allowlist; see [APPS.md](APPS.md#add-an-unfree-program). Home Manager uses the system package set (`useGlobalPkgs`) and installs user packages through the system closure (`useUserPackages`), so `codium` comes from `/etc/profiles/per-user/jeeemieee` rather than a mutable user profile. Both are set for every host in `modules/flake/host-machines.nix`.

Not covered: compilers, Python interpreters/kernels, and CMake tooling come from per-project or later declarative environments. Runtime state, such as the welcome page's progress or window layout, is not configuration and is not declared.

**clangd comes from each project's devShell.** Put `clang-tools` (which provides `clangd`) in the devShell next to the project's compiler, and generate `compile_commands.json` (for CMake: `-DCMAKE_EXPORT_COMPILE_COMMANDS=ON`). The extension finds `clangd` on the `PATH` that `mkhl.direnv` loads; update checks are off (`clangd.checkUpdates`). If clangd is missing, the extension offers to download one: decline it and fix the devShell instead. DevShells used for debugging need `hardeningDisable = [ "fortify" ];`: otherwise Nix's compiler wrapper adds `-O2`, so CMake "Debug" builds are optimised and breakpoints land in inlined library code.

**Jupyter is a local override.** nixpkgs downloads `ms-toolsai.jupyter` without a target platform, and that build only contains ARM ZeroMQ libraries, so on x86-64 the extension cannot talk to kernels directly and asks for `pip` and `notebook`. `vscode.nix` therefore uses the `linux-x64` build of the same version, keeps only its x86-64 glibc ZeroMQ libraries, and patches them against the Nix store; a project's devShell only needs `ipykernel`. When nixpkgs bumps the extension, `mimir-config` and `odin-config` fail on the version check: set `jupyterVersion` to the new version and update the hash (`nix store prefetch-file` on the Marketplace URL with `?targetPlatform=linux-x64`). Remove the override once nixpkgs downloads the `linux-x64` build itself.

VSCodium keeps its state in `~/.config/VSCodium` and `~/.vscode-oss`. On a disk that previously ran VS Code, the old `~/.config/Code` folder is harmless leftover state.

## Validation

`editor-binaries` reads Mimir's shared editor configuration. It checks every extension's ELF architecture, Jupyter's x86-64 glibc ZeroMQ library, library resolution for every Node add-on, loading the ZeroMQ binding with Node, and the declared theme's presence in VSCodium. Run it with the other checks as [UPKEEP.md](UPKEEP.md) describes.
