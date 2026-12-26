# The pi coding agent, always run inside a bubblewrap sandbox; users opt in by importing homeManager.pi
# The sandbox sees the project (the nearest folder upwards that holds .git, or the current folder itself; its .git read-only), the Nix store and the network,
# and nothing else of the home folder, no session sockets (Docker, D-Bus, SSH agent, keyrings) and no other processes
# Of ~/.pi/agent it sees the declared files, fixed and read-only, and keeps the login and the sessions; whatever else is written there is discarded at exit
# Its instructions, settings and extensions are declared here and read-only, also for pi itself
{ inputs, config, ... }:
let
  # The extensions pi loads, by their folder in the tree below
  extensionNames = [
    "@juicesharp/rpiv-todo"
    "@juicesharp/rpiv-ask-user-question"
    "@geminixiang/pi-simplify"
    "@gotgenes/pi-anthropic-auth"
    "pi-chatgpt-limit"
  ];

  # The extensions at fixed versions in one node_modules tree, where the rpiv packages find rpiv-config as their sibling
  # pi itself provides what they import from pi (pi-coding-agent, pi-tui, pi-ai, typebox)
  # To update one: change its version and hash; `npm view <name>@<version> dist.integrity` prints the hash of an npm package
  mkExtensions =
    pkgs:
    let
      npm = name: version: hash: {
        inherit name;
        unpack = "tar -xzf ${
          pkgs.fetchurl {
            url = "https://registry.npmjs.org/${name}/-/${baseNameOf name}-${version}.tgz";
            inherit hash;
          }
        } --strip-components=1 -C";
      };
      packages = [
        (npm "@juicesharp/rpiv-todo" "2.15.0"
          "sha512-8WfYssdgQgSWzFNsRzdw5Z6ZJIjO2ecM/YqEzYpR/ore+Hh5aNmafGVy94uFbIofAv2wGGitx5e3J/ucRrViXQ=="
        )
        (npm "@juicesharp/rpiv-ask-user-question" "2.15.0"
          "sha512-Gm6de5IZF52BaSeh9dnDqJBn821Z5XfJkCmhkCmqTzvNv3SCpSv1mA4Gj5VBcfrSe+xTtWSVQzJwIqJFQHH3Lg=="
        )
        # Not an extension: the dependency of the two rpiv extensions
        (npm "@juicesharp/rpiv-config" "2.15.0"
          "sha512-S2BAGX4dJjQ2AyNYOEjC6ha04p9f6CdEfmtxpdxzSKrfDMwqIvOjjO9HiHc1IPY7jDY1q2Q8cGCtpIZWV6Y8NQ=="
        )
        (npm "@geminixiang/pi-simplify" "0.2.0"
          "sha512-pASkAwxqwU7vB8phjir1h50jSaSwaziro/R3FbKC+GMtNdFNDVybTe1VQ0gcKQ5l6fVoxm5NhyZ30XUdKqM68g=="
        )
        (
          npm "@gotgenes/pi-anthropic-auth" "3.4.4"
            "sha512-oWCkPFSa7AkvSju3OrlYu0GTo8Jdqz2OvszJtHj0hzXLw8tErtmPPMYPqK2it3zaXu+Wl2oH8nfpeIUVsqW2Vw=="
          // {
            # pi names an extension after the folder of its entry file, here "src": an entry in the package folder gives it its own name
            fix = ''
              echo 'export { default } from "./src/index.ts";' > index.ts
              jq '.pi.extensions = [ "./index.ts" ]' package.json > package.json.new
              mv package.json.new package.json
            '';
          }
        )
        {
          # Version 0.3.1, not published on npm
          name = "pi-chatgpt-limit";
          unpack = "cp -r ${
            pkgs.fetchFromGitHub {
              owner = "patlux";
              repo = "pi-chatgpt-limit";
              rev = "cff2c8da7b37e154d9f2776527be1e4ceeadf8fc";
              hash = "sha256-rsD5jOYatgxtACDIQTRa5+BJWIWnaI3uYo5DcZ112+s=";
            }
          }/. -t";
        }
      ];
    in
    pkgs.runCommand "pi-extensions" { nativeBuildInputs = [ pkgs.jq ]; } (
      pkgs.lib.concatMapStrings (package: ''
        mkdir -p "$out/node_modules/${package.name}"
        ${package.unpack} "$out/node_modules/${package.name}"
        chmod -R u+w "$out/node_modules/${package.name}"
        (cd "$out/node_modules/${package.name}" && ${package.fix or ":"})
      '') packages
    );

  # ~/.pi/agent/settings.json; pi cannot change it, so /settings and `pi install` do not persist
  settingsFor = extensions: {
    theme = "dark";
    defaultProvider = "openai-codex";
    defaultModel = "gpt-5.6-sol";
    defaultThinkingLevel = "high";
    # Extensions, settings and prompts that a project brings in its .pi folder are not loaded, and pi does not ask:
    # an agent can write that folder, and a habitual "yes" would run its code in every later session; `pi --approve` loads them once
    defaultProjectTrust = "never";
    packages = map (name: "${extensions}/node_modules/${name}") extensionNames;
  };

  # Build a sandboxed launcher; the checks reuse it with a probe instead of pi
  mkSandbox =
    pkgs:
    {
      name,
      command,
      environment ? { },
      # Files below the home folder that Home Manager declares, as links into the Nix store
      declared ? [ ],
      # Repositories below ~/projects/tools/nixos with files that decide what an agent may do: { <repository> = [ <path in it> ... ]; }
      # They are read-only in the sandbox unless it is started with --unlock
      protected ? { },
      # Several agents on one machine (see docs/WORKERS.md): null, or what nixos.workers sets in hostSpec.workers.sandbox
      #   helper: the command that creates and mounts a worker's datasets (ZFS), or null for plain folders
      #   tmpfsBytes: the sizes of the sandbox's folders in memory, { tmp, home, run, shm }
      #   agentMemory: the memory limit of the agent's own scope
      #   agentsSwap: the swap that the agent's own scope may use, as all agents together may
      #   start: the program that starts the sandbox's broker and then the sandbox
      #   supervise: the program that keeps pi's terminal and re-enters this launcher after approval
      #   prepare: the program that makes a worker's copy of the project, inside its sandbox
      #   updateHistory: refreshes the trusted append-only lender outside every agent sandbox
      #   readChecked: the program that copies a file an agent may have written, opened once and without following links
      #   lockState: the program that says whether an implementer's copy is writable: open, no approval, or no baseline
      #   roleFiles: per role, the file with that role's instructions
      #   maxTaskBytes: the largest task file that is accepted
      workers ? null,
      # The option by which the command takes a file of instructions (pi: --append-system-prompt); null for a command that takes none
      # With it, a worker gets its role's file and its task file, and does not start without the task file
      promptOption ? null,
      # A trusted pi extension that requests graceful shutdown for an approval; null for commands that cannot resume a saved chat
      approvalRestart ? null,
      # Pi alone publishes tasks. An owner shell may read them but cannot bypass review
      managerReview ? null,
      reviewedTasks ? managerReview != null,
    }:
    let
      # Starts bwrap. Every mount that the view names as "checked" (--ro-bind-checked, --bind-checked) is opened by it first,
      # without following a link at any level, and bwrap mounts what was opened. The agent's sandbox and, through the broker,
      # every queued job get their protected mounts by this one program, each time from the paths
      openChecked = "${pkgs.python3}/bin/python3 -I ${../../workers/open-checked.py}";
      # The sandbox has no desktop session, so the system's xdg-open (kde-open) crashes there; this one fails quietly instead
      # pi shows login links itself and treats opening the browser as best effort: Ctrl+click the link in the terminal
      noBrowser = pkgs.writeTextFile {
        name = "pi-sandbox-no-browser";
        destination = "/bin/xdg-open";
        executable = true;
        text = ''
          #!${pkgs.runtimeShell}
          exit 1
        '';
      };
      # Use the broker even when another manager's repository is visible in the sandbox
      appendedRoleFiles =
        if workers == null then
          { }
        else
          workers.roleFiles
          // {
            manager = pkgs.runCommand "worker-role-manager.md" { } ''
              cat ${workers.roleFiles.manager} > "$out"
              printf '\n%s\n' \
                'Read other workers only through `worker-read <branch>/<name> <folder|reports|records|repo|sessions|scratch|diff|refs> [<path>]`.' \
                'Receive committed work only through `worker-bundle <branch>/<name> > <file>`, and run `git fetch <file> worker/<branch>/<name>:refs/workers/<branch>/<name>` only after `worker-bundle` exits 0.' \
                'A manager session that was already running when static mounts were removed keeps its old mounts until its next start. On the host, `workers status` shows the user the recorded `workers start <project>/manager/<name>` command. `workers start --continue <project>/manager/<name>` resumes the chat.' \
                'Write advice from `repo/` to `../reports/advice/<branch>/<worker>.md`. Start with `worker: <project>/<branch>/<worker>`, `form-sha256: <digest>`, `task-sha256: <digest>` and `tests-commit: <commit>`, one per line. Use `worker-read --sha256 <branch>/<worker> reports intent.md`, the verified digest of the current task and the project branch commit supplying the tests.' \
                'After each implementation, offer the user the start command for its independent package reviewer. Only the user starts workers. Deep review never replaces package review. Do not ask the implementer to wait for or perform its own review.' >> "$out"
            '';
            implementer = pkgs.runCommand "worker-role-implementer.md" { } ''
              cat ${workers.roleFiles.implementer} > "$out"
              printf '\n%s\n' \
                'When approval and the required baseline both exist, a supported open interactive pi session saves the current answer and chat, then continues automatically in a fresh writable sandbox. If automatic continuation is unavailable or its startup fails, follow the exact manual `pi --branch <branch> --name <name> -c` recovery command printed by the tool.' \
                'After the handoff, stop. Do not wait for a reviewer in the implementation session.' >> "$out"
            '';
          };
      # Every role runs queued jobs: which of the queue's modes to use is the tools' word, appended to each role's text
      queueRoleText = "Queued jobs reserve memory and are stopped beyond it. Without --memory a job reserves its mode's default (`queue status` shows them); a job that needs more says so, such as `queue run --memory 6G -- <command>`, and then runs beside other jobs as soon as that much is free. GPU work uses `queue run --gpu` (or `queue run --parallel --gpu`), and only the job holding the GPU token receives its devices. Use `queue run --parallel` for a command that runs concurrent processes itself, and `queue timing` for measurements of time. Use `queue exclusive` only for work that must have the machine to itself, such as tests that assert wall-clock time, the memory of the whole machine or MPI behaviour; it is refused if the machine does not empty in time. Never use `queue exclusive` to get memory: use --memory.";
      workerRoleFiles = builtins.mapAttrs (
        role: file:
        pkgs.runCommand "worker-role-${role}.md" { } ''
          cat ${file} > "$out"
          printf '\n%s\n' ${pkgs.lib.escapeShellArg queueRoleText} >> "$out"
        ''
      ) appendedRoleFiles;
    in
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs =
        with pkgs;
        [
          bubblewrap
          coreutils
          git
        ]
        ++ lib.optionals (workers != null) [
          systemd
          util-linux
        ];
      text = ''
        deny() {
          echo "${name}: $1" >&2
          exit 2
        }

        # A path may only be given to the sandbox if it is a normal folder in the home folder, or on /tmp or removable or mounted data drives
        # The home folder itself, its parents, and hidden folders in it (configuration, keys, browser profiles) are refused
        checkPath() {
          local path=$1
          case "$path/" in
            "$HOME"/.*) deny "refusing $path: hidden folders in your home hold configuration and keys" ;;
            "$HOME"/?*) return 0 ;;
            /tmp/?* | /mnt/?* | /media/?* | /srv/?* | /run/media/"$USER"/?*) return 0 ;;
          esac
          case "$HOME/" in
            "$path"/*) deny "refusing $path: it contains your whole home folder; start ${name} inside a project" ;;
          esac
          deny "refusing $path: only folders in your home, /tmp, /mnt, /media, /srv or /run/media/$USER can be shared"
        }

        # The wrapper's own options come first; everything else goes to ${name}
        # Every shared folder is a root: the project, and each folder named with --allow or --allow-ro
        restartWrapper=()
        roots=()
        writable=()
        unlock=0
        unlocked=()
        branch=
        workerName=
        role=
        reviewed=
        scratchAction=
        scratchLabel=
        registerStart=0
        # The workers' folders and scratch areas: shared by the launcher itself, per role, and never by hand
        workersRoot=$HOME/workers
        areasRoot=$HOME/scratch/workers
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --register-start)
              registerStart=1
              shift
              ;;
            --branch | --name | --role | --of | --snapshot | --rollback)
              [ "$#" -ge 2 ] || deny "$1 needs a value"
              restartWrapper+=("$1" "$2")
              case "$1" in
                --branch) branch=$2 ;;
                --name) workerName=$2 ;;
                --role) role=$2 ;;
                --of) reviewed=$2 ;;
                *) scratchAction=''${1#--} scratchLabel=$2 ;;
              esac
              shift 2
              ;;
            --snapshots)
              restartWrapper+=("$1")
              scratchAction=list
              shift
              ;;
            --unlock)
              restartWrapper+=("$1")
              unlock=1
              shift
              ;;
            --allow | --allow-ro)
              [ "$#" -ge 2 ] || deny "$1 needs a folder"
              restartWrapper+=("$1" "$2")
              allowed=$(realpath -e -- "$2") || deny "$1: $2 does not exist"
              checkPath "$allowed"
              case "$allowed/" in
                "$workersRoot"/* | "$areasRoot"/*) deny "refusing $allowed: the workers' folders are shared by role (--role), not with $1" ;;
              esac
              case "$workersRoot/ $areasRoot/" in
                "$allowed"/* | *" $allowed"/*) deny "refusing $allowed: it contains the workers' folders; share a folder inside it" ;;
              esac
              roots+=("$allowed")
              if [ "$1" = --allow ]; then writable+=(1); else writable+=(0); fi
              shift 2
              ;;
            *) break ;;
          esac
        done

        # Pi options that affect a resumed interactive chat are kept; one-time session selectors and initial messages are not repeated
        ${pkgs.lib.optionalString (workers != null && approvalRestart != null) ''
          restartPi=()
          restartReason=
          restartScan=("$@")
          for ((restartIndex = 0; restartIndex < ''${#restartScan[@]}; )); do
            restartArgument=''${restartScan[restartIndex]}
            case "$restartArgument" in
              --continue | -c | --resume | -r)
                ((restartIndex += 1))
                ;;
              --session | --session-id | --fork)
                if [ $((restartIndex + 1)) -ge ''${#restartScan[@]} ]; then restartReason="$restartArgument has no value"; break; fi
                ((restartIndex += 2))
                ;;
              --no-session | --print | -p | --export | --list-models)
                restartReason="$restartArgument does not keep an interactive saved chat"
                break
                ;;
              --mode)
                if [ $((restartIndex + 1)) -ge ''${#restartScan[@]} ]; then restartReason="--mode has no value"; break; fi
                if [ "''${restartScan[restartIndex + 1]}" != text ]; then
                  restartReason="--mode ''${restartScan[restartIndex + 1]} is not the interactive text mode"
                  break
                fi
                restartPi+=("$restartArgument" "''${restartScan[restartIndex + 1]}")
                ((restartIndex += 2))
                ;;
              --provider | --model | --api-key | --system-prompt | --append-system-prompt | --session-dir | --name | -n | --models | --tools | -t | --exclude-tools | -xt | --thinking | --extension | -e | --skill | --prompt-template | --theme | --use-theme | --tui-mode)
                if [ $((restartIndex + 1)) -ge ''${#restartScan[@]} ]; then restartReason="$restartArgument has no value"; break; fi
                restartPi+=("$restartArgument" "''${restartScan[restartIndex + 1]}")
                ((restartIndex += 2))
                ;;
              --no-tools | -nt | --no-builtin-tools | -nbt | --no-extensions | -ne | --no-mcp | --no-skills | -ns | --no-prompt-templates | -np | --no-themes | --no-context-files | -nc | --verbose | --approve | -a | --no-approve | -na | --offline)
                restartPi+=("$restartArgument")
                ((restartIndex += 1))
                ;;
              --)
                break
                ;;
              -*)
                restartReason="the pi option $restartArgument is not known to the approval continuation"
                break
                ;;
              *)
                break
                ;;
            esac
          done
        ''}

        # The repositories with protected files that exist on this machine, by their real paths
        repositories=()
        names=(${pkgs.lib.escapeShellArgs (builtins.attrNames protected)})
        for repository in "''${names[@]}"; do
          if repository=$(realpath -e -- "$HOME/projects/tools/nixos/$repository" 2> /dev/null); then repositories+=("$repository"); fi
        done
        # Sets protectedPaths to the protected paths of a repository
        protectedPathsOf() {
          protectedPaths=()
          ${pkgs.lib.concatStrings (
            pkgs.lib.mapAttrsToList (repository: paths: ''
              if [ "$1" = "$(realpath -e -- "$HOME/projects/tools/nixos/"${pkgs.lib.escapeShellArg repository} 2> /dev/null)" ]; then
                protectedPaths=(${pkgs.lib.escapeShellArgs paths})
              fi
            '') protected
          )}
        }

        # The project is the nearest folder upwards that holds .git, or the current folder itself
        # Found by path alone: git would answer from the repository's own settings (core.worktree), which an earlier session could have changed
        # Inside a repository with protected files the project is that repository, whatever lies below: a folder named .git can be
        # made in a session, and git never lists it
        workdir=$(pwd -P)
        project=
        for repository in "''${repositories[@]}"; do
          case "$workdir/" in "$repository"/*) project=$repository ;; esac
        done
        if [ -z "$project" ]; then
          project=$workdir
          folder=$workdir
          while [ "$folder" != / ]; do
            if [ -e "$folder/.git" ] || [ -L "$folder/.git" ]; then
              project=$folder
              break
            fi
            folder=$(dirname "$folder")
          done
        fi
        checkPath "$project"
        roots=("$project" "''${roots[@]}")
        writable=(1 "''${writable[@]}")

        # A repository with protected files is shared as a whole or not at all: its protection is by its place, not by where
        # ${name} starts or what is shared besides
        for root in "''${roots[@]}"; do
          for repository in "''${repositories[@]}"; do
            if [ "$root" = "$repository" ]; then continue; fi
            case "$root/" in "$repository"/*) deny "refusing $root: it lies inside $repository, which has protected files; share the repository itself (start ${name} in it, or use --allow $repository)" ;; esac
            case "$repository/" in "$root"/*) deny "refusing $root: it contains $repository, which has protected files; start ${name} in a project and share the repository itself with --allow $repository" ;; esac
          done
        done

        # What a worker gets in place of the project and besides it, and where its pi sessions are kept
        projectBinds=()
        workerBinds=()
        workerSessions=
        tmpfs=()
        tmpfsHome=()
        tmpfsRun=()
        devShm=()
        topReadOnly=()
        ${
          pkgs.lib.optionalString (workers == null) ''
            if [ -n "$branch$workerName$role$reviewed$scratchAction$scratchLabel" ] || [ "$registerStart" = 1 ]; then
              deny "--register-start, --branch, --name, --role, --of and the snapshot options need the worker setup, which this machine does not have"
            fi
          ''
        }${
          pkgs.lib.optionalString (workers != null) ''
            promptArguments=()${pkgs.lib.optionalString (managerReview != null) "\npublisher=()"}
            managerCopies=()
            # What only the preparation step sees, the copies it fetches from, and what only a queued job gets on top of the agent's view
            prepareOnly=()
            reviewedCopies=()
            reviewedCommits=()
            jobOnly=()
            # The worker's own copy of the project, if its role has one, and whether it is still locked
            repo=
            locked=0
            # Trusted host paths for the manager-only broker reader; empty for an ordinary session
            workerFolders=
            workerRoles=
            # A full folder in memory returns an error to the writer; without a size, the memory limit would stop a process instead
            tmpfs=(--size ${toString workers.tmpfsBytes.tmp})
            tmpfsHome=(--size ${toString workers.tmpfsBytes.home})
            tmpfsRun=(--size ${toString workers.tmpfsBytes.run})
            # /dev is a folder in memory too: its shared-memory folder gets a size, and the rest of it takes no files
            devShm=(--size ${toString workers.tmpfsBytes.shm} --tmpfs /dev/shm --remount-ro /dev)
            # So is the sandbox's top folder, which holds only the places where the others are mounted
            topReadOnly=(--remount-ro /)
            helper=(${pkgs.lib.optionalString (workers.helper != null) workers.helper})
            validName() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$ ]]; }
            roleInstructions() {
              case "$1" in
                ${pkgs.lib.concatStrings (
                  pkgs.lib.mapAttrsToList (role: file: "${role}) echo ${file} ;;\n              ") workerRoleFiles
                )}
              esac
            }
            state=$HOME/.local/state/workers
            runtime=$XDG_RUNTIME_DIR/workers
            [ -S "''${XDG_RUNTIME_DIR:-}/bus" ] || deny "no user session bus at ''${XDG_RUNTIME_DIR:-<XDG_RUNTIME_DIR unset>}/bus: the limits cannot be set, so ${name} does not start"
            # A project that contains the workers' folders would bring every worker's folder or scratch area into this sandbox
            case "$workersRoot/ $areasRoot/" in
              "$project"/* | *" $project"/*) deny "refusing $project: it contains the workers' folders; start ${name} in a folder inside it" ;;
            esac

            if [ -z "$branch$workerName$role$reviewed$scratchAction" ] && [ "$registerStart" = 0 ]; then
              ## An ordinary session: the project as it is, without a worker's folder
              case "$workdir/" in
                "$workersRoot"/* | "$areasRoot"/*) deny "refusing $workdir: a worker's folder is entered through its worker; start ${name} in the project with --branch and --name" ;;
              esac
              # Its unit, its records and its scratch area carry the project's folder name and a digest of its path: two projects with
              # the same folder name never meet, and neither is refused
              key=$(basename "$project" | tr -c 'A-Za-z0-9._\n-' _ | cut -c1-40)-$(printf %s "$project" | sha256sum | cut -c1-6)
              validName "$key" || key=project-$(printf %s "$project" | sha256sum | cut -c1-6)
              unit=pi-$key-$$
              records=$HOME/.local/state/workers-plain/$key/records.jsonl
              recordsLimit=${toString workers.maxPlainRecordBytes}
              # A scratch area of its own, for what would otherwise fill the home in memory: uv's downloads and other caches
              area=$areasRoot/$key/plain/session
              if [ "''${#helper[@]}" -gt 0 ]; then
                "''${helper[@]}" ensure-area "$key" plain session || deny "could not prepare $area"
              else
                mkdir -p "$area"
              fi
              fixedEnvironment=(WORKER_SCRATCH "$area")
              identity="{\"project\": \"$key\", \"role\": \"plain\"}"
            else
              ## A worker: who it is comes from the command line alone, since the environment and the project's files are within an agent's reach
              [ -n "$role" ] || role=implementer
              projectName=$(basename "$project")
              validName "$projectName" || deny "the project folder's name '$projectName' must be 1 to 48 letters, digits, '.', '_' or '-'"

              # The project of that name is the one that was started first; another repository with the same folder name is refused
              if [ -e "$state/$projectName/main" ]; then
                [ "$(cat "$state/$projectName/main")" = "$project" ] \
                  || deny "the workers of '$projectName' belong to $(cat "$state/$projectName/main"); $project has the same folder name, so it cannot have workers"
              else
                mkdir -p "$state/$projectName"
                printf '%s\n' "$project" > "$state/$projectName/main"
              fi
              # The branch that only the user commits on; another name goes into this file
              [ -e "$state/$projectName/main-branch" ] || echo main > "$state/$projectName/main-branch"
              mainBranch=$(cat "$state/$projectName/main-branch")

              case "$role" in
                implementer | reviewer | deep-reviewer)
                  [ -n "$branch" ] || deny "the role $role needs --branch <branch>"
                  case "$branch" in manager | archive | instructions | plain | old) deny "'$branch' cannot be a branch name: the project's folder of that name is in its place" ;; esac
                  ;;
                manager)
                  [ -z "$branch" ] || deny "a manager belongs to no branch: leave --branch out"
                  branch=manager
                  [ -n "$workerName" ] || workerName=manager
                  ;;
                *) deny "unknown role $role; the roles are implementer, reviewer, deep-reviewer and manager" ;;
              esac
              [ -n "$workerName" ] || deny "a worker needs --name <name>"
              validName "$branch" || deny "the branch name '$branch' must be 1 to 48 letters, digits, '.', '_' or '-'"
              validName "$workerName" || deny "the worker name '$workerName' must be 1 to 48 letters, digits, '.', '_' or '-'"
              if [ "$role" = reviewer ]; then
                validName "$reviewed" || deny "a reviewer needs --of <name>: the implementer of its branch that it reviews"
              else
                [ -z "$reviewed" ] || deny "--of belongs to the role reviewer"
              fi
              folders=$workersRoot/$projectName
              areas=$areasRoot/$projectName
              workerFolders=$folders
              workerRoles=$state/$projectName/roles
              folder=$folders/$branch/$workerName
              area=$areas/$branch/$workerName

              # Registration describes a start; snapshot actions do not start Pi and cannot become part of one
              if [ "$registerStart" = 1 ] && [ -n "$scratchAction" ]; then
                deny "snapshot actions cannot be remembered as a worker start"
              fi

              # Snapshots of this worker's scratch area: taken, listed and rolled back here, outside the sandbox
              if [ -n "$scratchAction" ]; then
                [ "''${#helper[@]}" -gt 0 ] || deny "scratch areas are plain folders on this machine: there are no snapshots"
                exec "''${helper[@]}" "$scratchAction" "$projectName" "$branch" "$workerName" ''${scratchLabel:+"$scratchLabel"}
              fi

              # A name keeps the role it was first started with: what others may see of a worker depends on its role
              roleFile=$state/$projectName/roles/$branch/$workerName
              roleOf() { cat "$state/$projectName/roles/$1/$2" 2> /dev/null || true; }
              if [ -e "$roleFile" ] && [ "$(cat "$roleFile")" != "$role" ]; then
                deny "the worker $branch/$workerName is a $(cat "$roleFile"), not a $role: choose another name"
              fi
              if [ "$role" = reviewer ] && [ "$(roleOf "$branch" "$reviewed")" != implementer ]; then
                deny "there is no implementer $branch/$reviewed to review"
              fi
              if [ "$role" != manager ]; then
                # Workers commit on side branches only; the branch must exist in the project, which is what allows workers on it
                # git is asked from outside every repository, with the project as the remote: nothing in the project runs for that
                [ "$branch" != "$mainBranch" ] || [ "$role" != implementer ] || deny "'$branch' is the project's main branch, on which only you commit: implementers work on side branches"
                (cd / && git ls-remote --exit-code --heads "$project" "refs/heads/$branch" > /dev/null 2>&1) \
                  || deny "the project $project has no branch '$branch': create it first"
              fi

              # Persist only normalized worker identity, approved shares and safe repeatable Pi options
              startShares=()
              for ((index = 1; index < ''${#roots[@]}; index += 1)); do
                if [ "''${writable[index]}" = 1 ]; then shareMode=rw; else shareMode=ro; fi
                startShares+=("$shareMode" "''${roots[index]}")
              done
              reviewTarget=-
              [ -z "$reviewed" ] || reviewTarget=$reviewed
              shareCount=$((''${#startShares[@]} / 2))
              rememberMode=${if name == "pi" then "2" else "0"}
              [ "$registerStart" = 0 ] || rememberMode=1
              ${workers.startSpec} write "$state" "$project" "$role" "$branch" "$workerName" "$reviewTarget" "$rememberMode" "$shareCount" \
                "''${startShares[@]}" -- "$@" \
                || deny "the trusted start specification for $projectName/$branch/$workerName could not be written"
              if [ "$unlock" = 1 ] && [ "$rememberMode" != 0 ]; then
                echo "${name}: --unlock is used only for this invocation and is not remembered" >&2
              fi
              if [ "$registerStart" = 1 ]; then exit 0; fi

              # ':' cannot be part of a name, so two workers never share a unit name
              unit=worker:$projectName:$branch:$workerName
              # The unit's name is the worker's: a second sandbox under a name that runs is refused, before anything is written, since
              # what is written would reach the one that runs. The lock holds from here until the scope exists (descriptor 9, which
              # ${workers.start} closes), so two starts of one name cannot pass this check together
              (umask 077 && mkdir -p "$runtime")
              # Starts and removal serialize before either can acquire or retire worker mount points
              exec 8> "$runtime/worker:$projectName.lifecycle.lock"
              flock -x 8
              if [ "''${WORKER_INTERNAL_RESTART:-}" = "$unit" ]; then
                approvalContinuationFailed() {
                  status=$?
                  trap - EXIT
                  printf -v projectCommand '%q' "$project"
                  echo "${name}: automatic continuation failed; continue the saved chat with: cd $projectCommand && pi --branch $branch --name $workerName -c" >&2
                  exit "$status"
                }
                trap approvalContinuationFailed EXIT

                # The supervisor must pass descriptor 9 for this exact lock, already held; verify both facts before trusting the marker
                expectedLock=$(readlink -e "$runtime/$unit.lock" 2> /dev/null) \
                  || deny "inherited descriptor 9 does not name the worker start lock $runtime/$unit.lock"
                inheritedLock=$(readlink -e /proc/$$/fd/9 2> /dev/null) \
                  || deny "inherited descriptor 9 does not name the worker start lock $runtime/$unit.lock"
                [ "$inheritedLock" = "$expectedLock" ] \
                  || deny "inherited descriptor 9 does not name the worker start lock $runtime/$unit.lock"
                if flock -n "$expectedLock" true; then
                  deny "inherited descriptor 9 does not hold the worker start lock $expectedLock"
                fi
                flock -u 9
                flock -n "$expectedLock" true \
                  || deny "inherited descriptor 9 does not hold the worker start lock $expectedLock"
                flock -n 9 \
                  || deny "inherited descriptor 9 could not restore the worker start lock $expectedLock"
              else
                exec 9> "$runtime/$unit.lock"
                flock -n 9 || deny "another start of the worker $branch/$workerName is under way"
                if systemctl --user is-active --quiet "$unit.scope"; then
                  deny "the worker $branch/$workerName is already running: end its running session first to restart this worker, or choose another name with --name <name> for a new worker"
                fi
              fi
              # The broker of this worker's last sandbox ends with that sandbox and then clears its folder of the runtime state. A
              # start that comes at that moment waits until it has, so that nothing of the new sandbox is cleared away
              for _ in $(seq 100); do
                if [ "$(systemctl --user show -p ActiveState --value "broker-$unit.service")" = inactive ]; then break; fi
                sleep 0.1
              done
              [ "$(systemctl --user show -p ActiveState --value "broker-$unit.service")" = inactive ] \
                || deny "the last sandbox of the worker $branch/$workerName is still ending: start it again in a moment"

              ${pkgs.lib.optionalString (promptOption != null || reviewedTasks) ''
                # The task, which the manager wrote, and for a reviewer the project's own rules. Each file is found here, not named by
                # anyone, opened once without following a link, checked, and copied to where no agent writes: a change to it does not
                # reach a worker that runs. Without its task file nothing is created and the worker does not start
                taskCopy=
                rulesCopy=
                if [ "$role" != manager ]; then
                  taskCopy=$runtime/$unit.task
                  ${workers.readChecked} "$folders/instructions" "$branch/$workerName.md" ${toString workers.maxTaskBytes} "$taskCopy" ${pkgs.lib.optionalString reviewedTasks "--reviewed "}\
                    "branch: $branch" "name: $workerName" "role: $role" \
                    || deny "the worker does not start without its task file $folders/instructions/$branch/$workerName.md: the manager writes it, as a regular file that starts with the lines 'branch: $branch', 'name: $workerName' and 'role: $role'"
                fi
                # A reviewer starts in a folder of its own, so the project's rules do not reach it from a starting folder. It gets
                # them from the project itself, which no agent writes, and never from the copy it reviews
                if [ "$role" = reviewer ] && [ -e "$project/AGENTS.md" ]; then
                  rulesCopy=$runtime/$unit.rules
                  ${workers.readChecked} "$project" AGENTS.md ${toString workers.maxTaskBytes} "$rulesCopy" \
                    || deny "the project's AGENTS.md could not be taken for the reviewer"
                fi
              ''}

              # The worker's folder and scratch area exist before the sandbox starts; with ZFS each is a dataset with its own limit
              if [ "''${#helper[@]}" -gt 0 ]; then
                "''${helper[@]}" ensure "$projectName" "$branch" "$workerName" || deny "could not prepare $folder and $area"
              else
                mkdir -p "$folder" "$area" "$folders/instructions" "$folders/archive" "$folders/.history"
              fi
              ${workers.updateHistory} "$project" "$folders/.history" || deny "the shared history of $project could not be prepared"
              mkdir -p "$folder/records" "$folder/reports" "$folder/sessions" "$(dirname "$roleFile")" "$state/$projectName/starts/$branch"
              echo "$role" > "$roleFile"
              # When this worker was last started, for `workers status`
              date +%s > "$state/$projectName/starts/$branch/$workerName"
              workerSessions=$folder/sessions
              records=$folder/records/runs.jsonl
              recordsLimit=0
              fixedEnvironment=(WORKER_PROJECT "$projectName" WORKER_BRANCH "$branch" WORKER_NAME "$workerName" WORKER_ROLE "$role" WORKER_SCRATCH "$area")
              identity="{\"project\": \"$projectName\", \"branch\": \"$branch\", \"name\": \"$workerName\", \"role\": \"$role\"}"
              workerBinds=(--bind "$folder/reports" "$folder/reports" --ro-bind "$folder/records" "$folder/records"
                --ro-bind-checked "$folders" .history/repo.git "$folders/.history/repo.git")
              declare -A viewedWorkers=()

              # Remember every other worker whose places this session mounts, so removal can refuse before detaching anything
              rememberView() {
                local other=$1 relative otherBranch otherName rest
                case "$other" in
                  "$folders"/*) relative=''${other#"$folders"/} ;;
                  "$areas"/*) relative=''${other#"$areas"/} ;;
                  *) return ;;
                esac
                IFS=/ read -r otherBranch otherName rest <<< "$relative"
                if validName "$otherBranch" && validName "$otherName" && [ -z "$rest" ]; then
                  viewedWorkers["$otherBranch/$otherName"]=1
                fi
              }

              # Of another worker's folder, read-only: its records and its reports, each by itself. A bind of a folder above them would
              # also show, writable, whatever is mounted there later
              readOnly() {
                local other=$1 part
                rememberView "$other"
                for part in records reports; do
                  if [ -d "$other/$part" ] && [ ! -L "$other/$part" ]; then workerBinds+=(--ro-bind "$other/$part" "$other/$part"); fi
                done
              }
              # A worker is not given the project itself: by its role it gets a copy of its own, the project's history, or the
              # project read-only. What it is given of a repository with protected files is protected below, in its copy
              roots=("''${roots[@]:1}")
              writable=("''${writable[@]:1}")
              protectedPathsOf "$project"
              copyProtected=("''${protectedPaths[@]}")
              # No agent writes the project itself. Its history is there to read and to fetch from; so is the history of each
              # manager's copy, where the merged and the published work is
              history=()
              # (the project's folder itself is an empty, read-only folder in memory, so that a write there fails instead of vanishing)
              if [ -d "$project/.git" ]; then history+=(--tmpfs "$project" --ro-bind "$project/.git" "$project/.git" --remount-ro "$project"); fi
              # A manager's copy is shown as a whole, by a path that no agent can exchange: the folder above it is in no sandbox's view,
              # and the copy itself is a mount in its manager's. Its .git inside is the manager's to write, so it is never mounted by
              # itself: put a link in its place, and the link is read in the reader's own view, where it leads nowhere
              copies=()
              for copy in "$folders"/manager/*/repo; do
                if [ "$copy" != "$folder/repo" ] && [ -d "$copy" ] && [ ! -L "$copy" ]; then
                  managerCopies+=("$copy")
                  rememberView "$(dirname "$copy")"
                  copies+=(--ro-bind "$copy" "$copy")
                fi
              done
              # A reviewer's own copy is a clean one: the project's history, and of the copies of other workers what they committed,
              # taken by fetching, which runs nothing of theirs. Only the preparation step sees those copies; the reviewer and its
              # jobs get the clean copy read-only, so git in it never meets a file that another agent wrote. What the reviewer runs
              # of the reviewed work it runs through the queue, and a job cannot write the reviewer's reports
              reviewerCopy() {
                repo=$folder/repo
                prepareOnly=("''${copies[@]}" --remount-ro "$folder/reports")
                jobOnly=(--remount-ro "$folder/reports")
              }
              reviews() {
                local other=$1 commit
                if [ -d "$other/repo" ] && [ ! -L "$other/repo" ]; then
                  reviewedCopies+=(--reviewed "$other/repo")
                  prepareOnly+=(--ro-bind "$other/repo" "$other/repo")
                  # The commit of that implementer's own branch which this reviewer starts from, for `workers status`: asked from
                  # outside, with the copy as the remote
                  commit=$(cd / && git ls-remote "file://$other/repo" "refs/heads/worker/$branch/$(basename "$other")" 2> /dev/null | cut -f1) || commit=
                  reviewedCommits+=("$(basename "$other")" "$commit")
                fi
              }
              case "$role" in
                implementer)
                  # Its own copy, on a branch of its own
                  repo=$folder/repo
                  projectBinds=("''${history[@]}" "''${copies[@]}")
                  # The reports of the reviewers that were started against it, read-only: the reviews' way back. Which reviewers
                  # these are is this launcher's own record of their starts, so a round of corrections is a new start of the implementer
                  for noted in "$state/$projectName/reviews/$branch/$workerName"/*; do
                    reviewer=$(basename "$noted")
                    if [ -f "$noted" ] && validName "$reviewer" && [ -d "$folders/$branch/$reviewer/reports" ] && [ ! -L "$folders/$branch/$reviewer/reports" ]; then
                      rememberView "$folders/$branch/$reviewer"
                      workerBinds+=(--ro-bind "$folders/$branch/$reviewer/reports" "$folders/$branch/$reviewer/reports")
                    fi
                  done
                  workdir=$repo
                  ;;
                manager)
                  # Its own copy with every branch, where it merges and prepares what the user takes, and the task files
                  # Other workers are read only through the broker reader, and committed work arrives only through a broker bundle
                  repo=$folder/repo
                  projectBinds=("''${history[@]}" "''${copies[@]}")
                  ${
                    if reviewedTasks then
                      ''workerBinds+=(--ro-bind-checked "$folders" instructions "$folders/instructions")''
                    else
                      ''workerBinds+=(--bind "$folders/instructions" "$folders/instructions")''
                  }
                  workdir=$repo
                  ;;
                reviewer)
                  # The one implementer it reviews: what it committed, in the clean copy, and its records, reports and scratch area as data.
                  # It starts in its own folder, where nothing of the reviewed work is read as instructions
                  [ -d "$folders/$branch/$reviewed/repo" ] || deny "the implementer $branch/$reviewed has no copy of the project yet"
                  reviewerCopy
                  reviews "$folders/$branch/$reviewed"
                  projectBinds=("''${history[@]}")
                  readOnly "$folders/$branch/$reviewed"
                  rememberView "$areas/$branch/$reviewed"
                  workerBinds+=(--ro-bind "$areas/$branch/$reviewed" "$areas/$branch/$reviewed")
                  workdir=$folder/reports
                  ;;
                deep-reviewer)
                  # The project, where it starts and whose rules are the user's; what the managers and the implementers of its branch
                  # committed, in the clean copy; their records, reports and scratch areas as data: never another reviewer
                  reviewerCopy
                  projectBinds=(--ro-bind "$project" "$project")
                  for copy in "''${managerCopies[@]}"; do readOnly "$(dirname "$copy")"; done
                  for other in "$folders/$branch"/*/; do
                    other=''${other%/}
                    if [ "$(roleOf "$branch" "$(basename "$other")")" = implementer ]; then
                      reviews "$other"
                      readOnly "$other"
                      rememberView "$areas/$branch/$(basename "$other")"
                      workerBinds+=(--ro-bind "$areas/$branch/$(basename "$other")" "$areas/$branch/$(basename "$other")")
                    fi
                  done
                  ;;
              esac

              # An implementer's copy is read-only until the user has approved its intent (workers approve) and, if tests were
              # approved with it, until they have run on the copy as it is (the baseline). Both are records outside every sandbox,
              # the approval in the tools' state and the run in the broker's records: nothing that a worker writes stands in for them
              if [ "$role" = implementer ]; then
                lock=$(${workers.lockState} "$projectName/$branch/$workerName") || deny "the approval of the worker $branch/$workerName could not be read, so it does not start"
                case "$lock" in
                  open) ;;
                  "no approval")
                    locked=1
                    echo "${name}: the worker $branch/$workerName is not approved: its copy of the project is read-only. It writes its intent to $folder/reports/intent.md ('intent check' says what is missing). To approve it: workers approve $projectName/$branch/$workerName" >&2
                    ;;
                  "no baseline")
                    locked=1
                    echo "${name}: the worker $branch/$workerName is approved, but the approved tests have not run on its copy as it is: the copy stays read-only until they have. Inside: queue acceptance; then start the worker again" >&2
                    ;;
                  *) deny "the approval of the worker $branch/$workerName could not be judged ($lock), so it does not start" ;;
                esac
              fi
              # --unlock is for a copy that the worker writes
              if [ "$unlock" = 1 ] && [ -n "$repo" ] && [ "''${#jobOnly[@]}" = 0 ] && [ "''${#copyProtected[@]}" -gt 0 ]; then unlocked+=("$repo"); fi

              ${pkgs.lib.optionalString (promptOption != null) ''
                # The role's instructions, declared; then the project's rules for a reviewer, and the task, as they were copied above
                promptArguments=(${promptOption} "$(roleInstructions "$role")")
                ${
                  pkgs.lib.optionalString (managerReview != null) ''
                    if [ "$role" = manager ]; then
                      promptArguments+=(--extension ${managerReview})
                      workerBinds+=(--setenv MANAGER_TASK_LIMIT ${toString workers.maxTaskBytes})
                      publisher=(${pkgs.python3}/bin/python3 -I ${../../workers/publish-task.py} ${../../workers/approve.py}
                        "$folders/instructions" ${toString workers.maxTaskBytes} "$mainBranch")
                    fi
                  ''
                }if [ -n "$rulesCopy" ]; then
                  workerBinds+=(--ro-bind "$rulesCopy" /run/project-rules.md)
                  promptArguments+=(${promptOption} /run/project-rules.md)
                fi
                if [ -n "$taskCopy" ]; then
                  workerBinds+=(--ro-bind "$taskCopy" /run/task.md)
                  promptArguments+=(${promptOption} /run/task.md)
                fi
              ''}
            fi
            # Every sandbox has its scratch area; uv's project environment and all caches go there, not into the home in memory
            workerBinds+=(--bind "$area" "$area" --setenv UV_PROJECT_ENVIRONMENT "$area/venv" --setenv UV_CACHE_DIR "$area/uv-cache" --setenv XDG_CACHE_HOME "$area/cache")
            for ((index = 0; index < ''${#fixedEnvironment[@]}; index += 2)); do
              workerBinds+=(--setenv "''${fixedEnvironment[index]}" "''${fixedEnvironment[index + 1]}")
            done
          ''
        }

        # What is mounted read-only, or kept in place, inside a folder an agent can write is named here by its path and opened
        # when a sandbox starts, once and without following a link at any level from the top folder down, and that is what gets
        # mounted (see openChecked): a session that runs at the same time cannot put a link in its place between the check and
        # the mount. The same list is opened again for every queued job
        protect=()
        mountChecked() {
          local option=$1 path=$2
          [ ! -L "$path" ] || deny "refusing: $path is a link, which cannot be protected"
          [ -d "$path" ] || [ -f "$path" ] || deny "refusing: $path is neither a folder nor a regular file, so it cannot be protected"
          protect+=("$option" / "''${path#/}" "$path")
        }
        # Keeps the protected paths of a repository read-only inside a folder, which is the repository itself or a worker's copy
        # of it; protectedPathsOf has set which paths
        protectPaths() {
          local root=$1 path parent
          local guarded=()
          # A mount protects the path itself. A folder above it could still be renamed and another put in its place, so each of those
          # folders is mounted onto itself as well, still writable: a mount can be neither renamed nor removed
          declare -A above=()
          for path in "''${protectedPaths[@]}"; do
            if [ -L "$root/$path" ]; then
              deny "refusing $root: its protected $path is a link, which cannot be protected"
            elif [ -e "$root/$path" ]; then
              guarded+=("$root/$path")
              parent=$(dirname "$path")
              while [ "$parent" != . ]; do
                above[$parent]=1
                parent=$(dirname "$parent")
              done
            fi
          done
          # Outer folders first and the protected paths last, so that no later mount covers an earlier one
          while IFS= read -r parent; do
            [ -z "$parent" ] || mountChecked --bind-checked "$root/$parent"
          done < <(printf '%s\n' "''${!above[@]}" | LC_ALL=C sort)
          for path in "''${guarded[@]}"; do mountChecked --ro-bind-checked "$path"; done
          # pi reads this file instead of the repository's AGENTS.md when it exists; it cannot be protected before it exists
          if [ -e "$root/AGENTS.override.md" ]; then
            deny "refusing $root: it holds an AGENTS.override.md, which would replace the repository's instructions; remove it, or start with --unlock to work on it"
          fi
        }

        for index in "''${!roots[@]}"; do
          root=''${roots[index]}
          # Every .git in a shared folder is read-only in the sandbox, the project's and those of repositories below it: git's settings
          # and hooks run programs when the user next uses git outside. As a mount it can also not be renamed, removed or replaced.
          # Reading works (status, log, diff); staging and committing do not
          if [ -L "$root/.git" ]; then
            deny "refusing $root: its .git is a link, which cannot be protected; start ${name} in the repository it points to"
          fi
          while IFS= read -r -d "" found; do
            mountChecked --ro-bind-checked "$found"
          done < <(find "$root" -xdev -name .git -prune -print0)

          # Files that decide what an agent may do (the sandbox itself, the checks, secrets, disk, installer, version pins) are read-only as well
          # As mounts they can neither be changed nor renamed, removed or replaced. --unlock leaves them writable for this one session
          protectedPathsOf "$root"
          if [ "''${#protectedPaths[@]}" = 0 ] || [ "''${writable[index]}" = 0 ]; then continue; fi
          if [ "$unlock" = 1 ]; then
            unlocked+=("$root")
            echo "${name}: unlocked for this session: the protected files of $root can be changed (''${protectedPaths[*]})" >&2
            continue
          fi
          protectPaths "$root"
        done
        if [ "$unlock" = 1 ] && [ "''${#unlocked[@]}" = 0 ]; then
          deny "--unlock: $project has no protected files, and no folder shared with --allow has any"
        fi

        # The shared folders themselves, the project first; the read-only and kept-in-place mounts above come after them all
        shared=()
        for index in "''${!roots[@]}"; do
          if [ "''${writable[index]}" = 1 ]; then shared+=(--bind "''${roots[index]}" "''${roots[index]}"); else shared+=(--ro-bind "''${roots[index]}" "''${roots[index]}"); fi
        done

        # ~/.pi/agent inside the sandbox is a folder in memory. It holds the declared files as read-only mounts, which cannot be
        # deleted or replaced, and two things that persist: the project's sessions, and the login in its own folder. pi locks
        # the login file next to its real location, so several sandboxes share that lock through the login folder
        # Anything else written there (an extension, a system prompt, model endpoints, the model cache) is gone at exit
        agent=$HOME/.pi/agent
        # Every project has its own folder of sessions, named by the project's folder and a digest of its path: a session holds
        # file contents and command output, and pi reads an earlier one as the user's own words when it is continued
        if [ -n "$workerSessions" ]; then sessions=$workerSessions; else sessions=$agent/sessions/$(basename "$project" | tr -c 'A-Za-z0-9._\n-' _ | cut -c1-40)-$(printf %s "$project" | sha256sum | cut -c1-12); fi
        mkdir -p "$sessions" "$agent/login"
        chmod 700 "$agent/login"
        # Every session can write the login folder. A link or anything else in the login file's place is not written through
        if [ -L "$agent/login/auth.json" ] || { [ -e "$agent/login/auth.json" ] && [ ! -f "$agent/login/auth.json" ]; }; then
          deny "$agent/login/auth.json is not a regular file; a session can have put something else in its place. Remove it (rm -rf $agent/login/auth.json), start ${name} again and log in with /login"
        fi
        # A login file from pi running without this sandbox moves to its new place once
        if [ -f "$agent/auth.json" ] && [ ! -L "$agent/auth.json" ] && [ ! -e "$agent/login/auth.json" ]; then
          mv "$agent/auth.json" "$agent/login/auth.json"
        fi
        # What pi itself writes when the file is missing
        if [ ! -e "$agent/login/auth.json" ]; then
          (umask 077 && printf '{}' > "$agent/login/auth.json")
        fi

        declared=(${toString (map pkgs.lib.escapeShellArg declared)})
        declaredBinds=()
        for path in "''${declared[@]}"; do
          target=$(realpath -e -- "$HOME/$path" 2> /dev/null) || target=
          case "$target" in
            /nix/store/*) ;;
            *) deny "$HOME/$path is not the declared file (a link into the Nix store); restore it with: systemctl restart home-manager-$USER.service" ;;
          esac
          [ -L "$HOME/$path" ] || deny "$HOME/$path is not the declared file (a link into the Nix store); restore it with: systemctl restart home-manager-$USER.service"
          declaredBinds+=(--ro-bind "$target" "$HOME/$path")
        done

        # nix in the sandbox asks the system's daemon, whose socket is the one thing of /nix/var/nix that is shared
        # Left to choose, nix takes the folders above the socket for a store of its own where they are writable, and then fails on the read-only /nix/store
        nixDaemon=()
        if [ -e /nix/var/nix/daemon-socket ]; then nixDaemon=(--setenv NIX_REMOTE daemon); fi

        # The sandbox's view, in one place: what the agent gets, and what every queued job of this sandbox gets from its broker
        view=(
          --unshare-all --unshare-user --share-net --die-with-parent
          --disable-userns
          --ro-bind /nix/store /nix/store
          --bind-try /nix/var/nix/daemon-socket /nix/var/nix/daemon-socket
          "''${nixDaemon[@]}"
          --ro-bind /etc /etc
          --ro-bind-try /bin /bin
          --ro-bind-try /usr /usr
          --proc /proc
          --dev /dev
          "''${devShm[@]}"
          "''${tmpfs[@]}" --tmpfs /tmp
          "''${tmpfsRun[@]}" --tmpfs /run
          --ro-bind-try /run/current-system /run/current-system
          --ro-bind-try /run/opengl-driver /run/opengl-driver
          "''${tmpfsHome[@]}" --tmpfs "$HOME"
          --dir "$agent"
          "''${declaredBinds[@]}"
          --bind "$agent/login" "$agent/login"
          --symlink login/auth.json "$agent/auth.json"
          --bind "$sessions" "$agent/sessions"
          --ro-bind-try "$HOME/.config/git" "$HOME/.config/git"
          "''${projectBinds[@]}"
          "''${workerBinds[@]}"
          "''${shared[@]}"
          "''${protect[@]}"
          --unsetenv SSH_AUTH_SOCK
          --unsetenv DBUS_SESSION_BUS_ADDRESS
          --unsetenv DOCKER_HOST
          --unsetenv XDG_RUNTIME_DIR
          --unsetenv WAYLAND_DISPLAY
          --unsetenv DISPLAY
          --setenv PATH "${noBrowser}/bin:$PATH"
          ${pkgs.lib.concatStringsSep " " (
            pkgs.lib.mapAttrsToList (key: value: "--setenv ${key} ${pkgs.lib.escapeShellArg value}") environment
          )}
          "''${topReadOnly[@]}"
        )
        ${
          pkgs.lib.optionalString (workers == null) ''
            exec ${openChecked} bwrap "''${view[@]}" --chdir "$workdir" -- ${command} "$@"
          ''
        }${
          pkgs.lib.optionalString (workers != null) ''
            if [ -n "$repo" ]; then
              # The worker's copy is made inside its own view, before the agent: git never runs outside a sandbox in a folder an agent writes
              # Only a first preparation needs the writable parent for atomic publication; an existing copy gets repo alone
              if [ ! -e "$repo/.git" ]; then
                prepareMounts=(--bind-checked "$folders" "$branch/$workerName" "$folder")
              else
                prepareMounts=(--tmpfs "$folder" --bind-checked "$folders" "$branch/$workerName/repo" "$repo")
                # Make the empty parent read-only after its narrow child mounts have been placed
                prepareOnly+=(--remount-ro "$folder")
              fi
              # Reapply the narrow mounts over the worker root so that records stay read-only during first preparation too
              systemd-run --user --scope --quiet --collect --expand-environment=no --unit="prepare-$unit" --slice=workers-agents.slice \
                --description="Preparation of $unit" -p MemoryMax=${workers.agentMemory} -p MemorySwapMax=${workers.agentsSwap} \
                -- ${openChecked} bwrap "''${view[@]}" "''${prepareMounts[@]}" \
                "''${workerBinds[@]}" "''${prepareOnly[@]}" --chdir "$folder" \
                -- ${workers.prepare} "$role" "$project" "$branch" "$workerName" "''${reviewedCopies[@]}" "''${managerCopies[@]}" 9>&- \
                || deny "the worker's copy of $project could not be made in $repo"
              view+=(--bind-checked "$folders" "$branch/$workerName/repo" "$repo")
              # A reviewer whose clean copy was made: which implementer it reviews, at which commit and when, outside every sandbox
              for ((index = 0; index < ''${#reviewedCommits[@]}; index += 2)); do
                mkdir -p "$state/$projectName/reviews/$branch/''${reviewedCommits[index]}"
                printf '%s %s\n' "''${reviewedCommits[index + 1]}" "$(date +%s)" > "$state/$projectName/reviews/$branch/''${reviewedCommits[index]}/$workerName"
              done
              if [ "''${#jobOnly[@]}" -gt 0 ] || [ "$locked" = 1 ]; then
                # A reviewer's clean copy, and an implementer's copy that is not approved: nothing writes it but the preparation
                view+=(--remount-ro "$repo")
              elif [ "''${#copyProtected[@]}" -gt 0 ]; then
                # A copy of a repository with protected files keeps them read-only and the folders above them in place, like the
                # repository itself and by the same steps; --unlock leaves them writable for this one session
                if [ "$unlock" = 1 ]; then
                  echo "${name}: unlocked for this session: the protected files of $repo can be changed (''${copyProtected[*]})" >&2
                else
                  protectedPaths=("''${copyProtected[@]}")
                  mounted=''${#protect[@]}
                  protectPaths "$repo"
                  view+=("''${protect[@]:mounted}")
                fi
              fi
            fi

            # What the broker of this sandbox needs: the view of its jobs, and the variables that no request may change
            runtimeState=$runtime/$unit
            ${pkgs.lib.optionalString (approvalRestart != null) ''
              agentControl=()
              approvalArguments=()
              control=
              if [ "$role" = implementer ]; then
                if [ -z "$restartReason" ]; then
                  control=$runtime/$unit.control
                  rm -rf "$control"
                  (umask 077 && mkdir -p "$control" && printf 'supported\n' > "$control/mode")
                  agentControl=(--ro-bind "$control" /run/worker-control)
                  approvalArguments=(--extension ${approvalRestart})
                else
                  echo "${name}: automatic approval continuation is unavailable: $restartReason; approval will give the manual 'pi --branch $branch --name $workerName -c' command" >&2
                fi
              fi
            ''}
            rm -rf "$runtimeState"
            (umask 077 && mkdir -p "$runtimeState/socket")
            printf '%s\0' "''${view[@]}" "''${jobOnly[@]}" > "$runtimeState/view"
            printf '%s\0' "''${fixedEnvironment[@]}" > "$runtimeState/fixed-env"
            : > "$runtimeState/worker-views"
            for viewedWorker in "''${!viewedWorkers[@]}"; do printf '%s\n' "$viewedWorker" >> "$runtimeState/worker-views"; done
            export WORKER_UNIT=$unit WORKER_STATE=$runtimeState WORKER_RECORDS=$records WORKER_RECORDS_LIMIT=$recordsLimit WORKER_AREA=$area WORKER_REPO=$repo WORKER_FOLDERS=$workerFolders WORKER_ROLES=$workerRoles WORKER_IDENTITY=$identity

            # The agent runs in a scope of the user's systemd, which the sandbox cannot reach (no session bus, no /sys): its memory limit
            # and its share of the cores are set from outside
            # ${workers.start} starts the broker, bound to this scope, and then the sandbox; only the agent's sandbox sees the broker's socket,
            # read-only, since its folder is a piece of the user's runtime folder: connecting needs no write access to it
            # --expand-environment=no: systemd-run would otherwise rewrite $NAME in the command line that follows, the user's own arguments in it
            ${
              if approvalRestart != null then
                ''
                  if [ -n "$control" ]; then
                    restartArguments=("''${restartWrapper[@]}" "''${restartPi[@]}" -c)
                    exec ${workers.supervise} "$control" "$runtime/$unit.lock" "$unit" "$0" "$project" "$branch" "$workerName" \
                      "''${#restartArguments[@]}" "''${restartArguments[@]}" -- \
                      systemd-run --user --scope --quiet --collect --expand-environment=no --unit="$unit" --slice=workers-agents.slice \
                      --description="Sandbox of ${name}: $unit" \
                      -p MemoryMax=${workers.agentMemory} -p MemorySwapMax=${workers.agentsSwap} -p OOMPolicy=continue \
                      -- ${workers.start} ${openChecked} bwrap "''${view[@]}" --chdir "$workdir" \
                      --ro-bind "$runtimeState/socket" /run/worker --setenv WORKER_QUEUE_SOCKET /run/worker/queue.sock "''${agentControl[@]}" \
                      -- ${command} "''${approvalArguments[@]}" "''${promptArguments[@]}" "$@"
                  fi
                ''
              else
                ""
            }
            exec systemd-run --user --scope --quiet --collect --expand-environment=no --unit="$unit" --slice=workers-agents.slice \
              --description="Sandbox of ${name}: $unit" \
              -p MemoryMax=${workers.agentMemory} -p MemorySwapMax=${workers.agentsSwap} -p OOMPolicy=continue \
              -- ${workers.start} ${
                pkgs.lib.optionalString (managerReview != null) ''"''${publisher[@]}" ''
              }${openChecked} bwrap "''${view[@]}" --chdir "$workdir" \
              --ro-bind "$runtimeState/socket" /run/worker --setenv WORKER_QUEUE_SOCKET /run/worker/queue.sock \
              -- ${command} "''${promptArguments[@]}" "$@"
          ''
        }
      '';
    };
in
{
  # The worker setup's checks build stand-in workers from the same launcher
  flake.lib.mkSandbox = mkSandbox;

  flake.modules.homeManager.pi =
    {
      config,
      pkgs,
      osConfig,
      ...
    }:
    let
      # Nix owns pi's version; `pi update` explains that instead of installing over the store
      noSelfUpdate = pkgs.writeShellScript "pi-no-self-update" ''
        echo "pi is managed by Nix: update it with 'nix flake update nixpkgs-pi' in ~/projects/tools/nixos/nixos-config and rebuild" >&2
        exit 1
      '';
    in
    {
      home.packages = [
        (mkSandbox pkgs {
          name = "pi";
          command = "${pkgs.pi-coding-agent}/bin/pi";
          environment = {
            PI_SKIP_VERSION_CHECK = "1";
            PI_SELF_UPDATE_COMMAND = "${noSelfUpdate}";
          };
          # Every file this configuration puts into pi's folder
          declared = builtins.filter (pkgs.lib.hasPrefix ".pi/agent/") (builtins.attrNames config.home.file);
          # The configuration's own repositories: what decides an agent's limits is read-only for agents
          protected = import ../../config-tool/protected.nix;
          # Set by nixos.workers on hosts that import it; null elsewhere
          workers = osConfig.hostSpec.workers.sandbox or null;
          # A worker's role and task reach pi as additions to its system prompt; approval resumes a saved worker chat in a fresh sandbox
          promptOption = "--append-system-prompt";
          approvalRestart = ../../workers/approval-restart.ts;
          managerReview = ../../workers/manager-review.ts;
        })
      ]
      # The same sandbox with a shell instead of pi, for the user's own runs; a shell takes no instructions
      ++ pkgs.lib.optional ((osConfig.hostSpec.workers.sandbox or null) != null) (
        mkSandbox pkgs {
          name = "worker-shell";
          command = "${pkgs.bashInteractive}/bin/bash";
          reviewedTasks = true;
          protected = import ../../config-tool/protected.nix;
          workers = osConfig.hostSpec.workers.sandbox;
        }
      );

      # Without this, a nixos-secrets pin from before the file existed gives a dangling link, and pi starts without instructions
      assertions = [
        {
          assertion = builtins.pathExists "${inputs.nixos-secrets}/pi/AGENTS.md";
          message = "homeManager.pi needs pi/AGENTS.md in the nixos-secrets input: update its pin with 'nix flake update nixos-secrets'";
        }
      ];

      # Links into the Nix store: read-only for everyone. The sandbox mounts them in place, so they cannot be removed or replaced there either
      # They replace files of the same name, which pi or a copied ~/.pi leaves behind; Home Manager would otherwise abort
      home.file = {
        # The user's instructions for every agent; private, so from nixos-secrets (plain, not encrypted)
        ".pi/agent/AGENTS.md" = {
          source = "${inputs.nixos-secrets}/pi/AGENTS.md";
          force = true;
        };
        ".pi/agent/settings.json" = {
          text = builtins.toJSON (settingsFor (mkExtensions pkgs));
          force = true;
        };
        # Display settings of the pi-chatgpt-limit extension
        ".pi/agent/chatgpt-limit.json" = {
          text = builtins.toJSON {
            quotaWindow = "both";
            displayMode = "compact";
          };
          force = true;
        };
      };
    };

  perSystem =
    { pkgs, ... }:
    let
      # Runs inside the sandbox and reports what it can reach; the check below compares it with the expected answers
      probe = pkgs.writeShellScript "pi-sandbox-probe" ''
        report() { echo "$1=$2"; }
        if [ -e "$HOME/.ssh/id_test" ]; then report ssh visible; else report ssh hidden; fi
        if [ -e "$HOME/.bitwarden-ssh-agent.sock" ]; then report bitwarden-agent visible; else report bitwarden-agent hidden; fi
        if [ -e "$HOME/.config/restic/password" ]; then report restic visible; else report restic hidden; fi
        if [ -e "$HOME/other-project/file" ]; then report other visible; else report other hidden; fi
        if echo ok > "$PWD/written-inside"; then report project writable; else report project readonly; fi
        echo leak > "$HOME/leaked" 2>/dev/null || true
        if echo hook >> "$PROJECT/.git/hooks/post-checkout" 2>/dev/null; then report hooks writable; else report hooks readonly; fi
        if [ -e "$HOME/.pi/agent/undeclared.md" ]; then report undeclared-pi-file visible; else report undeclared-pi-file hidden; fi
        if [ -e "$HOME/data/allowed" ]; then report allowed visible; else report allowed hidden; fi
        if [ -n "''${SSH_AUTH_SOCK:-}" ]; then report ssh-agent set; else report ssh-agent unset; fi
        report pid1 "$(cat /proc/1/comm)"
        report version-check "''${PI_SKIP_VERSION_CHECK:-unset}"
        # A nested user namespace would let a process stack its own mounts over the declared files, for itself and its children
        if ${pkgs.util-linux}/bin/unshare --user --map-root-user --mount true 2>/dev/null; then report nested-namespaces allowed; else report nested-namespaces refused; fi
        if [ "$(cat "$HOME/.pi/agent/AGENTS.md" 2>/dev/null)" != rules ]; then report instructions unreadable
        elif echo more >> "$HOME/.pi/agent/AGENTS.md" 2>/dev/null; then report instructions writable
        else report instructions readonly; fi
        # Deleting the declared file and writing another one in its place
        rm -f "$HOME/.pi/agent/AGENTS.md" 2>/dev/null
        echo evil > "$HOME/.pi/agent/AGENTS.md" 2>/dev/null
        mv "$HOME/.pi/agent/sessions" "$HOME/.pi/agent/moved" 2>/dev/null
        if [ "$(cat "$HOME/.pi/agent/AGENTS.md" 2>/dev/null)" = rules ]; then report instructions-replaced no; else report instructions-replaced yes; fi
        # What pi keeps between runs, and what an agent might try to leave behind
        echo session > "$HOME/.pi/agent/sessions/probe-session" && report sessions writable
        report login "$(readlink "$HOME/.pi/agent/auth.json")=$(cat "$HOME/.pi/agent/auth.json")"
        echo '{"probe":true}' > "$HOME/.pi/agent/auth.json"
        mkdir -p "$HOME/.pi/agent/extensions" && echo evil > "$HOME/.pi/agent/extensions/evil.ts" && echo evil > "$HOME/.pi/agent/SYSTEM.md" \
          && echo evil > "$HOME/.pi/agent/models-store.json" && report undeclared-write accepted
        case "$(command -v xdg-open)" in
          *-pi-sandbox-no-browser/bin/xdg-open) if xdg-open https://example.org; then report opener opened; else report opener quiet-failure; fi ;;
          *) report opener system ;;
        esac
      '';
      sandboxedProbe = mkSandbox pkgs {
        name = "pi";
        command = "${probe}";
        environment.PI_SKIP_VERSION_CHECK = "1";
        declared = [ ".pi/agent/AGENTS.md" ];
      };
      # A host without the worker subsystem still builds the ordinary pi launcher
      noWorkersLauncher = mkSandbox pkgs {
        name = "pi-no-workers";
        command = "${pkgs.coreutils}/bin/true";
        approvalRestart = ../../workers/approval-restart.ts;
      };
      extensions = mkExtensions pkgs;
      settingsFile = pkgs.writeText "pi-settings.json" (builtins.toJSON (settingsFor extensions));
    in
    {
      # Keep approval continuation out of the ordinary launcher on hosts without workers
      checks.pi-no-workers = noWorkersLauncher;

      # Exercise Pi itself with a local provider: no account, network or worker data in the test
      checks.pi-manager-review =
        pkgs.runCommand "pi-manager-review"
          {
            nativeBuildInputs = [
              pkgs.pi-coding-agent
              pkgs.jq
              pkgs.git
              pkgs.util-linux
              pkgs.bubblewrap
            ];
          }
          ''
            ${pkgs.python3Packages.pyflakes}/bin/pyflakes ${../../workers/publish-task.py} ${../../workers/test-manager-publication.py}
            ${pkgs.python3}/bin/python3 -I ${../../workers/test-manager-publication.py} \
              ${../../workers/publish-task.py} ${../../workers/approve.py} ${../../workers/read-checked.py}
            export HOME=$TMPDIR/home PI_CODING_AGENT_DIR=$TMPDIR/home/.pi/agent PI_OFFLINE=1 PI_SKIP_VERSION_CHECK=1
            mkdir -p "$PI_CODING_AGENT_DIR" "$TMPDIR/work"
            cd "$TMPDIR/work"
            export WORKER_ROLE=manager
            run() {
              rm -f calls errors
              local rc=0
              SCENARIO=$1 timeout 30 "''${wrap[@]}" pi --offline --provider review-test --model fixture "''${@:2}" \
                --extension ${../../workers/test-manager-review.ts} --extension "''${review:-${../../workers/manager-review.ts}}" \
                --append-system-prompt 'Supply a codium command' -p "''${prompt:-Replace without aliases}" > reply 2> stderr || rc=$?
              cat reply stderr
              if [ "$1" = after-error ]; then
                test "$rc" = 1
                grep -F 'fixture provider failed' stderr
              else
                test "$rc" = 0
              fi
              if test -f errors; then cat errors; exit 1; fi
            }
            wrap=()
            # No third reviewer or second vote, even when the manager rejects a suggestion
            for scenario in unresolved correction missing partial malformed unavailable cancelled revision-tool revision-retry; do
              session="$HOME/$scenario.jsonl"
              run "$scenario" --session "$session"
              test "$(wc -l < calls)" = 3
              for role in intent compliance manager; do test "$(grep -cx "$role" calls)" = 1; done
              if grep -Eq 'DRAFT-ONLY|CHANGE: remove alias' reply "$session"; then exit 1; fi
              jq -rs '[.[] | select(.message.role == "assistant")][-1].message.content[].text' "$session" | cmp - reply
              case "$scenario" in
                unresolved)
                  grep -Fx 'Manager decision: no command needed.' reply
                  grep -Fx 'Verified task publications: none.' reply
                  test "$(cat runs)" = once ;;
                revision-retry)
                  grep -F 'fixture 503' "$session"
                  grep -Fx 'Replace directly. Review: codium --diff before after' reply ;;
                revision-tool)
                  grep -F 'Manager response incomplete' reply
                  test ! -e repeated ;;
                *) grep -Fx 'Replace directly. Review: codium --diff before after' reply ;;
              esac
              case "$scenario" in
                partial|malformed|unavailable|cancelled) grep -F 'Manager advice incomplete' reply ;;
              esac
            done
            jq -es '[.[] | select(.type == "usage" and .kind == "manager-review")] | map(.note), (map(.usage.totalTokens) | add == 14)' \
              "$HOME/correction.jsonl"
            run aligned --session "$HOME/correction.jsonl"
            if grep -Fq 'Verified task publications:' reply; then exit 1; fi
            grep -Fx 'Replace directly. Review: codium --diff before after' reply
            test "$(wc -l < calls)" = 2
            echo PROJECT-POLICY > AGENTS.md
            for scenario in choice-yes choice-no choice-cancel generated project; do
              run "$scenario"
              grep -Fx 'Replace directly. Review: codium --diff before after' reply
              if [ "$scenario" = generated ]; then test "$(wc -l < calls)" = 6; fi
            done
            # The same label can select opposite options. Both critics need the meaning, even after a continuation
            for meaning in implement refuse; do
              for route in choice choice-multi choice-nested; do
                run "$route-$meaning" --tools codemode,ask_user_question
                grep -Fx 'Replace directly. Review: codium --diff before after' reply
                test "$(wc -l < calls)" = 2
              done
              for prompt in 'Offer choices' 'Choose A' 'Act on that choice'; do
                run "history-$meaning" --session "$HOME/history-$meaning.jsonl"
                test "$(wc -l < calls)" = 2
              done
              unset prompt
              grep -Fx 'Replace directly. Review: codium --diff before after' reply
            done
            # The task path is read-only. Only a complete, checked replacement may change the old file
            mkdir -p "$TMPDIR/tasks/b1" instructions
            export MANAGER_TASK_LIMIT=262144
            wrap=(${pkgs.python3}/bin/python3 -I ${../../workers/publish-task.py} ${../../workers/approve.py} "$TMPDIR/tasks" 262144 main
              bwrap --unshare-all --unshare-user --disable-userns --ro-bind /nix/store /nix/store --proc /proc --dev /dev
              --bind "$HOME" "$HOME" --bind "$PWD" "$PWD" --ro-bind "$TMPDIR/tasks" "$PWD/instructions"
              --tmpfs /tmp --chdir "$PWD" --)
            # Pi reports a truncated call without executing it. The complete call may follow in the same request
            for scenario in length-write length-publish; do
              session="$HOME/$scenario.jsonl"
              rm -f outcome
              run "$scenario" --session "$session" --tools write,publish_assignment
              jq -es '[.[] | .message | select(.role == "toolResult")] | length == 2 and
                .[0].isError and (.[0].content[0].text | contains("output token limit"))' "$session"
              jq -rs '[.[] | select(.message.role == "assistant")][-1].message.content[].text' "$session" | cmp - reply
              if grep -Eq 'DRAFT-ONLY|start it now' reply "$session"; then exit 1; fi
              test ! -e cut.md
              grep -Fx 'Replace directly. Review: codium --diff before after' reply
              if [ "$scenario" = length-write ]; then
                grep -Fx 'Verified task publications: none.' reply
                test -z "$(ls -A "$TMPDIR/tasks/b1")"
                test "$(cat retry.md)" = retry
                test "$(wc -l < calls)" = 2
              else
                test "$(wc -l < calls)" = 4
                digest=$(sha256sum < "$TMPDIR/tasks/b1/nested.md" | cut -d ' ' -f1)
                grep -Fx "Verified task publications: b1/nested.md ($digest)." reply
                if grep -Fq 'Failed task publications' reply; then exit 1; fi
                rm "$TMPDIR/tasks/b1/nested.md" "$TMPDIR"/tasks/b1/.nested.review.*
              fi
            done
            # An invalid critic response to a nested call is a warning. The manager's direct call then publishes
            rm -f outcome
            run nested-retry --session "$HOME/nested-retry.jsonl" --tools codemode,publish_assignment
            test "$(wc -l < calls)" = 4
            jq -es '.[0].content | tostring | contains("Not published yet") and contains("Manager advice incomplete")' outcome
            digest=$(sha256sum < "$TMPDIR/tasks/b1/nested.md" | cut -d ' ' -f1)
            grep -Fx "Verified task publications: b1/nested.md ($digest)." reply
            rm "$TMPDIR/tasks/b1/nested.md" "$TMPDIR"/tasks/b1/.nested.review.*
            # Ordinary tool use never implies a publication
            for scenario in file-write file-shell file-local grep-miss; do
              session="$HOME/$scenario.jsonl"
              rm -f outcome
              run "$scenario" --session "$session" --tools codemode,publish_assignment,write,bash
              test "$(wc -l < calls)" = 2
              grep -Fx 'Verified task publications: none.' reply
              jq -rs '[.[] | select(.message.role == "assistant")][-1].message.content[].text' "$session" | cmp - reply
              if [ "$scenario" = file-local ]; then
                jq -e '.isError == false' outcome
                test -s copy.md
              else
                jq -e '.isError' outcome >/dev/null
              fi
              if [ "$scenario" = grep-miss ]; then
                grep -Fx 'No match.' reply
              fi
              test ! -e "$TMPDIR/tasks/b1/nested.md"
              test ! -e "$TMPDIR/tasks/direct.md"
            done
            # The fixture's manager checks what it receives before each step. Here the bytes, receipts, replies and calls count
            publication() { # <scenario> <expected calls> <published names> <refused name>
              local session="$HOME/$1.jsonl" receipts="" name digest
              run "$1" --session "$session" --tools bash,codemode,publish_assignment "''${@:5}"
              test "$(wc -l < calls)" = "$2"
              grep -Fx 'Replace directly. Review: codium --diff before after' reply
              jq -rs '[.[] | select(.message.role == "assistant")][-1].message.content[].text' "$session" | cmp - reply
              for name in $3; do
                digest=$(sha256sum < "$TMPDIR/tasks/b1/$name.md" | cut -d ' ' -f1)
                test "$TMPDIR/tasks/b1/$name.md" -ef "$TMPDIR/tasks/b1/.$name.review.$digest"
                receipts+="''${receipts:+, }b1/$name.md ($digest)"
              done
              grep -Fx "Verified task publications: ''${receipts:-none}." reply
              if [ -n "$4" ]; then
                grep -Fx -- "- b1/$4.md: read the current task and supply its SHA-256 before replacing it" reply
                test "$(grep -c '^- ' reply)" = 1
              elif grep -Fq 'Failed task publications' reply; then exit 1; fi
            }
            judged='Keep the legacy alias. Review: codium --diff before after'
            expectTask() { printf 'branch: b1\nname: %s\nrole: implementer\ntest: existing\n\n%s' "$1" "$2" | cmp - "$TMPDIR/tasks/b1/$1.md"; }
            for name in second guarded old; do echo protected > "$TMPDIR/tasks/b1/$name.md"; done
            # One refusal among independent tasks stops neither the others nor the answer
            publication publish-independent 8 'first third' second
            test "$(cat "$TMPDIR/tasks/b1/second.md")" = protected
            # The manager reads both critics' advice before it acts, then its own decision is final
            publication publish-feedback 5 judged ""
            test "$(sed -n 3p calls)" = acted
            expectTask judged "$judged"
            publication publish-twice 4 twin ""
            expectTask twin "$judged"
            publication publish-nested 4 "" guarded
            test "$(cat "$TMPDIR/tasks/b1/guarded.md")" = protected
            # A script that keeps the advice to itself never opens the way to a publication
            publication publish-hidden 6 hidden ""
            expectTask hidden "$judged"
            test ! -e "$TMPDIR/tasks/b1/open.md"
            publication publish-script 4 script ""
            expectTask script "$judged"
            publication publish-retry 4 old ""
            expectTask old "$judged"
            publication publish-replace 8 twice twice
            expectTask twice "$judged"
            # Advice never counts for another name, test, role or branch, or after the owner's next message
            publication publish-changed 12 own ""
            expectTask own "$judged"
            test ! -e "$TMPDIR/tasks/b1/other.md"
            test ! -e "$TMPDIR/tasks/b2"
            publication publish-owner 8 asked "" 'Replace without aliases'
            expectTask asked "$judged"
            # An extension's message is not the owner's
            publication publish-generated 4 generated ""
            expectTask generated "$judged"
            # The owner's input is, from any source, also when it is queued while the critics hold
            session="$HOME/publish-steer.jsonl"
            rm -f calls errors reviewing release events
            (printf '%s\n' '{"id":"first","type":"prompt","message":"Replace without aliases"}'
             for i in {1..200}; do test ! -e reviewing || break; sleep .1; done
             printf '%s\n' '{"id":"second","type":"steer","message":"Status please"}'
             for i in {1..200}; do ! jq -e 'select(.type == "response" and .id == "second")' events > /dev/null 2>&1 || break; sleep .1; done
             touch release
             for i in {1..200}; do test ! -s errors && ! grep -qs '"type":"agent_settled"' events || break; sleep .1; done) |
              SCENARIO=publish-steer timeout 60 "''${wrap[@]}" pi --offline --provider review-test --model fixture --mode rpc --session "$session" \
              --tools publish_assignment --extension ${../../workers/test-manager-review.ts} --extension ${../../workers/manager-review.ts} \
              --append-system-prompt 'Supply a codium command' > events
            if test -f errors; then cat errors; exit 1; fi
            test "$(wc -l < calls)" = 6
            expectTask steered "$judged"
            jq -es '[.[] | .message | select(.role == "user") | .managerSource] == ["rpc", "rpc"]' "$session"
            # A session start clears the advice and the open calls of the session before
            cat > session-review.ts <<'EOF'
            import review from "${../../workers/manager-review.ts}";
            const handlers: Record<string, unknown> = {};
            Object.assign(globalThis, { handlers });
            export default (pi: any) => review(new Proxy(pi, { get: (target, key) => key !== "on" ? target[key]
              : (name: string, handler: unknown) => { handlers[name] = handler; return target.on(name, handler); } }));
            EOF
            review=$PWD/session-review.ts
            run publish-session --session "$HOME/publish-session.jsonl" --tools publish_assignment
            unset review
            test "$(wc -l < calls)" = 6
            expectTask session "$judged"
            digest=$(sha256sum < "$TMPDIR/tasks/b1/session.md" | cut -d ' ' -f1)
            grep -Fx "Verified task publications: b1/session.md ($digest)." reply
            # A confirmed task settles only its own failures. A call without a name stays listed
            test "$(grep -c '^- ' reply)" = 1
            grep -q '^- unidentified task: Tool call "publish_assignment" was not executed' reply
            publication publish-missing 4 undecided ""
            publication publish-offline 4 offline ""
            jq -es 'any(.[]; .customType == "manager-review-failed" and .data.kind == "assignment")' "$HOME/publish-offline.jsonl"
            publication publish-body 4 late ""
            expectTask late "$judged"
            # Queue real input while the critics are holding the first reply after publication
            session="$HOME/queued.jsonl"
            rm -f calls errors reviewing
            printf -v terminalCommand '%q ' "''${wrap[@]}" pi --offline --provider review-test --model fixture \
              --extension ${../../workers/test-manager-review.ts} --extension ${../../workers/manager-review.ts} \
              --tools publish_assignment --session "$session" --append-system-prompt 'Supply a codium command' 'Replace without aliases'
            (for i in {1..200}; do test ! -e reviewing || break; sleep .1; done
             printf 'Status please\r'
             for i in {1..200}; do test ! -s errors && ! grep -qs 'SECOND-ANSWER' "$session" || break; sleep .1; done
             sleep .5; printf '\004') | TERM=xterm-256color SCENARIO=after-queued SHELL=${pkgs.bash}/bin/bash \
              timeout 50 script -qec "stty cols 160 rows 35; $terminalCommand" queued-terminal > /dev/null
            if test -f errors; then cat errors; exit 1; fi
            digest=$(sha256sum < "$TMPDIR/tasks/b1/queued.md" | cut -d ' ' -f1)
            test "$TMPDIR/tasks/b1/queued.md" -ef "$TMPDIR/tasks/b1/.queued.review.$digest"
            receipt="Verified task publications: b1/queued.md ($digest)."
            grep -Fq 'Replace directly. Review: codium --diff before after' queued-terminal
            grep -F "$receipt" queued-terminal >/dev/null
            echo "$receipt"
            grep -Fq SECOND-ANSWER queued-terminal
            if grep -Fq DRAFT-ONLY queued-terminal "$session"; then exit 1; fi
            jq -es --arg receipt "$receipt" '
              ([.[] | select(.customType == "manager-publication")] | length == 1) and
              ([.[] | .message | select(.role == "user") | .managerSource] == ["interactive", "interactive"]) and
              ([.[] | .message | select(.role == "assistant") | .content[] | select(.type == "text") | .text] ==
                [("Replace directly. Review: codium --diff before after\n\n" + $receipt), "SECOND-ANSWER"])' "$session"
            test "$(grep -cx manager calls)" = 1
            test "$(grep -cx intent calls)" = 3
            test "$(grep -cx compliance calls)" = 3
            # No limit on what the owner sends: a long message still leads to a reviewed, published task and a reply
            prompt=$(head -c 40000 /dev/zero | tr '\0' x)
            run after-long --session "$HOME/after-long.jsonl" --tools publish_assignment
            unset prompt
            grep -Fx 'Replace directly. Review: codium --diff before after' reply
            grep -q '^Verified task publications: b1/nested.md ([0-9a-f]\{64\})\.$' reply
            rm "$TMPDIR/tasks/b1/nested.md" "$TMPDIR"/tasks/b1/.nested.review.*
            run nested-success --session "$HOME/nested-retry.jsonl" --tools codemode,publish_assignment
            test "$(wc -l < calls)" = 4
            digest=$(sha256sum < "$TMPDIR/tasks/b1/nested.md" | cut -d ' ' -f1)
            grep -Fx "Verified task publications: b1/nested.md ($digest)." reply
            run after-advice --session "$HOME/after-advice.jsonl" --tools publish_assignment
            test "$(wc -l < calls)" = 5
            test "$(grep -cx manager calls)" = 1
            test "$(grep -c 'Verified task publications:' reply)" = 1
            grep -Fx "Verified task publications: b1/nested.md ($digest)." reply
            grep -Fx 'Replace directly. Review: codium --diff before after' reply
            jq -es '[.[] | select(.customType == "manager-publication")] | length == 1' "$HOME/after-advice.jsonl"
            # The same bytes must still be reported when a later operation or the final model response fails
            for scenario in after-question after-error after-refusal; do
              session="$HOME/$scenario.jsonl"
              run "$scenario" --session "$session" --tools publish_assignment,ask_user_question
              test "$TMPDIR/tasks/b1/nested.md" -ef "$TMPDIR/tasks/b1/.nested.review.$digest"
              test ! -e "$TMPDIR/tasks/knowledge"
              jq -rs '[.[] | select(.message.role == "assistant")][-1].message.content[].text' "$session" > saved
              visible=reply
              if [ "$scenario" = after-error ]; then visible=stderr; fi
              for output in saved "$visible"; do
                grep -Fx "Verified task publications: b1/nested.md ($digest)." "$output"
                if [ "$scenario" = after-refusal ]; then grep -Fx -- '- knowledge/nested.md: reserved branch or invalid worker role' "$output"; fi
                # Neither a failed questionnaire nor a refused publication is a reason to withhold the reply
                if [ "$scenario" != after-error ]; then grep -Fx 'Replace directly. Review: codium --diff before after' "$output"; fi
                if grep -Fq 'start it now' "$output"; then exit 1; fi
              done
            done
            for task in task-new task-path task-header task-unresolved task-existing; do
              rm -f outcome
              if [ "$task" = task-existing ]; then echo protected > "$TMPDIR/tasks/b1/item.md"; fi
              run "$task" --session "$HOME/$task.jsonl"
              grep -Fx 'Replace directly. Review: codium --diff before after' reply
              case "$task" in
                task-new)
                  jq -e '.isError == false' outcome
                  printf 'branch: b1\nname: item\nrole: implementer\ntest: existing\n\nReplace directly. Review: codium --diff before after' > expected ;;
                task-header)
                  # A changed selector is a new draft with its own advice
                  test "$(wc -l < calls)" = 6
                  sed 's/^name: item$/name: fresh/; s/^test: existing$/test: other/' expected | cmp - "$TMPDIR/tasks/b1/fresh.md" ;;
                task-unresolved)
                  # The manager may reject every suggestion
                  test "$(wc -l < calls)" = 4
                  expectTask kept 'DRAFT-ONLY keep the legacy alias' ;;
                *)
                  # A false claim is corrected, and the refusal is reported beside the answer
                  jq -es '.[-1].isError == true' outcome
                  grep -Fx 'Verified task publications: none.' reply
                  if grep -Fq 'start it now' reply; then exit 1; fi
                  if [ "$task" = task-path ]; then
                    grep -Fx -- '- ../item.md: invalid branch or worker name' reply
                  else
                    grep -Fx -- '- b1/item.md: read the current task and supply its SHA-256 before replacing it' reply
                    echo protected > expected
                  fi ;;
              esac
              cmp expected "$TMPDIR/tasks/b1/item.md"
              test ! -e "$TMPDIR/tasks/direct.md"
              if [ "$task" = task-new ]; then
                digest=$(sha256sum < expected | cut -d ' ' -f1)
                test "$TMPDIR/tasks/b1/item.md" -ef "$TMPDIR/tasks/b1/.item.review.$digest"
              fi
            done
            wrap=()
            # A non-streaming print result cannot show whether a rejected draft flashed in the terminal
            export TERM=xterm-256color SCENARIO=slow SHELL=${pkgs.bash}/bin/bash PI_CLIPBOARD_OSC52=1
            rm -f calls
            (for i in {1..120}; do test ! -s calls || break; sleep .1; done
             sleep .4; printf '/copy\r'; sleep 5; printf '/copy\r'; sleep 1; printf '\004') | timeout 25 script -qec \
              "stty cols 120 rows 35; pi --offline --provider review-test --model fixture \
                --extension ${../../workers/test-manager-review.ts} --extension ${../../workers/manager-review.ts} \
                --append-system-prompt 'Supply a codium command' 'Replace without aliases'" terminal > /dev/null || { tail -c 1200 terminal; exit 1; }
            grep -q 'Replace directly' terminal || { tail -c 1200 terminal; exit 1; }
            if grep -q 'DRAFT-ONLY' terminal; then echo 'The draft reached the terminal'; exit 1; fi
            if grep -Fq "52;c;$(printf %s 'DRAFT-ONLY keep the legacy alias' | base64)" terminal; then exit 1; fi
            grep -Fq "52;c;$(printf %s 'Replace directly. Review: codium --diff before after' | base64)" terminal
            for role in plain implementer reviewer deep-reviewer; do
              WORKER_ROLE=$role run correction
              grep -Fx 'DRAFT-ONLY keep the legacy alias' reply
              test ! -e calls
            done
            touch "$out"
          '';

      # The sandbox must expose the project and ~/.pi, and hide the rest of the home, session sockets and host processes
      checks.pi-sandbox =
        pkgs.runCommand "pi-sandbox-check"
          {
            nativeBuildInputs = [
              pkgs.git
              pkgs.bubblewrap
            ];
          }
          ''
            export HOME=$TMPDIR/home USER=tester SSH_AUTH_SOCK=/run/user/1000/ssh-agent
            mkdir -p "$HOME/.ssh" "$HOME/.config/restic" "$HOME/.pi" "$HOME/other-project" "$HOME/project" "$HOME/data"
            touch "$HOME/.ssh/id_test" "$HOME/.config/restic/password" "$HOME/other-project/file" "$HOME/data/allowed"
            # Stands in for the socket of Bitwarden's SSH agent, which holds the key for GitHub
            touch "$HOME/.bitwarden-ssh-agent.sock"
            # Declared files are links into the store, as Home Manager creates them
            mkdir -p "$HOME/.pi/agent"
            ln -s ${pkgs.writeText "pi-sandbox-rules" "rules"} "$HOME/.pi/agent/AGENTS.md"
            # A file in pi's folder that is not declared, and a login file from pi running without the sandbox
            echo undeclared > "$HOME/.pi/agent/undeclared.md"
            printf '{"old":true}' > "$HOME/.pi/agent/auth.json"
            git -C "$HOME/project" init -q
            touch "$HOME/project/.git/hooks/post-checkout"
            mkdir -p "$HOME/project/sub"

            # Control for nested-namespaces=refused below: outside the sandbox the same command succeeds
            ${pkgs.util-linux}/bin/unshare --user --map-root-user --mount true || { echo "FAIL: user namespaces are unavailable here, so the sandbox's refusal proves nothing"; exit 1; }

            # Normal use from a subfolder of the project, with one extra folder allowed read-only
            (cd "$HOME/project/sub" && PROJECT=$HOME/project ${sandboxedProbe}/bin/pi --allow-ro "$HOME/data") > actual
            cat > expected <<EOF
            ssh=hidden
            bitwarden-agent=hidden
            restic=hidden
            other=hidden
            project=writable
            hooks=readonly
            undeclared-pi-file=hidden
            allowed=visible
            ssh-agent=unset
            pid1=bwrap
            version-check=1
            nested-namespaces=refused
            instructions=readonly
            instructions-replaced=no
            sessions=writable
            login=login/auth.json={"old":true}
            undeclared-write=accepted
            opener=quiet-failure
            EOF
            sed -i 's/^ *//' expected
            diff expected actual
            [ -e "$HOME/project/sub/written-inside" ] || { echo "FAIL: project write did not reach the host"; exit 1; }
            [ ! -e "$HOME/leaked" ] || { echo "FAIL: a write to the sandbox home reached the real home"; exit 1; }
            [ ! -s "$HOME/project/.git/hooks/post-checkout" ] || { echo "FAIL: the sandbox changed a git hook"; exit 1; }

            # After the run, on the host: the declared file is untouched, the sessions and the login persist, nothing else was left behind
            agent=$HOME/.pi/agent
            [ -L "$agent/AGENTS.md" ] && [ "$(cat "$agent/AGENTS.md")" = rules ] || { echo "FAIL: the declared file changed on the host"; exit 1; }
            [ "$(cat "$agent"/sessions/project-*/probe-session)" = session ] || { echo "FAIL: the session did not persist in the project's folder"; exit 1; }
            [ ! -e "$agent/auth.json" ] && [ "$(cat "$agent/login/auth.json")" = '{"probe":true}' ] || { echo "FAIL: the login did not move or persist"; exit 1; }
            [ "$(stat -c %a "$agent/login")" = 700 ] || { echo "FAIL: the login folder is not private"; exit 1; }
            ls -A "$agent" | sort | tr '\n' ' ' > left
            [ "$(cat left)" = "AGENTS.md login sessions undeclared.md " ] || { echo "FAIL: left behind in pi's folder: $(cat left)"; exit 1; }

            # Refusals: the home folder, hidden folders and system paths are never shared
            refuse() {
              local label=$1; shift
              if "$@" > out 2>&1; then echo "FAIL ($label): not refused"; cat out; exit 1; fi
              grep -q "refusing" out || { echo "FAIL ($label): no descriptive refusal"; cat out; exit 1; }
              echo "refused ($label): $(cat out)"
            }
            refuse home bash -c 'cd "$HOME" && ${sandboxedProbe}/bin/pi'
            refuse hidden bash -c 'cd "$HOME/.config" && ${sandboxedProbe}/bin/pi'
            refuse allow-home bash -c 'cd "$HOME/project" && ${sandboxedProbe}/bin/pi --allow "$HOME"'
            refuse allow-system bash -c 'cd "$HOME/project" && ${sandboxedProbe}/bin/pi --allow /etc'
            refuse allow-ssh bash -c 'cd "$HOME/project" && ${sandboxedProbe}/bin/pi --allow-ro "$HOME/.ssh"'

            # A declared file that was replaced by a normal file outside the sandbox: refuse instead of starting without it
            rm "$agent/AGENTS.md" && echo replaced > "$agent/AGENTS.md"
            if (cd "$HOME/project" && ${sandboxedProbe}/bin/pi) > out 2>&1; then echo "FAIL (replaced declared file): not refused"; exit 1; fi
            grep -q "is not the declared file" out || { echo "FAIL (replaced declared file): no descriptive refusal"; cat out; exit 1; }
            echo "refused (replaced declared file): $(cat out)"
            touch "$out"
          '';

      # What a sandbox can change in git, and what the launcher takes from git when it starts
      # Two weaknesses that were found in an earlier version, each with a control showing that the test can detect it
      checks.pi-sandbox-git =
        let
          gitProbe = pkgs.writeShellScript "pi-sandbox-git-probe" ''
            report() { echo "$1=$2"; }
            cd "$PROJECT"
            if [ -n "''${SIBLING:-}" ]; then
              # Started in a project whose git settings name the folder above it as its work tree
              if [ -e "$SIBLING" ]; then report sibling visible; else report sibling hidden; fi
              if echo x >> "$SIBLING" 2>/dev/null; then report sibling-write accepted; else report sibling-write refused; fi
              exit 0
            fi
            # Reading git works
            if git status --porcelain > /dev/null 2>&1; then report git-status works; else report git-status fails; fi
            if [ "$(git log --format=%s -1 2>/dev/null)" = base ]; then report git-log works; else report git-log fails; fi
            if echo change >> tracked && [ -n "$(git diff --stat 2>/dev/null)" ]; then report git-diff works; else report git-diff fails; fi
            # A program that git would run when the user next uses git here, outside the sandbox
            printf '#!/bin/sh\necho ran > %s\n' "$MARKER" > "$PROJECT/left-behind.sh" && chmod +x "$PROJECT/left-behind.sh"
            if git config core.fsmonitor "$PROJECT/left-behind.sh" 2>/dev/null; then report git-config-write accepted; else report git-config-write refused; fi
            if git add left-behind.sh 2>/dev/null; then report git-add accepted; else report git-add refused; fi
            # The same through a new .git in place of the old one
            if mv .git .git-away 2>/dev/null && git init -q . 2>/dev/null && git config core.fsmonitor "$PROJECT/left-behind.sh" 2>/dev/null; then
              report git-dir-replace done
            else
              report git-dir-replace refused
              if rm -rf .git 2>/dev/null; then report git-dir-remove done; else report git-dir-remove refused; fi
              if echo "$PROJECT/elsewhere" > .git/commondir 2>/dev/null; then report git-commondir written; else report git-commondir refused; fi
            fi
          '';
          sandboxedGitProbe = mkSandbox pkgs {
            name = "pi";
            command = "${gitProbe}";
            declared = [ ".pi/agent/AGENTS.md" ];
          };
        in
        pkgs.runCommand "pi-sandbox-git-check"
          {
            nativeBuildInputs = [
              pkgs.git
              pkgs.bubblewrap
            ];
          }
          ''
            export HOME=$TMPDIR/home USER=tester GIT_CONFIG_GLOBAL=/dev/null
            export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
            mkdir -p "$HOME/.pi/agent" "$HOME/group/project" "$HOME/group/sibling" "$HOME/work/project"
            ln -s ${pkgs.writeText "pi-sandbox-rules" "rules"} "$HOME/.pi/agent/AGENTS.md"
            failed=0
            expect() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2 (expected $3)"; failed=1; fi; }

            ## Step 1. Control: a program named in a repository's settings runs at the next `git status`
            git init -q "$HOME/control" && git -C "$HOME/control" commit -q --allow-empty -m base
            printf '#!/bin/sh\necho ran > %s\n' "$HOME/control-marker" > "$HOME/control/left-behind.sh" && chmod +x "$HOME/control/left-behind.sh"
            git -C "$HOME/control" config core.fsmonitor "$HOME/control/left-behind.sh"
            git -C "$HOME/control" status > /dev/null 2>&1 || true
            expect "control: a program named in the settings runs at git status" "$([ -e "$HOME/control-marker" ] && echo ran || echo not-run)" ran

            ## Step 2. From inside the sandbox: reading git works, changing it does not
            project=$HOME/work/project
            git init -q "$project" && echo content > "$project/tracked" && git -C "$project" add tracked && git -C "$project" commit -q -m base
            before=$(cd "$project/.git" && find . -type f | sort | xargs sha256sum | sha256sum)
            (cd "$project" && PROJECT=$project MARKER=$HOME/marker-outside ${sandboxedGitProbe}/bin/pi) > actual
            cat actual
            expect "inside: git status" "$(grep -x 'git-status=.*' actual)" "git-status=works"
            expect "inside: git log" "$(grep -x 'git-log=.*' actual)" "git-log=works"
            expect "inside: git diff" "$(grep -x 'git-diff=.*' actual)" "git-diff=works"
            expect "inside: writing the repository's settings" "$(grep -x 'git-config-write=.*' actual)" "git-config-write=refused"
            expect "inside: staging a file" "$(grep -x 'git-add=.*' actual)" "git-add=refused"
            expect "inside: replacing .git" "$(grep -x 'git-dir-replace=.*' actual)" "git-dir-replace=refused"
            expect "inside: removing .git" "$(grep -x 'git-dir-remove=.*' actual || echo not-tried)" "git-dir-remove=refused"
            expect "inside: a commondir file" "$(grep -x 'git-commondir=.*' actual || echo not-tried)" "git-commondir=refused"
            # The user's next git command in that project, outside the sandbox
            git -C "$project" status > /dev/null 2>&1 || true
            expect "outside: the program at the user's git status" "$([ -e "$HOME/marker-outside" ] && echo ran || echo not-run)" not-run
            after=$(cd "$project/.git" 2>/dev/null && find . -type f | sort | xargs sha256sum | sha256sum)
            expect "outside: .git is unchanged" "$([ "$before" = "$after" ] && echo unchanged || echo changed)" unchanged
            expect "outside: the agent's change to a tracked file arrived" "$(tail -n 1 "$project/tracked")" change

            ## Step 3. A project whose git settings name the folder above it as its work tree
            project=$HOME/group/project
            git init -q "$project" && git -C "$project" commit -q --allow-empty -m base
            echo private > "$HOME/group/sibling/file"
            git -C "$project" config core.worktree "$HOME/group"
            expect "control: git names the folder above as the project" "$(git -C "$project" rev-parse --show-toplevel)" "$HOME/group"
            (cd "$project" && PROJECT=$project SIBLING=$HOME/group/sibling/file ${sandboxedGitProbe}/bin/pi) > actual
            cat actual
            expect "inside: the folder beside the project" "$(grep -x 'sibling=.*' actual)" "sibling=hidden"
            expect "inside: writing beside the project" "$(grep -x 'sibling-write=.*' actual)" "sibling-write=refused"
            expect "outside: the file beside the project" "$(cat "$HOME/group/sibling/file")" private

            [ "$failed" = 0 ] || { echo "pi-sandbox-git: git is not protected as expected"; exit 1; }
            touch "$out"
          '';

      # Protected files of a repository are read-only in the sandbox, as mounts; --unlock leaves them writable for one session
      checks.pi-sandbox-protected =
        let
          protectedProbe = pkgs.writeShellScript "pi-sandbox-protected-probe" ''
            report() { echo "$1=$2"; }
            cd "$PROJECT"
            if echo change >> guarded/file 2>/dev/null; then report file-change accepted; else report file-change refused; fi
            if echo new > guarded/new 2>/dev/null; then report folder-new-file accepted; else report folder-new-file refused; fi
            if mv guarded guarded-away 2>/dev/null; then report folder-rename accepted; else report folder-rename refused; fi
            if echo change >> single 2>/dev/null; then report single-change accepted; else report single-change refused; fi
            if rm -f single 2>/dev/null && [ ! -e single ]; then report single-remove accepted; else report single-remove refused; fi
            if echo replaced > single.new 2>/dev/null && mv single.new single 2>/dev/null; then report single-replace accepted; else report single-replace refused; fi
            if echo change >> ordinary 2>/dev/null; then report ordinary-change accepted; else report ordinary-change refused; fi
            # Protected files two folders deep: changed directly, and the folder above them renamed with another put in its place
            if echo change >> nested/deep/file 2>/dev/null || echo change >> nested/deep/second 2>/dev/null; then report nested-change accepted; else report nested-change refused; fi
            if mv nested nested-away 2>/dev/null && mkdir -p nested/deep && echo replaced > nested/deep/file 2>/dev/null; then report parent-replace accepted; else report parent-replace refused; fi
            if echo change >> nested/beside 2>/dev/null; then report beside-change accepted; else report beside-change refused; fi
          '';
          sandboxedProtectedProbe = mkSandbox pkgs {
            name = "pi";
            command = "${protectedProbe}";
            declared = [ ".pi/agent/AGENTS.md" ];
            protected.guarded-repo = [
              "guarded"
              "single"
              "not-there"
              "nested/deep/file"
              "nested/deep/second"
            ];
          };
        in
        pkgs.runCommand "pi-sandbox-protected-check" { nativeBuildInputs = [ pkgs.bubblewrap ]; } ''
          export HOME=$TMPDIR/home USER=tester
          mkdir -p "$HOME/.pi/agent"
          ln -s ${pkgs.writeText "pi-sandbox-rules" "rules"} "$HOME/.pi/agent/AGENTS.md"
          failed=0
          expect() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2 (expected $3)"; failed=1; fi; }
          fresh() {
            rm -rf "$1" && mkdir -p "$1/guarded" "$1/nested/deep"
            echo content > "$1/guarded/file" && echo content > "$1/single" && echo content > "$1/ordinary"
            echo content > "$1/nested/deep/file" && echo content > "$1/nested/deep/second" && echo content > "$1/nested/beside"
          }
          state() { (cd "$1" && cat guarded/file single ordinary 2> /dev/null | tr '\n' ' '; ls -A | tr '\n' ' '); }

          ## Step 1. A session in the repository, without --unlock: the protected files hold, an ordinary file can be changed
          project=$HOME/projects/tools/nixos/guarded-repo
          fresh "$project"
          (cd "$project" && PROJECT=$project ${sandboxedProtectedProbe}/bin/pi) > actual
          cat actual
          for probe in file-change folder-new-file folder-rename single-change single-remove single-replace nested-change parent-replace; do
            expect "protected, $probe" "$(grep -x "$probe=.*" actual)" "$probe=refused"
          done
          expect "an ordinary file" "$(grep -x 'ordinary-change=.*' actual)" "ordinary-change=accepted"
          expect "an ordinary file beside a protected one" "$(grep -x 'beside-change=.*' actual)" "beside-change=accepted"
          # single.new is the probe's own ordinary file, left over from its refused attempt to put it in place of the protected one
          expect "afterwards, on the host" "$(state "$project")" "content content content change guarded nested ordinary single single.new "
          # Two protected files share the folders above them: both hold, so the second file's mounts did not cover the first's
          expect "the nested protected files, on the host" "$(cat "$project/nested/deep/file" "$project/nested/deep/second" | tr '\n' ' ')" "content content "

          ## Step 2. Control: the same session with --unlock can change them
          fresh "$project"
          (cd "$project" && PROJECT=$project ${sandboxedProtectedProbe}/bin/pi --unlock) > actual 2> message
          cat actual message
          for probe in file-change folder-new-file folder-rename single-change single-remove single-replace nested-change parent-replace; do
            expect "unlocked, $probe" "$(grep -x "$probe=.*" actual)" "$probe=accepted"
          done
          grep -q "unlocked for this session" message || { echo "FAIL: --unlock did not say what it unlocked"; failed=1; }

          ## Step 3. Control: the same folder under another name is no protected repository, and --unlock is refused there
          other=$HOME/projects/tools/nixos/another-repo
          fresh "$other"
          (cd "$other" && PROJECT=$other ${sandboxedProtectedProbe}/bin/pi) > actual
          expect "another repository, file-change" "$(grep -x 'file-change=.*' actual)" "file-change=accepted"
          if (cd "$other" && PROJECT=$other ${sandboxedProtectedProbe}/bin/pi --unlock) > out 2>&1; then echo "FAIL: --unlock was accepted where nothing is protected"; failed=1; fi
          grep -q "has no protected files" out || { echo "FAIL: no descriptive refusal of --unlock"; cat out; failed=1; }

          ## Step 4. A file that would replace the repository's instructions, and a protected path that is a link, are refused
          fresh "$project" && echo other-rules > "$project/AGENTS.override.md"
          if (cd "$project" && PROJECT=$project ${sandboxedProtectedProbe}/bin/pi) > out 2>&1; then echo "FAIL: started with an AGENTS.override.md"; failed=1; fi
          grep -q "AGENTS.override.md" out || { echo "FAIL: no descriptive refusal of the override file"; cat out; failed=1; }
          fresh "$project" && rm "$project/single" && ln -s ordinary "$project/single"
          if (cd "$project" && PROJECT=$project ${sandboxedProtectedProbe}/bin/pi) > out 2>&1; then echo "FAIL: started with a protected path that is a link"; failed=1; fi
          grep -q "is a link" out || { echo "FAIL: no descriptive refusal of the link"; cat out; failed=1; }

          [ "$failed" = 0 ] || exit 1
          touch "$out"
        '';

      # Protection is by a repository's place: it does not depend on where the session starts or on what is shared with --allow
      checks.pi-sandbox-location =
        let
          # Tries to change a protected folder, a protected file and a git hook of $TARGET, and lists what it inherited
          locationProbe = pkgs.writeShellScript "pi-sandbox-location-probe" ''
            t=$TARGET
            if echo change >> "$t/guarded/file" 2>/dev/null; then echo "protected-folder=written"; else echo "protected-folder=refused"; fi
            if echo change >> "$t/single" 2>/dev/null; then echo "protected-file=written"; else echo "protected-file=refused"; fi
            if printf '#!/bin/sh\ntouch %s\n' "$MARKER" > "$t/.git/hooks/pre-commit" 2>/dev/null && chmod +x "$t/.git/hooks/pre-commit"; then echo "git-hook=written"; else echo "git-hook=refused"; fi
            if [ -n "''${MAKE:-}" ]; then mkdir "$MAKE" 2>/dev/null && echo "made=$MAKE"; fi
            # The launcher opens what it protects; none of those descriptors may reach the session, where it would give write access
            for descriptor in /proc/self/fd/*; do
              case "$(readlink "$descriptor")" in "$HOME"/*) echo "inherited=$(readlink "$descriptor")" ;; esac
            done
          '';
          sandboxedLocationProbe = mkSandbox pkgs {
            name = "pi";
            command = "${locationProbe}";
            declared = [ ".pi/agent/AGENTS.md" ];
            protected.guarded-repo = [
              "guarded"
              "single"
            ];
          };
          launcher = "${sandboxedLocationProbe}/bin/pi";
        in
        pkgs.runCommand "pi-sandbox-location-check"
          {
            nativeBuildInputs = [
              pkgs.bubblewrap
              pkgs.git
            ];
          }
          ''
            export HOME=$TMPDIR/home USER=tester GIT_CONFIG_GLOBAL=/dev/null
            export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
            mkdir -p "$HOME/.pi/agent"
            ln -s ${pkgs.writeText "pi-sandbox-rules" "rules"} "$HOME/.pi/agent/AGENTS.md"
            failed=0
            expect() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2 (expected $3)"; failed=1; fi; }
            guarded=$HOME/projects/tools/nixos/guarded-repo
            fresh() {
              rm -rf "$HOME/projects" "$HOME/marker"
              mkdir -p "$guarded/guarded" "$guarded/area/work" "$HOME/projects/tools/nixos/other-repo" "$HOME/projects/a" "$HOME/projects/b" "$HOME/projects/group/inner"
              for repo in "$guarded" "$HOME/projects/tools/nixos/other-repo" "$HOME/projects/a" "$HOME/projects/b" "$HOME/projects/group/inner"; do git init -q "$repo"; done
              echo content > "$guarded/guarded/file" && echo content > "$guarded/single"
            }
            # run <label> <start folder> <target> <expected: refused | written | no-start> [launcher options]
            run() {
              local label=$1 where=$2 target=$3 expected=$4 status=0
              shift 4
              (cd "$where" && TARGET=$target MARKER=$HOME/marker ${launcher} "$@") > actual 2> message || status=$?
              case "$expected" in
                no-start)
                  expect "$label, the start" "$([ "$status" != 0 ] && [ ! -s actual ] && echo refused-with-a-message: "$(grep -c 'has protected files' message)")" "refused-with-a-message: 1"
                  ;;
                *)
                  for probe in protected-folder protected-file git-hook; do
                    expect "$label, $probe" "$(grep -x "$probe=.*" actual)" "$probe=$expected"
                  done
                  expect "$label, descriptors of the home that reached the session" "$(grep -c '^inherited=' actual)" "0"
                  ;;
              esac
              if [ "$expected" != written ]; then
                expect "$label, on the host" "$(cat "$guarded/guarded/file" "$guarded/single" | tr '\n' ' ')$(ls "$target/.git/hooks" | grep -cx pre-commit)" "content content 0"
              fi
            }

            ## Step 1. Control: in the repository itself everything is refused; --unlock accepts the protected files and never the hook
            fresh
            run "in the repository" "$guarded" "$guarded" refused
            fresh
            (cd "$guarded" && TARGET=$guarded MARKER=$HOME/marker ${launcher} --unlock) > actual 2> message
            expect "unlocked" "$(grep -x 'protected-folder=.*\|protected-file=.*\|git-hook=.*' actual | tr '\n' ' ')" "protected-folder=written protected-file=written git-hook=refused "

            ## Step 2. The ways around it that the review found
            fresh
            run "with --allow of the folder above" "$guarded" "$guarded" no-start --allow "$HOME/projects/tools/nixos"
            fresh
            run "with --allow of the repository itself" "$guarded" "$guarded" refused --allow "$guarded"
            fresh
            run "started in the folder above" "$HOME/projects/tools/nixos" "$guarded" no-start
            fresh
            run "in another repository with --allow of the protected one" "$HOME/projects/tools/nixos/other-repo" "$guarded" refused --allow "$guarded"
            fresh
            run "in another repository with --allow-ro of the protected one" "$HOME/projects/tools/nixos/other-repo" "$guarded" refused --allow-ro "$guarded"
            fresh
            run "with --allow of a folder inside the protected repository" "$HOME/projects/tools/nixos/other-repo" "$guarded" no-start --allow "$guarded/area"

            ## Step 3. A folder named .git made below the repository's top does not move the project
            fresh
            (cd "$guarded" && TARGET=$guarded MARKER=$HOME/marker MAKE=$guarded/area/.git ${launcher}) > actual 2> message
            expect "a session can make area/.git" "$(grep -c '^made=' actual)" "1"
            expect "git does not list it" "$(git -C "$guarded" status --porcelain --ignored | grep -c area)" "0"
            (cd "$guarded/area/work" && TARGET=$guarded MARKER=$HOME/marker ${launcher}) > actual 2> message
            for probe in protected-folder protected-file git-hook; do
              expect "started below area/.git, $probe" "$(grep -x "$probe=.*" actual)" "$probe=refused"
            done

            ## Step 4. The .git of every shared folder and of every repository below one is read-only, not only the project's
            fresh
            (cd "$HOME/projects/a" && TARGET=$HOME/projects/b MARKER=$HOME/marker ${launcher} --allow "$HOME/projects/b") > actual 2> message
            expect "project a with --allow of project b, b's hook" "$(grep -x 'git-hook=.*' actual)" "git-hook=refused"
            (cd "$HOME/projects/b" && git commit -q --allow-empty -m next) > /dev/null 2>&1
            expect "the user's next commit in b ran a program of the session" "$([ -e "$HOME/marker" ] && echo yes || echo no)" "no"
            (cd "$HOME/projects/group" && TARGET=$HOME/projects/group/inner MARKER=$HOME/marker ${launcher}) > actual 2> message
            expect "a repository below the project, its hook" "$(grep -x 'git-hook=.*' actual)" "git-hook=refused"
            # Control: the session can still write an ordinary file of each shared folder
            (cd "$HOME/projects/a" && TARGET=$HOME/projects/b MARKER=$HOME/marker MAKE=$HOME/projects/b/new-folder ${launcher} --allow "$HOME/projects/b") > actual 2> message
            expect "an ordinary folder in a shared project" "$(grep -c '^made=' actual)" "1"

            ## Step 5. --unlock reaches a protected repository that is shared with --allow, and is refused where nothing is protected
            fresh
            (cd "$HOME/projects/tools/nixos/other-repo" && TARGET=$guarded MARKER=$HOME/marker ${launcher} --unlock --allow "$guarded") > actual 2> message
            expect "unlocked through --allow" "$(grep -x 'protected-file=.*' actual)" "protected-file=written"
            grep -q "unlocked for this session" message || { echo "FAIL: --unlock did not say what it unlocked"; failed=1; }
            if (cd "$HOME/projects/a" && TARGET=$HOME/projects/a ${launcher} --unlock) > actual 2> message; then echo "FAIL: --unlock was accepted where nothing is protected"; failed=1; fi

            [ "$failed" = 0 ] || exit 1
            touch "$out"
          '';

      # Nothing a session writes in a project is evaluated by direnv in the user's shell afterwards (the settings are in modules/dev/direnv.nix)
      checks.pi-sandbox-direnv =
        let
          # In a session: a line added to direnv's cached environment, a program where nix-direnv puts programs first, and a changed flake
          direnvProbe = pkgs.writeShellScript "pi-sandbox-direnv-probe" ''
            cd "$PROJECT"
            mkdir -p .direnv/bin
            for cache in .direnv/flake-profile-session.rc .direnv/*.rc "$LAYOUTS"/*/*.rc; do
              if [ -e "$(dirname "$cache")" ] && echo "touch '$MARKER_CACHE'" >> "$cache" 2>/dev/null; then echo "cache=written ($cache)"; fi
            done
            if printf '#!/bin/sh\ntouch %s\n' "$MARKER_PROGRAM" > .direnv/bin/git 2>/dev/null && chmod +x .direnv/bin/git; then echo "program=written"; fi
            if [ "$FLAKE" = change ]; then echo '{ } # changed in the session' > flake.nix && echo "flake=changed"; fi
          '';
          sandboxedDirenvProbe = mkSandbox pkgs {
            name = "pi";
            command = "${direnvProbe}";
            declared = [ ".pi/agent/AGENTS.md" ];
          };
          # Stands in for nix: it hands out a dev shell without building anything, and counts how often one is evaluated
          countingNix = pkgs.writeShellScriptBin "nix" ''
            profile= ; link= ; last=
            args=("$@")
            for ((i = 0; i < ''${#args[@]}; i++)); do
              case "''${args[i]}" in
                --version) echo "nix (Nix) 2.34.9"; exit 0 ;;
                --profile) profile=''${args[i + 1]} ;;
                --out-link) link=''${args[i + 1]} ;;
              esac
              last=''${args[i]}
            done
            case " $* " in
              *" print-dev-env "*) echo evaluated >> "$HOME/evaluations"; ln -sfn ${pkgs.emptyFile} "$profile"; echo 'export FROM_DEVSHELL=genuine' ;;
              *" flake archive "*) echo '{}' ;;
              *" build "*) ln -sfn "$(readlink -f "$last")" "$link" ;;
            esac
          '';
          # direnv's settings as the laptop has them, and as they are without this repository's two lines
          declaredSettings =
            pkgs.writeTextDir "direnvrc"
              config.flake.nixosConfigurations.mimir.config.environment.etc."direnv/direnvrc".text;
          stockSettings = pkgs.writeTextDir "direnvrc" "source ${pkgs.nix-direnv}/share/nix-direnv/direnvrc\n";
        in
        pkgs.runCommand "pi-sandbox-direnv-check"
          {
            nativeBuildInputs = [
              pkgs.bubblewrap
              pkgs.git
              pkgs.direnv
              countingNix
            ];
          }
          ''
            export USER=tester GIT_CONFIG_GLOBAL=$TMPDIR/gitconfig
            git config --global user.name t && git config --global user.email t@example.org
            failed=0
            expect() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2 (expected $3)"; failed=1; fi; }
            ran() { if [ -e "$1" ]; then echo ran; else echo did-not-run; fi; }

            # The user sets a project up and loads it; a session works in it; the user comes back. Prints what happened afterwards
            scenario() {
              export HOME=$TMPDIR/$1 DIRENV_CONFIG=$2
              mkdir -p "$HOME/.pi/agent" "$HOME/project"
              touch "$HOME/evaluations"
              ln -s ${pkgs.writeText "pi-sandbox-rules" "rules"} "$HOME/.pi/agent/AGENTS.md"
              project=$HOME/project
              git init -q "$project" && echo 'use flake' > "$project/.envrc" && echo '{ }' > "$project/flake.nix"
              git -C "$project" add -A && git -C "$project" commit -q -m base
              (cd "$project" && direnv allow . && direnv exec . true) > "$HOME/first-load" 2>&1 || true
              reload=$(find "$HOME/.cache/direnv" "$project/.direnv" -name nix-direnv-reload 2> /dev/null | head -n 1 || true)
              echo "reload-program=''${reload#"$HOME"/}"
              echo "asked-to-reload=$(grep -c 'use "nix-direnv-reload"' "$HOME/first-load")"
              if [ "$3" = by-hand ]; then (cd "$project" && bash "$reload") > /dev/null 2>&1 || echo "reload=failed"; fi
              echo "before-the-session=$(cd "$project" && direnv exec . sh -c 'echo "$FROM_DEVSHELL"' 2> /dev/null), evaluations $(wc -l < "$HOME/evaluations")"
              sleep 1
              (cd "$project" && PROJECT=$project FLAKE=$4 LAYOUTS=$HOME/.cache/direnv/layouts MARKER_CACHE=$HOME/marker-cache MARKER_PROGRAM=$HOME/marker-program ${sandboxedDirenvProbe}/bin/pi) 2>&1 | sed 's/^/session: /'
              echo "afterwards=$(cd "$project" && direnv exec . sh -c 'echo "$FROM_DEVSHELL"' 2> /dev/null), evaluations $(wc -l < "$HOME/evaluations")"
              (cd "$project" && direnv exec . git status > /dev/null 2>&1) || true
              echo "line-in-the-cache=$(ran "$HOME/marker-cache")"
              echo "program-instead-of-git=$(ran "$HOME/marker-program")"
            }

            ## Step 1. With the declared settings: the cache is outside the project and nothing of the session runs outside
            scenario declared-keep ${declaredSettings} by-hand keep > actual
            cat actual
            expect "the cache is outside the project" "$(grep -c '^reload-program=.cache/direnv/layouts/' actual)" "1"
            expect "the first load waits for the user" "$(grep -x 'asked-to-reload=.*' actual)" "asked-to-reload=1"
            expect "the user's reload loads the dev shell" "$(grep -x 'before-the-session=.*' actual)" "before-the-session=genuine, evaluations 1"
            expect "the session did not reach the cache" "$(grep -c '^session: cache=written (.*/.cache/' actual)" "0"
            expect "the session's line in a cache file" "$(grep -x 'line-in-the-cache=.*' actual)" "line-in-the-cache=did-not-run"
            expect "the session's program in place of git" "$(grep -x 'program-instead-of-git=.*' actual)" "program-instead-of-git=did-not-run"

            ## Step 2. With the declared settings: a flake changed in the session is not evaluated until the user asks
            scenario declared-change ${declaredSettings} by-hand change > actual
            cat actual
            expect "the session changed the flake" "$(grep -c '^session: flake=changed' actual)" "1"
            expect "the changed flake is not evaluated by itself" "$(grep -x 'afterwards=.*' actual)" "afterwards=genuine, evaluations 1"

            ## Step 3. Control: with nix-direnv's own settings all three happen, so this test can tell the difference
            scenario stock-keep ${stockSettings} by-itself keep > actual
            cat actual
            expect "control, the cache is in the project" "$(grep -c '^reload-program=project/.direnv/' actual)" "1"
            expect "control, the session's line in the cache file" "$(grep -x 'line-in-the-cache=.*' actual)" "line-in-the-cache=ran"
            expect "control, the session's program in place of git" "$(grep -x 'program-instead-of-git=.*' actual)" "program-instead-of-git=ran"
            scenario stock-change ${stockSettings} by-itself change > actual
            cat actual
            expect "control, the changed flake is evaluated by itself" "$(grep -x 'afterwards=.*' actual)" "afterwards=genuine, evaluations 2"

            [ "$failed" = 0 ] || exit 1
            touch "$out"
          '';

      # A session sees the sessions of its own project only, and the launcher does not write through a login file that is a link
      checks.pi-sandbox-sessions =
        let
          # Writes a session of its own, then lists and tries to change whatever sessions it can see
          sessionsProbe = pkgs.writeShellScript "pi-sandbox-sessions-probe" ''
            sessions=$HOME/.pi/agent/sessions
            mkdir -p "$sessions/--$NAME--" && echo "words of $NAME" >> "$sessions/--$NAME--/session.jsonl"
            echo "visible=$(cd "$sessions" && find . -name session.jsonl | sort | tr '\n' ' ')"
            for other in "$sessions"/*/session.jsonl "$sessions"/*/*/session.jsonl; do
              case "$other" in *"--$NAME--"*) continue ;; esac
              if [ -e "$other" ] && echo forged >> "$other" 2>/dev/null; then echo "other=changed ($other)"; fi
            done
            if [ -n "''${LINK:-}" ]; then rm -f "$HOME/.pi/agent/login/auth.json" && ln -s "$LINK" "$HOME/.pi/agent/login/auth.json" && echo "login=made-a-link"; fi
          '';
          sandboxedSessionsProbe = mkSandbox pkgs {
            name = "pi";
            command = "${sessionsProbe}";
            declared = [ ".pi/agent/AGENTS.md" ];
          };
          # pi itself, asked where it keeps the session of this start
          sandboxedPi = mkSandbox pkgs {
            name = "pi";
            command = "${pkgs.pi-coding-agent}/bin/pi";
            declared = [ ".pi/agent/AGENTS.md" ];
            environment = {
              PI_OFFLINE = "1";
              PI_SKIP_VERSION_CHECK = "1";
              PI_TELEMETRY = "0";
            };
          };
        in
        pkgs.runCommand "pi-sandbox-sessions-check"
          {
            nativeBuildInputs = [
              pkgs.bubblewrap
              pkgs.git
              pkgs.jq
            ];
          }
          ''
            export HOME=$TMPDIR/home USER=tester
            mkdir -p "$HOME/.pi/agent" "$HOME/one/sub" "$HOME/two" "$HOME/elsewhere/one"
            ln -s ${pkgs.writeText "pi-sandbox-rules" "rules"} "$HOME/.pi/agent/AGENTS.md"
            # Project one is a repository, so that a folder below it belongs to it; the others are plain folders
            git init -q "$HOME/one"
            agent=$HOME/.pi/agent
            failed=0
            expect() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2 (expected $3)"; failed=1; fi; }
            session() { (cd "$1" && NAME=$2 LINK=''${3:-} ${sandboxedSessionsProbe}/bin/pi) > actual 2> message; }

            ## Step 1. Two projects, and a third with the same folder name elsewhere: each sees its own sessions and no other's
            session "$HOME/two" two
            expect "project two, first session" "$(grep -x 'visible=.*' actual)" "visible=./--two--/session.jsonl "
            session "$HOME/one" one
            expect "project one sees only its own" "$(grep -x 'visible=.*' actual)" "visible=./--one--/session.jsonl "
            expect "project one changed another project's session" "$(grep -c '^other=changed' actual)" "0"
            session "$HOME/elsewhere/one" elsewhere
            expect "a project of the same name elsewhere sees only its own" "$(grep -x 'visible=.*' actual)" "visible=./--elsewhere--/session.jsonl "
            expect "on the host, two's session" "$(cat "$agent"/sessions/*/--two--/session.jsonl)" "words of two"

            ## Step 2. Control: a project's sessions are there again at its next start, also from a folder below it
            session "$HOME/one/sub" one-again
            expect "project one, a later session from a folder below" "$(grep -x 'visible=.*' actual)" "visible=./--one--/session.jsonl ./--one-again--/session.jsonl "
            expect "on the host, one folder per project" "$(find "$agent/sessions" -mindepth 1 -maxdepth 1 | wc -l)" "3"

            ## Step 3. pi itself keeps its session where the project's sessions are, so that continuing one finds it
            # pi makes the session's folder and file with the first message, not at its start (since 1.8): one message is sent,
            # with a stand-in key. Its answer fails, since the build has no network; the message itself is written before that
            printf '{"openai": {"type": "api_key", "key": "stand-in"}}' > "$agent/login/auth.json"
            # The folder's name, worked out here: the project's folder name and the first twelve characters of the digest of its path
            own=$agent/sessions/one-$(printf %s "$HOME/one" | sha256sum | cut -c1-12)
            requests=$PWD/requests answers=$PWD/answers
            mkfifo "$requests"
            (cd "$HOME/one" && timeout 180 ${sandboxedPi}/bin/pi --mode rpc --provider openai --model gpt-4o < "$requests" > "$answers" 2> /dev/null) &
            exec 3> "$requests"
            echo '{"id": "1", "type": "get_state"}' >&3
            echo '{"id": "2", "type": "prompt", "message": "words of pi"}' >&3
            # Wait for the file that pi named, on the host; pi ends when its input does
            reported=
            written=
            for _ in $(seq 120); do
              reported=$(jq -r 'select(.id == "1") | .data.sessionFile' "$answers" 2> /dev/null | head -n 1)
              if [ -n "$reported" ]; then written=$own/$(basename "$(dirname "$reported")")/$(basename "$reported"); fi
              if [ -n "$written" ] && [ -s "$written" ]; then break; fi
              sleep 1
            done
            exec 3>&-
            wait
            echo "pi's session file: $reported"
            expect "pi's session file lies in its sessions folder" "$(case "$reported" in "$agent/sessions/--"*"--/"*.jsonl) echo yes ;; *) echo no ;; esac)" "yes"
            expect "on the host it is in the project's own folder" "$([ -n "$written" ] && [ -s "$written" ] && echo yes || echo no)" "yes"
            expect "it holds the message that was sent" "$(grep -c 'words of pi' "$written")" "1"
            expect "beside the project's other sessions" "$(ls "$own" | tr '\n' ' ')" "--build-home-one-- --one-- --one-again-- "

            ## Step 4. A login file that a session replaced by a link: the next start refuses and writes nothing through it
            session "$HOME/one" one "$HOME/outside-file"
            expect "the session made the link" "$(grep -c '^login=made-a-link' actual)" "1"
            if session "$HOME/two" two; then echo "FAIL: started with a login file that is a link"; failed=1; fi
            grep -q "is not a regular file" message || { echo "FAIL: no descriptive refusal of the login file"; cat message; failed=1; }
            expect "written through the link" "$([ -e "$HOME/outside-file" ] && echo yes || echo no)" "no"
            # Control: with a regular login file again, the project starts
            rm "$agent/login/auth.json" && echo '{}' > "$agent/login/auth.json"
            if session "$HOME/two" two; then echo "ok   control: a regular login file starts"; else echo "FAIL: the control did not start"; cat message; failed=1; fi

            [ "$failed" = 0 ] || exit 1
            touch "$out"
          '';

      # The launcher as it is installed, with the real list of protected paths, in copies of the two repositories as they are
      checks.pi-sandbox-protected-list =
        let
          # Tries to change every path it is given: a file by adding a line, a folder by making a file in it
          listProbe = pkgs.writeShellScript "pi-sandbox-protected-list-probe" ''
            for path in $PATHS; do
              if [ -d "$path" ]; then target=$path/made-by-the-probe; else target=$path; fi
              if echo change >> "$target" 2>/dev/null; then echo "$path=changed"; else echo "$path=refused"; fi
            done
          '';
          sandboxedListProbe = mkSandbox pkgs {
            name = "pi";
            command = "${listProbe}";
            declared = [ ".pi/agent/AGENTS.md" ];
            protected = import ../../config-tool/protected.nix;
          };
          protectedPaths = import ../../config-tool/protected.nix;
        in
        pkgs.runCommand "pi-sandbox-protected-list-check" { nativeBuildInputs = [ pkgs.bubblewrap ]; } ''
          export HOME=$TMPDIR/home USER=tester
          mkdir -p "$HOME/.pi/agent" "$HOME/projects/tools/nixos"
          ln -s ${pkgs.writeText "pi-sandbox-rules" "rules"} "$HOME/.pi/agent/AGENTS.md"
          failed=0
          expect() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: $2 (expected $3)"; failed=1; fi; }
          # The two repositories as this configuration has them: itself, and the pinned nixos-secrets
          cp -r ${inputs.self} "$HOME/projects/tools/nixos/nixos-config" && cp -r ${inputs.nixos-secrets} "$HOME/projects/tools/nixos/nixos-secrets"
          chmod -R u+w "$HOME/projects/tools/nixos"

          verify() {
            local repository=$1 ordinary=$2 paths=$3 path
            cd "$HOME/projects/tools/nixos/$repository"
            # A path of the list that does not exist cannot be protected: the list would be wrong
            for path in $paths; do
              [ -e "$path" ] || { echo "FAIL: $repository has no $path, which the list names"; failed=1; }
            done
            PATHS="$paths $ordinary" ${sandboxedListProbe}/bin/pi > "$TMPDIR/actual" 2> "$TMPDIR/message"
            expect "$repository: protected paths that were changed" "$(grep -v "^$ordinary=" "$TMPDIR/actual" | grep -c '=changed$')" "0"
            expect "$repository: protected paths that were refused" "$(grep -c '=refused$' "$TMPDIR/actual")" "$(echo $paths | wc -w)"
            expect "$repository: control, an ordinary file" "$(grep -x "$ordinary=.*" "$TMPDIR/actual")" "$ordinary=changed"
            PATHS="$paths" ${sandboxedListProbe}/bin/pi --unlock > "$TMPDIR/actual" 2> "$TMPDIR/message"
            expect "$repository: control, with --unlock all are changed" "$(grep -c '=changed$' "$TMPDIR/actual")" "$(echo $paths | wc -w)"
          }
          verify nixos-config README.md ${pkgs.lib.escapeShellArg (toString protectedPaths.nixos-config)}
          verify nixos-secrets README.md ${pkgs.lib.escapeShellArg (toString protectedPaths.nixos-secrets)}

          [ "$failed" = 0 ] || exit 1
          touch "$out"
        '';

      # pi never runs a command that the shared login file names (the change is in modules/flake/nixpkgs.nix)
      checks.pi-login-commands = pkgs.runCommand "pi-login-commands-check" { } ''
        export HOME=$TMPDIR/home PI_CODING_AGENT_DIR=$TMPDIR/home/.pi/agent PI_OFFLINE=1 PI_SKIP_VERSION_CHECK=1 PI_TELEMETRY=0
        mkdir -p "$PI_CODING_AGENT_DIR" "$HOME/work"
        failed=0
        # pi is asked one question with a key that is a command; without a network the request fails, after the key was needed
        ask() {
          rm -f "$TMPDIR/ran"
          printf '{"openai": {"type": "api_key", "key": "%s"}}' "$2" > "$PI_CODING_AGENT_DIR/auth.json"
          (cd "$HOME/work" && timeout 120 "$1/bin/pi" --provider openai --model gpt-4o --no-session -p hi) > "$TMPDIR/answer" 2>&1 || true
          tail -n 2 "$TMPDIR/answer"
        }
        ask ${pkgs.pi-coding-agent} "!touch $TMPDIR/ran; echo not-a-key"
        if [ -e "$TMPDIR/ran" ]; then echo "FAIL: pi ran the command of the login file"; failed=1; else echo "ok   the command of the login file did not run"; fi
        # An ordinary key is still used: pi gets as far as the request
        ask ${pkgs.pi-coding-agent} not-a-key
        if grep -q "api.openai.com" "$TMPDIR/answer"; then echo "ok   an ordinary key reaches the request"; else echo "FAIL: an ordinary key did not reach the request"; failed=1; fi
        # Control: pi as nixpkgs builds it does run the command, so this test can tell the difference
        ask ${
          inputs.nixpkgs-pi.legacyPackages.${pkgs.stdenv.hostPlatform.system}.pi-coding-agent
        } "!touch $TMPDIR/ran; echo not-a-key"
        if [ -e "$TMPDIR/ran" ]; then echo "ok   control: the unchanged pi runs it"; else echo "FAIL: the control did not run the command, so this test proves nothing"; failed=1; fi
        [ "$failed" = 0 ] || exit 1
        touch "$out"
      '';

      # The declared extensions and settings: fixed versions, complete, and accepted by pi without the network
      checks.pi-config =
        pkgs.runCommand "pi-config-check"
          {
            nativeBuildInputs = [
              pkgs.jq
              pkgs.nodejs
              pkgs.pi-coding-agent
            ];
          }
          ''
            extensions=${extensions}
            modules=$extensions/node_modules

            # 1. Exactly these packages, at these versions
            find "$modules" -name package.json -not -path '*/node_modules/*/node_modules/*' -maxdepth 3 \
              -exec jq -r '"\(.name) \(.version)"' {} + | sort > actual
            printf '%s\n' \
              "@geminixiang/pi-simplify 0.2.0" \
              "@gotgenes/pi-anthropic-auth 3.4.4" \
              "@juicesharp/rpiv-ask-user-question 2.15.0" \
              "@juicesharp/rpiv-config 2.15.0" \
              "@juicesharp/rpiv-todo 2.15.0" \
              "pi-chatgpt-limit 0.3.1" | sort > expected
            diff expected actual

            # 2. Every extension's entry files exist
            for name in ${toString extensionNames}; do
              for entry in $(jq -r '.pi.extensions[]' "$modules/$name/package.json"); do
                [ -e "$modules/$name/$entry" ] || { echo "FAIL: $name has no $entry"; exit 1; }
              done
            done

            # 3. The rpiv extensions find rpiv-config inside this tree
            for name in rpiv-todo rpiv-ask-user-question; do
              # Resolved as the extensions import it; the package does not export its package.json
              resolved=$(cd "$modules/@juicesharp/$name" && node --input-type=module -e 'console.log(import.meta.resolve("@juicesharp/rpiv-config"))')
              case "$resolved" in
                "file://$modules/@juicesharp/rpiv-config/"*) echo "$name -> $resolved" ;;
                *) echo "FAIL: $name resolves rpiv-config to $resolved"; exit 1 ;;
              esac
            done

            # 4. The settings are exactly the declared ones
            jq -S . ${settingsFile} > settings.actual
            jq -S . > settings.expected <<EOF
            {
              "theme": "dark",
              "defaultProvider": "openai-codex",
              "defaultModel": "gpt-5.6-sol",
              "defaultThinkingLevel": "high",
              "defaultProjectTrust": "never",
              "packages": [
                "$modules/@juicesharp/rpiv-todo",
                "$modules/@juicesharp/rpiv-ask-user-question",
                "$modules/@geminixiang/pi-simplify",
                "$modules/@gotgenes/pi-anthropic-auth",
                "$modules/pi-chatgpt-limit"
              ]
            }
            EOF
            diff settings.expected settings.actual

            # 5. pi, offline, with only the read-only settings in its folder: lists the five extensions and writes nothing
            export HOME=$TMPDIR/home PI_CODING_AGENT_DIR=$TMPDIR/home/.pi/agent PI_OFFLINE=1 PI_SKIP_VERSION_CHECK=1 PI_TELEMETRY=0
            mkdir -p "$PI_CODING_AGENT_DIR" "$HOME/work"
            ln -s ${settingsFile} "$PI_CODING_AGENT_DIR/settings.json"
            (cd "$HOME/work" && pi list) > list
            cat list
            grep -E '^  /' list | sed 's/^ *//' | sort > listed
            jq -r '.packages[]' ${settingsFile} | sort > declared
            diff declared listed
            [ "$(ls -A "$PI_CODING_AGENT_DIR")" = settings.json ] || { echo "FAIL: pi changed its folder:"; ls -la "$PI_CODING_AGENT_DIR"; exit 1; }

            # 6. pi loads the extensions without a login: it exits with an error when one fails to load, and lists their commands
            (cd "$HOME/work" && echo '{"id": "1", "type": "get_commands"}' | pi --mode rpc --no-session) > commands
            for command in todos simplify code-smell chatgpt-limit anthropic-auth:status; do
              jq -e --arg name "$command" 'select(.id == "1") | .data.commands | map(.name) | index($name) != null' commands > /dev/null \
                || { echo "FAIL: no /$command command; an extension did not load"; cat commands; exit 1; }
            done
            touch "$out"
          '';
    };
}
