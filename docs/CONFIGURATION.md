# Shared configuration architecture

The configuration uses **flakes + flake-parts + import-tree** (the [dendritic pattern](https://github.com/mightyiam/dendritic)). `flake.nix` discovers module files, and `host-machines.nix` turns every `flake.modules.nixos.host-<name>` into `nixosConfigurations.<name>`. New files under `modules/` must be flake-parts modules, not bare NixOS modules accidentally fed to the import tree.

`flake.modules.nixos.desktop-kde` defines Plasma/SDDM once and imports the shared `desktop` audio module. Both hosts get `desktop-kde` through the workstation profile. Applications added later should likewise be named shared NixOS or Home Manager modules, selected by each host/user rather than copied into every host. A server need not inherit workstation applications.

Everything the laptop `mimir` and gaming desktop `odin` share is in `nixos.workstation`. Each host adds its own hardware, storage, boot and services; see [MIMIR.md](MIMIR.md) and [ODIN.md](ODIN.md). A new host imports the profile, adds its hardware, and is added to the host list asserted in `modules/flake/checks.nix`.

SSH private keys stay outside this repository and sops. GitHub and the declared SSH hosts use Bitwarden's agent; see [APPS.md](APPS.md#github-access). Machine age identities for encrypted secrets are separate; see [SECRETS.md](SECRETS.md).

## Relevant files

- `modules/hosts/`: each host's composition and hardware facts
- `modules/profiles/workstation.nix`: the shared account, locale, desktop, applications and services
- `modules/desktop/environment/kde/default.nix`: reusable stock KDE desktop module
- `modules/desktop/environment/kde/settings.nix` and `keyboard.nix`: the user's Plasma settings, named desktops and shortcuts (see [APPS.md](APPS.md))
- `modules/desktop/user-dirs.nix`: lowercase XDG user directories
- `modules/flake/host-machines.nix`: turns every `host-<name>` module into a system, with shared Home Manager settings, including the session-variable `extraInit`
- `modules/flake/nixpkgs.nix`: package set and unfree allowlist
- `modules/flake/checks.nix`: shared and host-specific policy checks, editor and certificate checks, and Mimir's system build
- `modules/dev/editors/vscode.nix`: reusable declarative VSCodium; see [EDITOR.md](EDITOR.md)
- `modules/dev/direnv.nix`: system-wide direnv with nix-direnv; see [DIRENV.md](DIRENV.md)
- `modules/dev/pi.nix`: pi in its bubblewrap sandbox and its checks; see [PI.md](PI.md)
- `modules/dev/git/identity.nix`: reusable declared Git identity
- `modules/security/secrets.nix`: shared key provisioning
- `modules/apps/`: reusable application modules and default applications; see [APPS.md](APPS.md)
- `modules/services/`: VPN clients, Wi-Fi and eduroam, rootless Docker and libvirt; see [APPS.md](APPS.md#services)

## Validation

From the repository:

```bash
queue run --memory 9G -- nix flake check --no-write-lock-file "path:$PWD"
```

`mimir-config` and `odin-config` apply the shared workstation policies and each host's own policies. These include account and sudo safety, the firewall and incoming-access rules, protected-setting ownership, the free editor stack and unfree-package allowlist, declared desktop and application settings, rootless Docker, and secret metadata and service ordering. Their checks complement, rather than replace, a real boot and desktop test.

`editor-binaries` checks the built editor extensions; see [EDITOR.md](EDITOR.md#validation). `eduroam-ca` compares the CA bundle with the university's official fingerprints. The system builds also validate secret manifests; Odin's build uses generated test inputs, not its missing production ciphertext. See [SECRETS.md](SECRETS.md#validation).

After a switch, check that `systemctl status home-manager-jeeemieee` is `active (exited)`: a failed Home Manager activation is otherwise invisible and leaves the previous user configuration in place. It fails when a file it manages already exists as a normal file, for example one written before Home Manager managed it or copied from another system; the journal (`journalctl -b -u home-manager-jeeemieee`) names the file. Check login, Konsole, networking, sudo, display scaling, the keyboard and basic desktop responsiveness. Hardware-specific acceptance belongs to each host's guide.
