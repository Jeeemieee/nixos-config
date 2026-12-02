import pathlib
import runpy
import shlex
import shutil
import subprocess
import sys
import tempfile
from typing import Annotated


FILE_MIB = 48
FILE_BYTES = FILE_MIB * 1024 * 1024


def runBundleLargeTest(
    machine: Annotated[object, "The NixOS test machine"],
    user: Annotated[str, "The test account"],
):
    """Exercise bundle and diff memory with one large changed blob"""
    _home_ = f"/home/{user}"
    _project_ = f"{_home_}/bundle-project"
    _folders_ = f"{_home_}/workers/bundle-project"
    _areas_ = f"{_home_}/scratch/workers/bundle-project"
    _commit_ = "git -c user.name=t -c user.email=t@t commit -q"

    def asUser(
        command: Annotated[str, "One command outside every sandbox"],
    ):
        _environment_ = f"HOME={_home_} USER={user} XDG_RUNTIME_DIR=/run/user/1000 PATH=/run/wrappers/bin:/run/current-system/sw/bin"
        return f"sudo -u {user} env -i {_environment_} bash -c {shlex.quote(command)} < /dev/null"

    def start(
        options: Annotated[str, "The worker launcher options"],
        script: Annotated[str, "The script inside the worker sandbox"],
    ):
        _approval_ = ""
        if ("--branch" in options) and ("--role" not in options):
            _names_ = options.split()
            _branch_ = _names_[_names_.index("--branch") + 1]
            _name_ = _names_[_names_.index("--name") + 1]
            _approval_ = (
                f"[ -e ~/.local/state/workers/bundle-project/approvals/{_branch_}/{_name_} ]"
                f" || printf '\\nyes\\n' | workers approve --without-form bundle-project/{_branch_}/{_name_} > /dev/null 2>&1;"
            )
        return asUser(f"{_approval_} cd {_project_} && worker-shell {options} -c {shlex.quote(script)}")

    ## Step 1. Prepare a project whose prerequisite commit contains a derived 48 MiB incompressible blob
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@1000.service")
    machine.succeed(
        asUser(
            f"mkdir -p {_project_};"
            f"git init -q -b main {_project_};"
            f"head -c {FILE_BYTES} /dev/urandom > {_project_}/large.bin;"
            f"echo base > {_project_}/small.txt;"
            f"git -C {_project_} add large.bin small.txt;"
            f"git -C {_project_} -c user.name=t -c user.email=t@t commit -q -m base;"
            f"git -C {_project_} branch b1"
        )
    )

    ## Step 2. Keep a small control and change only a few bytes of the large worker blob
    machine.succeed(start("--branch b1 --name small", f"echo changed > small.txt;git add small.txt;{_commit_} -m small"))
    machine.succeed(
        start(
            "--branch b1 --name large",
            f"printf changed-large-v1 | dd of=large.bin bs=1 seek=0 conv=notrunc status=none;git add large.bin;{_commit_} -m large",
        )
    )
    _largeRepo_ = f"{_folders_}/b1/large/repo"
    _expectedHash_ = machine.succeed(asUser(f"sha256sum {_largeRepo_}/large.bin")).split()[0]
    # The reader compares HEAD with the worktree, so restore the prerequisite bytes without committing them
    machine.succeed(asUser(f"cp {_project_}/large.bin {_largeRepo_}/large.bin"))

    ## Step 3. Ask one manager for both bundles and for the same large-file diff
    _manager_ = (
        "worker-bundle b1/small > $WORKER_SCRATCH/small.bundle 2> $WORKER_SCRATCH/small.err;"
        "echo $? > $WORKER_SCRATCH/small.status;"
        "worker-bundle b1/large > $WORKER_SCRATCH/large.bundle 2> $WORKER_SCRATCH/large.err;"
        "echo $? > $WORKER_SCRATCH/large.status;"
        "worker-read b1/large diff large.bin > $WORKER_SCRATCH/reader.diff 2> $WORKER_SCRATCH/reader.err;"
        "echo $? > $WORKER_SCRATCH/reader.status"
    )
    machine.succeed(start("--role manager --name bundle-manager", _manager_))
    _managerArea_ = f"{_areas_}/manager/bundle-manager"
    _smallStatus_ = int(machine.succeed(f"cat {_managerArea_}/small.status"))
    _largeStatus_ = int(machine.succeed(f"cat {_managerArea_}/large.status"))
    _readerStatus_ = int(machine.succeed(f"cat {_managerArea_}/reader.status"))
    _smallError_ = machine.succeed(f"cat {_managerArea_}/small.err")
    _largeError_ = machine.succeed(f"cat {_managerArea_}/large.err")
    _readerError_ = machine.succeed(f"cat {_managerArea_}/reader.err")
    print("small bundle:", _smallStatus_, _smallError_)
    print("large bundle:", _largeStatus_, _largeError_)
    print("large reader:", _readerStatus_, _readerError_)
    print("scope OOM evidence:", machine.succeed("journalctl -k --no-pager | grep -E 'oom_memcg|Killed process' || true"))

    ## Step 4. The reader fault is recorded separately; both bundles must pass without changing their limits
    assert (_smallStatus_ == 0), (_smallStatus_, _smallError_)
    _smallSize_ = int(machine.succeed(f"stat -c %s {_managerArea_}/small.bundle"))
    assert (_smallSize_ < 65536), _smallSize_
    assert (_largeStatus_ == 0), (_largeStatus_, _largeError_)
    _largeSize_ = int(machine.succeed(f"stat -c %s {_managerArea_}/large.bundle"))
    print("bundle sizes:", _smallSize_, _largeSize_)
    assert (FILE_BYTES <= _largeSize_ < ((FILE_MIB + 1) * 1024 * 1024)), _largeSize_

    ## Step 5. Fetch through the project's prerequisite and compare the reconstructed blob with the independent hash
    machine.succeed(
        asUser(
            f"git -C {_project_} fetch -q {_managerArea_}/large.bundle worker/b1/large;"
            f"git -C {_project_} show FETCH_HEAD:large.bin | sha256sum > /tmp/fetched-hash"
        )
    )
    _fetchedHash_ = machine.succeed("cut -d' ' -f1 /tmp/fetched-hash").strip()
    assert (_fetchedHash_ == _expectedHash_), (_fetchedHash_, _expectedHash_)


