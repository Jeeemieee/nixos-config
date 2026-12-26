# Secrets

Encrypted data lives in the private [nixos-secrets](https://github.com/Jeeemieee/nixos-secrets) repository; its README describes the files, keys and editing procedure. `flake.lock` pins its published revision. Fetching an uncached revision requires GitHub access on the build machine.

## Files and consumers

| Secret | File | Readable by | Used by |
| --- | --- | --- | --- |
| `wifi_env` | `secrets/shared.yaml` | admin, recovery, personal machines | `nixos.wifi`: NetworkManager profiles for eduroam, `home`, `gebbeken` and `hotspot` |
| `user_password_hash` | `secrets/shared.yaml` | admin, recovery, personal machines | `nixos.login-password` (on `mimir` and `odin`): the account's password, with immutable accounts |
| `tailscale_authkey` | `secrets/<hostname>.yaml` | admin, recovery, that machine | `nixos.vpn`: `services.tailscale.authKeyFile` |
| `restic_env` | `secrets/<hostname>.yaml` | admin, recovery, that machine | `nixos.backup` (on `mimir` and `odin`): the backup server's address and machine-specific login, as an environment file (`RESTIC_REPOSITORY`, `RESTIC_REST_USERNAME`, `RESTIC_REST_PASSWORD`) |
| `restic_password` | `secrets/<hostname>.yaml` | admin, recovery, that machine | `nixos.backup` (on `mimir` and `odin`): that machine's own key to its backup repository login; see [BACKUP.md](BACKUP.md) |

`pi/AGENTS.md` in the same repository is a plain file, private but not secret: the instructions for the pi coding agent, linked read-only to `~/.pi/agent/AGENTS.md` (see [PI.md](PI.md#declared-configuration)). It ends up in the world-readable Nix store, which is fine for something that is not a secret.

`ssh/odin_authorized_keys` is another plain private-input file. It contains only the OpenSSH public key admitted by Odin's Tailscale-only server; the private half remains in Bitwarden. The Nix store is world-readable, so secret material must never be placed there. Odin's private SSH client entry belongs in `ssh/config` and uses its Tailscale DNS name rather than a public-repository address.

Per-machine secrets are read from `secrets/${networking.hostName}.yaml`. Every secret is decrypted at boot into `/run/secrets/<name>`, root-owned with mode `0400`. The login password is the exception: it is decrypted into `/run/secrets-for-users` while the accounts are created, before any service runs. The machine's key must then already be on disk and enrolled, so a new machine's key is generated and enrolled during its installation, not at its first boot; without it the account has no password.

`secrets/mimir.yaml` and `secrets/odin.yaml` exist before their machines do: each is initially encrypted for the admin and recovery keys, and the machine's recipient is added after `install-format` creates its identity. Odin gets its own Tailscale key, rest-server login and restic key; it does not reuse Mimir's credentials. Services that need secrets require and start after `sops-install-secrets.service`, so a failed decryption shows as a failed unit instead of silently running without credentials.

The public repository only holds placeholders: network names, identities and passphrases are substituted into the NetworkManager profiles from the decrypted `wifi_env` at boot. A host that imports `nixos.wifi`, `nixos.vpn` or `nixos.backup` has their secrets; without its key enrolled, `sops-install-secrets` fails at boot.

### eduroam

The profile follows the University of Twente's official eduroam CAT profile (cat.eduroam.org, profile 770): EAP-TTLS with MSCHAPv2, outer identity `anonymous@utwente.nl`, server name `radius.utwente.nl`, and the CA bundle `modules/services/certs/utwente-eduroam-ca.pem` (HARICA TLS RSA Root CA 2021 and the GEANT TLS RSA 1 intermediate). Validating the server certificate prevents fake eduroam access points from collecting the password. The `eduroam-ca` check compares the bundle's SHA-256 fingerprints with the official profile.

## Key custody

- Admin (editing) key: `~/.config/sops/age/admin.age`, passphrase-protected; passphrase in Bitwarden ("nixos-secrets admin age key"). Keep it on every surviving rule
- Recovery key: Bitwarden only ("nixos-secrets recovery age key"); on every rule; never stored on a machine. Restore and recovery-only decryption tested on 2026-10-19
- Machine identity: `/var/lib/sops-nix/key.txt` (root-owned, mode `0600`, directory `0700`), made on each physical target by the installer before the first boot (`install-format`, [INSTALL.md](INSTALL.md)); `sops-age-key.service` validates it at every boot and creates one if absent. Never reuse it for another machine. Replacing a disk creates a new identity that needs enrolling; rebuilding with the same disk preserves it
- Keep private keys and plaintext outside both Git repositories and the Nix store, including ignored files
- Git on Ubuntu uses the plaintext `store` credential helper. On NixOS there is no token: GitHub is reached over SSH with a key that lives in Bitwarden (see [APPS.md](APPS.md#github-access)). Revoke the Ubuntu token on GitHub after the migration

Removing a recipient does not revoke old ciphertext or already-decrypted values; rotate affected credentials when access is revoked.

## Editing secrets

sops' own passphrase prompt goes through gpg-agent (a desktop pop-up, unreliable in terminals). The dev shell of this repository therefore sets `SOPS_AGE_KEY_CMD` to `age --decrypt ~/.config/sops/age/admin.age`, so age asks for the passphrase in the terminal, and provides `mkpasswd` for password hashes:

```bash
cd ~/projects/tools/nixos/nixos-secrets
nix --extra-experimental-features 'nix-command flakes' develop "path:$HOME/projects/tools/nixos/nixos-config" --command sops edit secrets/shared.yaml
```

Run it as this one command: `sops` exists only inside the dev shell, and in an interactive `nix develop` it was missing again after a change of folder. The editor is `$EDITOR`, or Vim without one: `i` to type, then `Esc` and `:wq` to save. Then commit and push nixos-secrets and update the pin here with `nix flake update nixos-secrets`.

`wifi_env` is an environment file: one `NAME='value'` per line, every value in single quotes. The names must match the placeholders in `modules/services/wifi.nix`: `EDUROAM_IDENTITY`, `EDUROAM_PASSWORD`, and `<NETWORK>_SSID` and `<NETWORK>_PSK` for `HOME`, `GEBBEKEN` and `HOTSPOT`. To list the names without showing values:

```bash
sops decrypt --extract '["wifi_env"]' secrets/shared.yaml | sed -E "s/^([A-Z_]+)='.*'\$/\1 ok/; s/^([A-Z_]+)=.*/\1 NOT QUOTED/"
```

## Validation

From `~/projects/tools/nixos/nixos-config`:

```bash
nix --extra-experimental-features 'nix-command flakes' flake check "path:$PWD"
```

The checks relevant here:

- `mimir-config` and `odin-config` assert each host's exact five-secret set and its own Tailscale ciphertext file. Both check the Tailscale and Wi-Fi key names, shared Wi-Fi file, root ownership and mode `0400`, and the identity service's ordering. They also check the key source and permissions, Tailscale's key path and ordering, the eduroam settings, placeholder Wi-Fi names and passphrases, and the profile service's ordering
- `eduroam-ca` compares the eduroam CA bundle with the official fingerprints
- `mimir-system` builds the whole laptop system, including the regular and account-secret manifests. Their builders validate the pinned ciphertext without a private key: each declared secret must exist as a key in its file
- `odin-config` also asserts the approved public-key path and missing-key refusal
- `odin-system` builds the complete production composition with generated test-only private input overrides; `install-odin-preflight` proves the real installer refuses while the production files or facts are absent. This does **not** validate Odin's production ciphertext: the current pin has no `secrets/odin.yaml`. The generated-input check is not proof that production enrolment is ready

Build-time validation does not prove decryption. After installation or a secrets update, verify it on the enrolled machine. If an identity was replaced, its new recipient must be enrolled before the machine can decrypt; see [INSTALL.md](INSTALL.md).

### On the enrolled workstation

```bash
systemctl is-active sops-age-key.service sops-install-secrets.service
sudo stat -Lc '%a %U:%G' /run/secrets/wifi_env /run/secrets/tailscale_authkey
sudo test -s /run/secrets/wifi_env && test ! -r /run/secrets/wifi_env && echo 'Secret installed; normal-user access denied'
```

Expected: two `active` lines, `400 root:root` twice, and the final success message. These commands do not print any secret or private key. Also verify login, Wi-Fi, eduroam and Tailscale access.

## Later action: retire the old test identity and rotate credentials

These are **user-only follow-up steps**, not actions performed by removing the public host configuration. They require access to the private repository and the real accounts. The retired `mimir-vm` identity lived unencrypted on the old Ubuntu disk. It could decrypt the login-password hash and Wi-Fi/eduroam credentials in shared ciphertext. Removing the host does not complete credential rotation (security step S2).

1. Keep working admin and recovery access, and a recovery route to each surviving machine, before changing credentials. In `nixos-secrets`, identify the public recipient of `mimir-vm` and every creation rule and encrypted file that includes it. Do not print or copy private keys into either repository.
2. Remove that recipient from **every applicable creation rule** in `.sops.yaml`, then remove its key alias. Keep admin, recovery, Mimir and Odin recipients wherever they are needed. Remove the obsolete files `secrets/test.yaml` and `secrets/mimir-vm.yaml` and their creation rules. Retire the old development identity `~/.config/sops/age/nixos-secrets-dev.agekey` after confirming it has no remaining consumer; it was only for the bootstrap test and is not trusted for real secrets.
3. For every surviving encrypted file that carried the retired recipient, run `sops updatekeys <file>` with the updated rules. Check the resulting recipient metadata against the intended admin, recovery and surviving-machine recipients. Rotate each affected file's data key with `sops rotate --in-place <file>`. Do not remove surviving recipients merely because a machine is not yet installed.
4. Change the **actual credentials**, not just their encryption: choose a new login password, generate its new hash with `mkpasswd`, and update `user_password_hash`; change the affected Wi-Fi passwords at their access points and the eduroam password through its account provider, then update the corresponding values in `wifi_env`. Coordinate those changes with access to the machines so that an old network password does not strand them. Revoke the retired machine's Tailscale auth key and remove its device authorisation as applicable. If the recipient inventory reveals access to more credentials, rotate those too.
5. Review and publish the private-repository changes yourself through its guarded workflow. In `nixos-config`, run `config update secrets`, review and commit the new pin, then deploy to the surviving enrolled machines with `config switch`. Verify secret-service status and permissions as above, a new login, Wi-Fi, eduroam, Tailscale and continued backup access. Keep the public removal and this later private-input update as separate reviewed changes.
6. Only after checking that needed data and recovery access are preserved, retire remaining copies of the old identity and trial disk yourself. This implementation does not delete disks or keys.

**Recipient removal is not revocation of history.** Old ciphertext, Git history, backups and already-decrypted values remain readable to anyone who kept the old key. A new data key protects future ciphertext, but does not erase those copies. Only changing the actual passwords and revoking applicable tokens removes their continuing usefulness.
