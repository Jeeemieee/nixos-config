# pi

`modules/dev/pi.nix` defines `homeManager.pi`: the `pi` command always starts the coding agent inside a bubblewrap sandbox. pi itself (1.5.2) comes from the `nixpkgs-pi` input, because 26.05 ships 0.75.4; nothing else uses that input, so `nix flake update nixpkgs-pi` updates pi alone.

| Inside the sandbox | Hidden |
| --- | --- |
| The project: the nearest folder upwards that holds `.git`, or the current folder itself (read and write; its `.git` read-only) | The rest of the home folder: `~/.ssh`, `~/.config` (sops keys, restic), Bitwarden, browser profiles, other projects |
| Of `~/.pi/agent`: the declared files (read-only, fixed in place), the login and this project's own sessions (read and write); `~/.config/git` (read-only) | Session sockets: Docker, D-Bus, the SSH agent, keyrings, the desktop |
| The Nix store and daemon, `/etc`, the system's programs, the project's direnv environment | Other processes |
| The network | |

- Started in the home folder, a parent of it, or a hidden folder in it, pi refuses with a message. Only folders in the home folder, `/tmp`, `/mnt`, `/media`, `/srv` and `/run/media/<user>` can be shared
- Extra folders only on request, before pi's own options: `pi --allow ~/documents/zotero` (read and write) or `pi --allow-ro <folder>` (read-only). Such a folder is treated like the project: its `.git` is read-only too
- Extensions, settings and prompts in a project's own `.pi` folder are not loaded and pi does not ask (`defaultProjectTrust` is `never`): an agent can write that folder, and a habitual yes would run its code in later sessions. `pi --approve` loads them for one run. A project's `AGENTS.md` is always read, like any file an agent wrote: review it
- Processes inside cannot create further user namespaces (`--disable-userns`), which they could otherwise use to stack their own mounts over the declared files for themselves
- Opening a browser from inside fails quietly (the system's `kde-open` would crash without a desktop session): pi shows login links itself, so Ctrl+click the link in the terminal, which opens it in the normal browser
- Every `.git` in the project and in a shared folder is read-only inside, the project's own and that of each repository below it, because git's settings and hooks run programs when git is next used outside the sandbox. An agent can read git (`git status`, `log`, `diff`, `show`) but cannot stage, commit, stash, switch branches or fetch; as a mount, `.git` can also not be renamed, removed or replaced. To restore a file an agent uses `git show HEAD:<path> > <path>`
- In the configuration's own repositories (`~/projects/tools/nixos/nixos-config`, `~/projects/tools/nixos/nixos-secrets`) the files that decide what an agent may do are read-only as well, unless the session is started with `pi --unlock` (see [UPKEEP.md](UPKEEP.md)). That holds by the repository's place, wherever pi starts: anywhere below such a repository the project is the repository itself, and the repository is protected in the same way when it is shared with `--allow`. It is shared as a whole or not at all: pi refuses to start in `~/projects/tools/nixos`, and refuses `--allow` of a folder that contains such a repository or lies inside one
- The launcher finds the project by its path, not by asking git, whose answer depends on settings stored in the project (`core.worktree`)
- Limits: a folder that is not a git repository has no `.git` to protect, and an agent can create a new repository inside a project; in both cases git used there afterwards, outside the sandbox, reads what the agent left. A project or shared folder that holds a `.git` which is a link, at any depth, is refused, because a link cannot be protected. Looking for every `.git` takes a moment at the start in a very large folder. In a git worktree or submodule, whose `.git` is a file pointing elsewhere, git does not work inside the sandbox
- The check `pi-sandbox-git` tests both points with controls: a program named in a repository's settings runs at `git status` outside the sandbox, and git names the folder above as the project when `core.worktree` says so
- Not covered: the network stays open (pi needs it for the model), so project contents can still leave the machine; whatever runs in the sandbox can read and change the login file, which every session of every project shares, and the sessions of its own project, as pi itself must. It can overwrite or remove the login, which logs the other sessions out; it cannot make them run a command through it ([UPKEEP.md](UPKEEP.md)); files in the project that you later run outside the sandbox (scripts, `flake.nix` via direnv) need the same review as any code an agent wrote. No Docker and no GPU inside yet

## Automatic manager review

The Pi launcher loads `workers/manager-review.ts` only for managers. There is nothing to start separately. End all old manager sessions before switching: their existing mounts still allow direct task writes. Start the managers again afterwards. No critic can run a tool, grant approval or stand in for an independent code reviewer.

Two requests to the selected model run together in fresh contexts. One checks the draft against your requests. The other also checks the manager and project instructions. They receive the draft, all your messages in full and submitted answers with the questions and options shown, the replies preceding those messages and task publication results, back to the latest compaction, whose summary stands for what came before. Only the current conversation branch counts. They do not read other chats, images or arbitrary tool output. An extension's follow-up is not your decision. Neither is a cancelled questionnaire.

Nothing you send is limited or refused: length, images and message origin never stop a reply or an assignment. Messages generated by an extension are left out; an image is shown to the critics as `[image]`. The critics can still misinterpret a decision. They cannot verify facts on disk.

**Replies are the manager's decision.** If neither critic has suggestions, you get the original answer. Otherwise Pi gives the manager the draft and advice in the same conversation, with its tool results. The manager can reject a suggestion, make corrections or ask about a genuinely missing decision. This turn cannot run tools. There is no second vote. If you send another message during review, the manager finishes the first reply with its publication results, then answers the queued message separately. If a critic fails or the two-minute review deadline expires, the manager still gets any available advice and the answer carries a warning.

**Assignments still need both checks.** If either critic finds a discrepancy, the model revises the task once and both check it again. A missing decision, unresolved conflict, failed check or timeout prevents publication.

Pi records review usage and elapsed times. A reply costs two extra model calls, or three with revision. A task costs two or five. The terminal hides streaming reply text until review finishes. Raw JSON and RPC streams are not a private display: they can include partial events.

A manager uses `publish_assignment` for a complete task. Pi alone inherits a private connection to the task writer. Ordinary tools and queued jobs have no writable instructions mount. Pi records the writer's receipts separately from the manager's words, even for calls made by another tool. A refused publication withholds the reply, reports the reason and blocks another attempt until your next request. Check the task before retrying.

After any tool use, read the final `Verified task publications` line, not the model's claim. It lists confirmed task paths and SHA-256 digests for your current request, or `none` if Pi received no receipts. An ordinary file write or shell command cannot publish a task. A later error does not undo a publication: the list remains in the saved reply and, for a failed or aborted `-p` response, on standard error. The [worker launcher](WORKERS.md) refuses an unverified task, including one created before automatic review. Your separate approval remains necessary.

`pi-manager-review` exercises the installed Pi with a deterministic offline provider, a test terminal and a disposable task folder. It checks the protocol, not the judgement of a live model.

## Declared configuration

`homeManager.pi` also declares pi's configuration, as read-only links into the Nix store that replace existing files of the same name:

| File | Contents | Source |
| --- | --- | --- |
| `~/.pi/agent/AGENTS.md` | The instructions for every agent | `pi/AGENTS.md` in the private nixos-secrets repository (plain, not encrypted) |
| `~/.pi/agent/settings.json` | Dark theme, default provider, model and thinking level, the five extensions as store paths, and `defaultProjectTrust` `never` | `modules/dev/pi.nix` |
| `~/.pi/agent/chatgpt-limit.json` | Display settings of the usage footer | `modules/dev/pi.nix` |

The extensions are fixed versions in one store folder: `rpiv-todo` and `rpiv-ask-user-question` (with their dependency `rpiv-config`), `pi-simplify`, `pi-anthropic-auth`, and `pi-chatgpt-limit` from GitHub. Their versions are in `modules/dev/pi.nix`, in `mkExtensions` and in the list the `pi-config` check expects. pi names an extension after the folder of its entry file, which is `src` for `pi-anthropic-auth`; the store copy therefore gets an entry file in the package folder that re-exports the original. Nothing is downloaded when pi starts. To update them, run `config update extensions` ([UPKEEP.md](UPKEEP.md)): it changes the versions and hashes in `mkExtensions` and the list of the check together.

Inside the sandbox, `~/.pi/agent` is a folder in memory, built at every start:

- the declared files are mounted read-only at their paths, so they cannot be changed, deleted or replaced there; if one of them is no longer a link into the Nix store when pi starts, the launcher refuses and names the command that restores it
- `login/` is the real folder and persists. `auth.json` is a link to `login/auth.json`; pi locks the login file at its real location, so several pi sessions share that lock. A login file from pi running without the sandbox is moved to `login/` at the first start. If something other than a regular file lies in the login file's place, pi refuses to start and says how to repair it
- the sessions persist per project: inside, `sessions/` is the folder `~/.pi/agent/sessions/<project's folder name>-<digest of its path>/`, in which pi keeps its own folders per working directory. A session cannot see or change what was said in another project. Continuing (`pi -c`, `/resume`) works within the project. A project that is moved or renamed starts with an empty list; its earlier sessions stay in the old folder. A folder that is not a git repository is its own project, so its sessions are those started in exactly that folder
- everything else written there is discarded when pi exits: an extension or skill, `SYSTEM.md`, `mcp.json`, extra model endpoints in `models.json`, saved project-trust decisions, and the model cache `models-store.json`, which holds the addresses requests are sent to and is fetched again at every start. Files that exist in the real `~/.pi/agent` but are neither declared nor one of the two folders are not visible in the sandbox

Because the files are read-only, `/settings`, `pi install`, `/chatgpt-limit` and editing `AGENTS.md` in place do not persist: change `pi.nix` or `pi/AGENTS.md` in nixos-secrets and rebuild. Logins (`auth.json`, which refreshes itself) and sessions are state, not configuration: log in once per machine with `/login`.

The `pi-sandbox-sessions` check shows that a project sees and changes no other project's sessions, also one with the same folder name elsewhere; that a project's sessions are there again at its next start, also from a folder below it; that pi itself, asked where it keeps its session, names a file in that project's folder; and that a login file replaced by a link makes the next start refuse without writing through it.

The `pi-sandbox` check runs a probe in the same sandbox and compares what it can reach with the expected answers, including the refusals; that a declared file cannot be written, deleted or replaced; that the sessions and the login persist and a login file in the old place is moved; that nothing else written to pi's folder is left behind; and that a declared file replaced outside the sandbox makes the launcher refuse. The `pi-config` check verifies the extensions' versions, entry files and dependency, the settings, and that pi, offline and with only the read-only settings in its folder, lists the five extensions and writes nothing, and that it loads them without a login and offers their commands. A nixos-secrets pin without `pi/AGENTS.md` fails evaluation with a message instead of leaving a dangling link.