def runBundleFailures(
    brokerPath: Annotated[str, "The production broker source"],
    openCheckedPath: Annotated[str, "The production checked opener source"],
):
    """Exercise production refusal handling with fixed failing creators in real limited scopes"""
    _module_ = runpy.run_path(brokerPath)
    _broker_ = _module_["Broker"].__new__(_module_["Broker"])
    _refused_ = _module_["Refused"]
    with tempfile.TemporaryDirectory() as _temporary_:
        ## Step 1. Give the broker one recorded worker and fixed host commands, never a request-controlled executable
        _root_ = pathlib.Path(_temporary_)
        (_root_ / "workers" / "b1" / "failure" / "repo").mkdir(parents=True)
        (_root_ / "roles" / "b1").mkdir(parents=True)
        (_root_ / "roles" / "b1" / "failure").write_text("implementer\n")
        _broker_.identity = {"project": "failure-project", "role": "manager"}
        _broker_.workersRoot = str(_root_ / "workers")
        _broker_.rolesRoot = str(_root_ / "roles")
        _broker_._projectExclusions = lambda: ["a" * 40]
        _broker_.config = {
            "systemdRun": str(pathlib.Path(shutil.which("systemd-run")).resolve()),
            "systemctl": str(pathlib.Path(shutil.which("systemctl")).resolve()),
            "bwrap": str(pathlib.Path(shutil.which("bwrap")).resolve()),
            "git": str(pathlib.Path(shutil.which("git")).resolve()),
            "openChecked": [sys.executable, "-I", openCheckedPath],
            "requestSeconds": 10,
            "maxBundleBytes": 65536,
        }
        _request_ = {"command": ["b1", "failure", "worker/b1/failure"], "environment": {}, "folder": "/"}
        _errors_ = {}

        ## Step 2. Record all refusals before judging them, including an actual silent cgroup OOM
        for _name_, _code_ in [
            ("stderr", "sys.stderr.write('fatal: controlled failure\\n' + ('x' * 16384) + 'UNRETAINED-END');sys.exit(17)"),
            ("oom", "blocks = []\nwhile True: blocks.append(bytearray(8 * 1024 * 1024))"),
            ("signal", "import os, signal;os.kill(os.getpid(), signal.SIGKILL)"),
            ("timeout", "import time;time.sleep(60)"),
            ("size", "sys.stdout.buffer.write(b'x' * 131072)"),
        ]:
            _broker_.config["workerBundleCreate"] = [sys.executable, "-I", "-c", "import sys;sys.stdin.read()\n" + _code_]
            with tempfile.TemporaryFile() as _output_:
                try:
                    _broker_._workerBundle(_request_, _output_.fileno())
                except _refused_ as _error_:
                    _errors_[_name_] = str(_error_)
                else:
                    raise AssertionError(f"{_name_} unexpectedly succeeded")
            print(_name_, repr(_errors_[_name_][:160]), "characters:", len(_errors_[_name_]), flush=True)

        ## Step 3. Bound the diagnostic and distinguish a proven memory stop from an unrelated signal
        assert ("fatal: controlled failure" in _errors_["stderr"]), _errors_["stderr"]
        assert ("UNRETAINED-END" not in _errors_["stderr"]), _errors_["stderr"]
        assert (len(_errors_["stderr"]) <= 8300), len(_errors_["stderr"])
        assert ("the bundle was stopped at its memory limit of 128 MiB" in _errors_["oom"]), _errors_["oom"]
        assert ("stopped at its memory limit" not in _errors_["signal"]), _errors_["signal"]
        assert ("did not finish within 10 seconds" in _errors_["timeout"]), _errors_["timeout"]
        assert ("larger than 65536 bytes" in _errors_["size"]), _errors_["size"]
        _failedUnits_ = subprocess.check_output(
            [_broker_.config["systemctl"], "--user", "list-units", "--failed", "--no-legend", "worker-bundle-*.scope"],
            text=True,
        )
        assert not _failedUnits_.strip(), _failedUnits_


if (__name__ == "__main__"):
    runBundleFailures(*sys.argv[1:])
