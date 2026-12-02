# Mimir: personal NixOS configuration

NixOS configuration for `jeeemieee`. Two hosts share one workstation profile: `mimir`, the laptop, and `odin`, the prepared gaming desktop.

- **[Mimir, the laptop](docs/MIMIR.md)**: what the laptop host is made of, its hardware, and what is tested where
- **[Odin, the gaming desktop](docs/ODIN.md)**: gaming, AMD graphics, dual boot, backup and restricted remote access
- **[Installing Odin](docs/ODIN-INSTALL.md)**: NixOS first, Windows 11 second in the reserved gap, then Secure Boot
- **[Applications](docs/APPS.md)**: installed programs and how to add more
- **[Development environments](docs/DEV-ENVIRONMENTS.md)**: per-project Python, C/C++/Fortran, PETSc and CUDA from building blocks
- **[VSCodium](docs/EDITOR.md)**: the declared editor, extensions and project tooling
- **[direnv](docs/DIRENV.md)**: loading project environments and reviewing changes before reloading
- **[pi](docs/PI.md)**: the coding agent's sandbox and declared configuration
- **[Shared configuration](docs/CONFIGURATION.md)**: the module architecture and validation
- **[Several agents on one machine](docs/WORKERS.md)**: a copy, a folder and a scratch area per pi worker, a job queue that runs each job in its worker's view, roles, and limits on memory and cores
- **[Disk layout and snapshots](docs/DISK.md)**: the encrypted ZFS disk for physical machines, and how to restore files
- **[Backup](docs/BACKUP.md)**: the hourly restic backup of `/home` to the home server, and how to restore
- **[Installation](docs/INSTALL.md)**: installing a host from another Linux system through a virtual machine that only sees the target disk
- **[Secure Boot](docs/SECURE-BOOT.md)**: own signing keys with lanzaboote, and how to inspect and recover
- **[Upkeep](docs/UPKEEP.md)**: the `config` command for checks, guarded commits and updates, and what an agent cannot change
- **[Secrets](docs/SECRETS.md)**: the private [nixos-secrets](https://github.com/Jeeemieee/nixos-secrets) repository and its sops-nix integration

## Layout

Every file under `modules/` is a [flake-parts](https://flake.parts) module, discovered by [import-tree](https://github.com/vic/import-tree) (the [dendritic pattern](https://github.com/mightyiam/dendritic)). Files define named NixOS or Home Manager modules, and hosts select the ones they need.

| Path | Contents |
| --- | --- |
| `modules/hosts/` | `mimir` (laptop) and `odin` (gaming desktop): composition, hardware facts and state versions |
| `modules/profiles/` | `workstation`: the shared account, desktop, applications and services; `gaming`: Odin's launchers and AMD support |
| `modules/hardware/`, `modules/users/` | Laptop services, NVIDIA, DisplayLink; the login password from secrets |
| `modules/apps/` | Desktop applications, fonts and default applications |
| `modules/desktop/` | KDE Plasma and PipeWire audio |
| `modules/dev/` | The pi coding agent and its sandbox, VSCodium, direnv, the Git identity, GitHub access and the SSH hosts |
| `modules/storage/`, `modules/boot/` | Encrypted ZFS disk with snapshots and per-host geometry (`hostSpec.disk`), including Odin's Windows gap; UEFI boot and Secure Boot |
| `modules/services/` | VPN clients, Wi-Fi, rootless Docker, libvirt, backup, local search and Odin's Tailscale-only SSH server |
| `modules/security/` | Machine age identity and sops-nix secrets |
| `modules/install/`, `install/` | The installer and the `install` tool; the disk validation and its test cases |
| `config-tool/` | The `config` command and the list of protected files (plain files, not modules) |
| `workers/` | The worker setup's programs (the helper for the datasets, the queue's broker and command, the `workers` command) and its test scripts (plain files, not modules) |
| `workers-dashboard/` | The live overview of the workers (`workers watch`): a terminal program in C++ with its tests, and the form of the status document it reads (plain files, not modules) |
| `dev-env/` | Building blocks for project development environments, their tests and the project template (plain Nix, not modules) |
| `modules/flake/` | Flake wiring: hosts, package set and unfree allowlist, the policy checks, dev shell, formatter. Other checks sit beside the module they test (`modules/dev/pi.nix`, `modules/services/backup.nix` and others); `nix flake check` runs them all |

The dev shell (`nix develop`, or automatically through `.envrc` with direnv) provides `sops`, `age`, `mkpasswd` and the `config` command.

## Acknowledgements

Started from [thmsdelange/futura-nix](https://github.com/thmsdelange/futura-nix).
